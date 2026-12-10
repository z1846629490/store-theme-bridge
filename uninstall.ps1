<#
.SYNOPSIS
    Remove the store-theme-bridge.

.DESCRIPTION
    Unregisters the scheduled task, removes %LOCALAPPDATA%\StoreThemeBridge and,
    with -RemoveThemes, also deletes every theme the bridge converted.

    Themes are matched through the bridge's state.json, so themes you created
    yourself are never touched.

.PARAMETER RemoveThemes
    Also delete the converted theme folders.
#>
[CmdletBinding()]
param(
    [switch]$RemoveThemes
)

$ErrorActionPreference = 'Stop'

$Target   = Join-Path $env:LOCALAPPDATA 'StoreThemeBridge'
$StatePath = Join-Path $Target 'state.json'
$TaskName = 'StoreThemeBridge'

if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Removed scheduled task '$TaskName'."
}

if ($RemoveThemes -and (Test-Path $StatePath)) {
    try {
        $state = Get-Content $StatePath -Raw | ConvertFrom-Json
        foreach ($property in $state.PSObject.Properties) {
            $themePath = $property.Value.themePath
            if (-not $themePath) { continue }
            $themeDir = Split-Path -Parent $themePath
            if ((Test-Path $themeDir) -and ($themeDir -like (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Themes\*'))) {
                Remove-Item $themeDir -Recurse -Force -ErrorAction SilentlyContinue
                Write-Host "Deleted theme folder $themeDir"
            }
        }
    } catch {
        Write-Warning "Could not read state.json: $($_.Exception.Message)"
    }
}

if (Test-Path $Target) {
    Remove-Item $Target -Recurse -Force
    Write-Host "Removed $Target"
}

Write-Host 'Done. Nothing else was changed on this system.'
