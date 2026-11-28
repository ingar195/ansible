# Builds dist\alloy-windows-installer.exe from install-alloy-windows.ps1, using IExpress
# (ships with Windows). Rebuild after changing the install script, e.g. new tariffs.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$exe = "$root\dist\alloy-windows-installer.exe"
$work = Join-Path $env:TEMP "alloy-installer-build-$PID"
New-Item -ItemType Directory -Force $work, "$root\dist" | Out-Null
Copy-Item "$PSScriptRoot\install-alloy-windows.ps1" $work

# What the exe runs. IExpress deletes the extracted files when this process exits, so
# the non-elevated copy waits for the elevated one.
Set-Content "$work\run.ps1" -Encoding ascii -Value @'
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole('Administrators')
if (-not $admin) {
    try {
        Start-Process powershell.exe -Verb RunAs -Wait -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    } catch {
        Write-Host "Administrator rights are required: $_"
        Read-Host 'Press Enter to close'
    }
    exit
}
$log = "$env:ProgramData\alloy-installer.log"
Start-Transcript $log -Force | Out-Null
try {
    & "$PSScriptRoot\install-alloy-windows.ps1"
    Write-Host 'Installation finished.' -ForegroundColor Green
} catch {
    Write-Host "Installation FAILED: $_" -ForegroundColor Red
}
Stop-Transcript | Out-Null
Write-Host "Log: $log"
Read-Host 'Press Enter to close'
'@

Set-Content "$work\installer.sed" -Encoding ascii -Value @"
[Version]
Class=IEXPRESS
SEDVersion=3
[Options]
PackagePurpose=InstallApp
ShowInstallProgramWindow=1
HideExtractAnimation=1
UseLongFileName=1
InsideCompressed=0
CAB_FixedSize=0
CAB_ResvCodeSigning=0
RebootMode=N
InstallPrompt=
DisplayLicense=
FinishMessage=
TargetName=$exe
FriendlyName=Alloy monitoring installer
AppLaunched=powershell.exe -NoProfile -ExecutionPolicy Bypass -File run.ps1
PostInstallCmd=<None>
AdminQuietInstCmd=
UserQuietInstCmd=
SourceFiles=SourceFiles
[SourceFiles]
SourceFiles0=$work\
[SourceFiles0]
install-alloy-windows.ps1=
run.ps1=
"@

Remove-Item $exe -ErrorAction SilentlyContinue
# iexpress gives no useful exit code, so the exe existing is the success check.
# The .sed path must be unquoted and relative: iexpress silently fails on a quoted one.
Start-Process "$env:SystemRoot\System32\iexpress.exe" -ArgumentList '/N /Q installer.sed' -WorkingDirectory $work -Wait
if (-not (Test-Path $exe)) { throw "IExpress did not produce $exe (build files kept in $work)" }
Remove-Item $work -Recurse -Force
Write-Host "Built $exe"
