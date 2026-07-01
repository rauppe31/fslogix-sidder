<#
.SYNOPSIS
    Compiles Get-FSLogixProfileOwnerGUI.ps1 into a standalone Windows .exe.

.DESCRIPTION
    Run this ONCE on any Windows machine (Windows PowerShell 5.1 or PowerShell 7).
    It installs the ps2exe module if missing, then builds a GUI executable
    (-noConsole) next to this script.

    You do NOT need this on the machines where the tool runs - only to build.
    Distribute the resulting FSLogixProfileOwner.exe on its own.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Build-Exe.ps1
#>

[CmdletBinding()]
param(
    [string]$Source = (Join-Path $PSScriptRoot 'Get-FSLogixProfileOwnerGUI.ps1'),
    [string]$Output = (Join-Path $PSScriptRoot 'FSLogixProfileOwner.exe')
)

if (-not (Test-Path $Source)) {
    throw "Source script not found: $Source"
}

# Install ps2exe if it isn't available
if (-not (Get-Module -ListAvailable -Name ps2exe)) {
    Write-Host 'Installing ps2exe module (current user scope)...' -ForegroundColor Cyan
    try {
        Install-Module -Name ps2exe -Scope CurrentUser -Force -ErrorAction Stop
    }
    catch {
        throw "Could not install ps2exe automatically. Install it manually with:`n" +
              "    Install-Module ps2exe -Scope CurrentUser`n" +
              "Original error: $($_.Exception.Message)"
    }
}

Import-Module ps2exe -ErrorAction Stop

Write-Host "Building EXE from: $Source" -ForegroundColor Cyan

Invoke-ps2exe `
    -InputFile   $Source `
    -OutputFile  $Output `
    -noConsole `
    -title       'FSLogix Profile Owner Lookup' `
    -description 'Lookup owners of FSLogix profile containers by SID/username' `
    -company     'IT Operations' `
    -product     'FSLogix Profile Owner Lookup' `
    -version     '1.0.0' `
    -requireAdmin:$false

if (Test-Path $Output) {
    Write-Host "`nDone. Built: $Output" -ForegroundColor Green
    Write-Host 'Note: -noConsole means it launches as a pure GUI with no console window.'
} else {
    throw 'Build reported success but the EXE was not found.'
}
