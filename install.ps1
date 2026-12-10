<#
.SYNOPSIS
    Register the store-theme-bridge for the current user.

.DESCRIPTION
    Copies the converter into %LOCALAPPDATA%\StoreThemeBridge, registers the
    scheduled task (logon + appx deployment event + daily fallback) and runs the
    converter once.

    No administrator rights are required. Nothing is written outside
    %LOCALAPPDATA%, nothing is installed as a service and no process stays
    resident.

.PARAMETER NoTask
    Copy the files and run the converter once, but do not register the task.

.PARAMETER Apply
    Apply the first newly converted theme immediately.
#>
[CmdletBinding()]
param(
    [switch]$NoTask,
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$Target   = Join-Path $env:LOCALAPPDATA 'StoreThemeBridge'
$Script   = Join-Path $Target 'Convert-StoreThemes.ps1'
$Launcher = Join-Path $Target 'run-hidden.vbs'
$TaskName = 'StoreThemeBridge'
$UserId   = '{0}\{1}' -f $env:USERDOMAIN, $env:USERNAME

New-Item -ItemType Directory -Path $Target -Force | Out-Null
Copy-Item (Join-Path $RepoRoot 'src\Convert-StoreThemes.ps1') $Script   -Force
Copy-Item (Join-Path $RepoRoot 'src\run-hidden.vbs')         $Launcher -Force
Write-Host "Installed converter to $Target"

if (-not $NoTask) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue

    $action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('//B //Nologo "{0}"' -f $Launcher)

    $tLogon = New-ScheduledTaskTrigger -AtLogOn -User $UserId
    $tDaily = New-ScheduledTaskTrigger -Daily -At '12:00'

    # Fire shortly after any appx deployment (Store install included).
    $class  = Get-CimClass -Namespace Root/Microsoft/Windows/TaskScheduler -ClassName MSFT_TaskEventTrigger
    $tEvent = New-CimInstance -CimClass $class -ClientOnly
    $tEvent.Enabled      = $true
    $tEvent.Subscription = '<QueryList><Query Id="0" Path="Microsoft-Windows-AppXDeploymentServer/Operational"><Select Path="Microsoft-Windows-AppXDeploymentServer/Operational">*[System[EventID=400]]</Select></Query></QueryList>'
    $tEvent.Delay        = 'PT10S'

    $principal = New-ScheduledTaskPrincipal -UserId $UserId -LogonType Interactive -RunLevel Limited
    $settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
                    -ExecutionTimeLimit (New-TimeSpan -Minutes 10) `
                    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($tLogon, $tDaily, $tEvent) `
        -Principal $principal -Settings $settings `
        -Description 'Convert Microsoft Store theme packages into local themes.' | Out-Null
    Write-Host "Scheduled task '$TaskName' registered (logon + appx install + daily)."
}

Write-Host 'Running the converter once...'
$arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script)
if ($Apply) { $arguments += '-Apply' }
& powershell.exe @arguments

$themes = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Themes'
$converted = @(Get-ChildItem $themes -Filter *.theme -Recurse -File -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -notmatch '\\Microsoft\\Windows\\Themes\\Custom\.theme$' })

Write-Host ''
Write-Host ("Themes currently present under {0}:" -f $themes)
foreach ($theme in $converted) { Write-Host ("  - " + $theme.FullName) }
Write-Host ''
Write-Host 'Open Settings > Personalization > Themes and pick the converted theme.'
Write-Host "Log file: $(Join-Path $Target 'bridge.log')"
