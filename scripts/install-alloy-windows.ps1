#Requires -RunAsAdministrator
# Installs Grafana Alloy on Windows and ships metrics + logs to the monitoring server.
# Windows counterpart of roles/monitoring_agent. Safe to rerun: it rewrites the config.
param(
    [string]$MonitoringServer = '10.13.0.20', # monitoring01
    # <root>\<app>\*.log is shipped, with <app> as the Loki label.
    [string]$CustomLogRoot = 'C:\ProgramData\apps'
)
$ErrorActionPreference = 'Stop'

$dir = "$env:ProgramFiles\GrafanaLabs\Alloy"

if (-not (Get-Service Alloy -ErrorAction SilentlyContinue)) {
    winget install --id GrafanaLabs.Alloy --exact --silent --accept-package-agreements --accept-source-agreements
    if ($LASTEXITCODE -ne 0) { throw "winget install failed with exit code $LASTEXITCODE" }
}

$config = @'
// Managed by scripts/install-alloy-windows.ps1 -- do not hand-edit.

// Setting this list replaces the defaults; memory and gpu are not among them.
prometheus.exporter.windows "default" {
  enabled_collectors = ["cpu", "gpu", "logical_disk", "memory", "net", "os", "service", "system", "textfile"]

  // NVIDIA sensors (nvidia-textfile.ps1) and FPS (rtss-textfile.ps1).
  textfile {
    directories = ["__TEXTFILEDIR__", "__FPSDIR__"]
  }
}

prometheus.scrape "default" {
  targets         = prometheus.exporter.windows.default.targets
  forward_to      = [prometheus.remote_write.monitoring.receiver]
  scrape_interval = "15s"
}

prometheus.remote_write "monitoring" {
  endpoint {
    url = "http://__SERVER__:9090/api/v1/write"
  }
}

loki.write "monitoring" {
  endpoint {
    url = "http://__SERVER__:3100/loki/api/v1/push"
  }
}

// The Security log is left out: it is very noisy.
loki.source.windowsevent "system" {
  eventlog_name          = "System"
  use_incoming_timestamp = true
  labels                 = { job = "windows_eventlog", channel = "System", host = constants.hostname }
  forward_to             = [loki.write.monitoring.receiver]
}

loki.source.windowsevent "application" {
  eventlog_name          = "Application"
  use_incoming_timestamp = true
  labels                 = { job = "windows_eventlog", channel = "Application", host = constants.hostname }
  forward_to             = [loki.write.monitoring.receiver]
}

local.file_match "custom_logs" {
  path_targets = [{"__path__" = "__LOGROOT__/*/*.log"}]
}

discovery.relabel "custom_logs" {
  targets = local.file_match.custom_logs.targets

  // The folder holding the file becomes the `app` label (either slash style).
  rule {
    source_labels = ["__path__"]
    regex         = ".*[\\\\/]([^\\\\/]+)[\\\\/][^\\\\/]+"
    target_label  = "app"
  }

  rule {
    target_label = "job"
    replacement  = "custom"
  }

  rule {
    target_label = "host"
    replacement  = constants.hostname
  }
}

loki.source.file "custom" {
  targets    = discovery.relabel.custom_logs.output
  forward_to = [loki.write.monitoring.receiver]
}
'@
$textfileDir = "$dir\textfile_inputs"
New-Item -ItemType Directory -Force $textfileDir | Out-Null
# The FPS task runs without admin rights, so it gets its own folder that users can write to.
$fpsDir = "$env:ProgramData\alloy-fps"
New-Item -ItemType Directory -Force $fpsDir | Out-Null
$config = $config.Replace('__FPSDIR__', $fpsDir.Replace('\', '/')).Replace('__TEXTFILEDIR__', $textfileDir.Replace('\', '/')).Replace('__SERVER__', $MonitoringServer).Replace('__LOGROOT__', $CustomLogRoot.Replace('\', '/').TrimEnd('/'))

# Validate before replacing, so a bad config never overwrites a working one.
# WriteAllText writes UTF-8 without a BOM (Set-Content in PS 5.1 can't).
$new = "$dir\config.alloy.new"
[IO.File]::WriteAllText($new, $config)
& "$dir\alloy-windows-amd64.exe" validate $new
if ($LASTEXITCODE -ne 0) { throw "Config validation failed, see $new" }
Move-Item $new "$dir\config.alloy" -Force

# Service flags: no usage reporting (same as the Linux role), and the HTTP UI, Alloy's
# only listening port, reachable from this PC only. Any other listen address is replaced.
$key = 'HKLM:\SOFTWARE\GrafanaLabs\Alloy'
$serviceArgs = @((Get-ItemProperty $key).Arguments |
    Where-Object { $_ -and $_ -ne '--disable-reporting' -and $_ -notlike '--server.http.listen-addr=*' }) # also drops blanks
Set-ItemProperty $key -Name Arguments -Value ([string[]]($serviceArgs + '--disable-reporting' + '--server.http.listen-addr=127.0.0.1:12345'))

Set-Service Alloy -StartupType Automatic
Restart-Service Alloy
Start-Sleep -Seconds 5 # catch a service that starts and then dies
$status = (Get-Service Alloy).Status
if ($status -ne 'Running') { throw "Alloy service is $status, check the Application event log" }
Write-Host "Alloy is running and sending to $MonitoringServer"

# NVIDIA GPUs only: a startup task that turns nvidia-smi output into metrics.
# A loop, because Task Scheduler can't repeat more often than once a minute.
if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
    # Runs as SYSTEM, so it must stay somewhere only admins can write (Program Files).
    $gpuScript = "$dir\nvidia-textfile.ps1"
    Set-Content $gpuScript -Encoding utf8 -Value @'
# Managed by scripts/install-alloy-windows.ps1 -- do not hand-edit.
$out = "$PSScriptRoot\textfile_inputs\nvidia.prom"
# nvidia-smi field = metric name, multiplier to the base unit
$fields = [ordered]@{
    'utilization.gpu'         = 'utilization_gpu_ratio', 0.01
    'utilization.memory'      = 'utilization_memory_ratio', 0.01
    'memory.used'             = 'memory_used_bytes', 1MB
    'memory.total'            = 'memory_total_bytes', 1MB
    'temperature.gpu'         = 'temperature_gpu_celsius', 1
    'power.draw'              = 'power_draw_watts', 1
    'power.limit'             = 'power_limit_watts', 1
    'fan.speed'               = 'fan_speed_ratio', 0.01
    'clocks.current.graphics' = 'clock_graphics_hertz', 1000000
    'clocks.current.memory'   = 'clock_memory_hertz', 1000000
}
$query = "index,name," + ($fields.Keys -join ',')
# Miner process names (wildcards allowed). Not the miner's launcher app, which stays
# open while idle. Add other miners here.
$miners = @('kryptex_*miner*')
while ($true) {
    try {
        $mining = [bool](Get-Process -Name $miners -ErrorAction SilentlyContinue)
        $rows = nvidia-smi "--query-gpu=$query" --format=csv,noheader,nounits
        if ($LASTEXITCODE -ne 0) { throw "nvidia-smi exit code $LASTEXITCODE" }
        $text = ''
        $i = 2
        foreach ($f in $fields.Values) {
            foreach ($row in $rows) {
                $v = $row -split ',\s*'
                $n = 0.0
                # Unsupported sensors print [N/A] and are skipped.
                if ([double]::TryParse($v[$i], 'Float', [Globalization.CultureInfo]::InvariantCulture, [ref]$n)) {
                    $labels = "{gpu=`"$($v[0])`",name=`"$($v[1])`"}"
                    $text += "nvidia_smi_$($f[0])$labels $($n * $f[1])`n"
                    # Only exists while mining, so sums over it count mining time only.
                    # ponytail: whole-card power, so gaming while mining is counted too.
                    if ($mining -and $f[0] -eq 'power_draw_watts') { $text += "mining_gpu_power_watts$labels $n`n" }
                }
            }
            $i++
        }
        # Write then rename, so Alloy never reads a half-written file. No BOM, LF only.
        [IO.File]::WriteAllText("$out.tmp", $text)
        Move-Item "$out.tmp" $out -Force
    } catch {
        # Better no data than frozen data.
        Remove-Item $out -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 15
}
'@
    $task = 'Alloy NVIDIA metrics'
    Stop-ScheduledTask $task -ErrorAction SilentlyContinue
    Register-ScheduledTask $task -Force `
        -Action (New-ScheduledTaskAction -Execute powershell.exe -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$gpuScript`"") `
        -Trigger (New-ScheduledTaskTrigger -AtStartup) `
        -Principal (New-ScheduledTaskPrincipal -UserId SYSTEM -LogonType ServiceAccount -RunLevel Highest) `
        -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit 0 -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)) |
        Out-Null
    Start-ScheduledTask $task
    Start-Sleep -Seconds 5
    if (-not (Test-Path "$textfileDir\nvidia.prom")) { throw "NVIDIA task wrote no metrics, run $gpuScript by hand to see why" }
    Write-Host "NVIDIA metrics task is running"
}

# FPS, only where RivaTuner Statistics Server is installed. It publishes frame stats in
# shared memory inside the user's session, which a SYSTEM task can't see.
if (Test-Path "${env:ProgramFiles(x86)}\RivaTuner Statistics Server\RTSS.exe") {
    # BUILTIN\Users by SID, so it works on any Windows language.
    icacls $fpsDir /grant '*S-1-5-32-545:(OI)(CI)M' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls failed on $fpsDir" }
    # The script itself stays in Program Files: users can run it but not change it.
    $fpsScript = "$dir\rtss-textfile.ps1"
    Set-Content $fpsScript -Encoding utf8 -Value @'
# Managed by scripts/install-alloy-windows.ps1 -- do not hand-edit.
$out = "$env:ProgramData\alloy-fps\fps.prom"
# RTSS also hooks desktop apps. Add process names here to hide them.
$skip = 'Claude', 'NZXT CAM', 'NVIDIA Overlay', 'parsecd', 'logioptionsplus_agent', 'explorer', 'dwm',
    'chrome', 'msedge', 'msedgewebview2', 'firefox', 'brave', 'Discord', 'steamwebhelper', 'EncoderServer'
$samples = @{}
$tick = 0
while ($true) {
    try {
        # Layout: RTSSSharedMemory.h from the RTSS SDK (v2).
        $map = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting('RTSSSharedMemoryV2', 'Read')
        try {
            $view = $map.CreateViewAccessor(0, 0, 'Read')
            if ($view.ReadUInt32(0) -ne 0x52545353) { throw 'bad signature' }
            $size = $view.ReadUInt32(8); $offset = $view.ReadUInt32(12); $count = $view.ReadUInt32(16)
            $now = [Environment]::TickCount
            $current = @{} # one value per name: duplicate series would break the whole file
            for ($i = 0; $i -lt $count; $i++) {
                $entry = [long]$offset + $i * $size
                if (-not $view.ReadUInt32($entry)) { continue }
                $t0 = $view.ReadInt32($entry + 268); $t1 = $view.ReadInt32($entry + 272)
                # Skip idle programs: no new reading for 3 seconds.
                if ($t1 -le $t0 -or ($now - $t1) -gt 3000) { continue }
                $bytes = New-Object byte[] 260
                $null = $view.ReadArray($entry + 4, $bytes, 0, 260)
                $name = [IO.Path]::GetFileNameWithoutExtension([Text.Encoding]::Default.GetString($bytes).Split([char]0)[0])
                if ($skip -contains $name) { continue }
                $fps = 1000.0 * $view.ReadUInt32($entry + 276) / ($t1 - $t0)
                if ($fps -gt $current[$name]) { $current[$name] = $fps }
            }
        } finally { $map.Dispose() }
        foreach ($name in $current.Keys) { $samples[$name] = @($samples[$name]) + $current[$name] | Where-Object { $_ -ne $null } }
    } catch {
        $samples = @{} # RTSS not running
    }
    # Sample every second, publish every 15, so short drops show up in the minimum.
    if (++$tick -ge 15) {
        $avg = ''; $min = ''
        foreach ($name in $samples.Keys) {
            $m = $samples[$name] | Measure-Object -Average -Minimum
            $avg += "rtss_fps_average{process=`"$name`"} $([math]::Round($m.Average, 1))`n"
            $min += "rtss_fps_min{process=`"$name`"} $([math]::Round($m.Minimum, 1))`n"
        }
        try {
            if ($avg) {
                [IO.File]::WriteAllText("$out.tmp", $avg + $min)
                Move-Item "$out.tmp" $out -Force
            } else {
                Remove-Item $out -ErrorAction SilentlyContinue
            }
        } catch { } # retried in 15 seconds
        $samples = @{}; $tick = 0
    }
    Start-Sleep -Seconds 1
}
'@
    $task = 'Alloy FPS metrics'
    Stop-ScheduledTask $task -ErrorAction SilentlyContinue
    # conhost --headless: no console window in the user's session.
    Register-ScheduledTask $task -Force `
        -Action (New-ScheduledTaskAction -Execute conhost.exe -Argument "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$fpsScript`"") `
        -Trigger (New-ScheduledTaskTrigger -AtLogOn) `
        -Principal (New-ScheduledTaskPrincipal -GroupId 'S-1-5-32-545' -RunLevel Limited) `
        -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit 0 -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)) |
        Out-Null
    Start-ScheduledTask $task
    Start-Sleep -Seconds 5
    $state = (Get-ScheduledTask $task).State
    if ($state -ne 'Running') { throw "FPS task is $state, run $fpsScript by hand to see why" }
    Write-Host "FPS task is running"
}
