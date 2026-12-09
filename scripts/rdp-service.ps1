#Requires -Version 5.1
<#
.SYNOPSIS
  Start/stop control for the Windows Remote Desktop service (TermService).
.DESCRIPTION
  Start: startup type Automatic + start the service if not running.
  Stop:  startup type Manual + stop the service (RDP unreachable until a
         later Start; a reboot also leaves it manual/stopped).
  -DryRun only reports the plan. Used by the workflow start/stop actions.
#>
param([switch]$LibraryOnly)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "common.ps1") -LibraryOnly

function Get-RdpServiceState {
    try {
        $svc = Get-Service -Name TermService -ErrorAction Stop
        $cim = Get-CimInstance -ClassName Win32_Service -Filter "Name='TermService'" -ErrorAction SilentlyContinue
        $startup = if ($cim) { [string]$cim.StartMode } else { "Unknown" }
        return [pscustomobject]@{
            ServiceName = "TermService"; Status = [string]$svc.Status; StartupType = $startup
        }
    } catch {
        return [pscustomobject]@{ ServiceName = "TermService"; Status = "Unknown"; StartupType = "Unknown" }
    }
}

function Set-RdpServiceState {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("Start", "Stop")][string]$State,
        [switch]$DryRun
    )
    $before = Get-RdpServiceState
    if ($DryRun) {
        Write-Host "[DRYRUN] RDP service -> $State (currently $($before.Status)/$($before.StartupType))"
        return [pscustomobject]@{
            Action = $State; DryRun = $true
            StatusBefore = $before.Status; StartupBefore = $before.StartupType
            StatusAfter = $before.Status; StartupAfter = $before.StartupType
        }
    }
    if ($State -eq "Start") {
        Set-Service -Name TermService -StartupType Automatic
        $svc = Get-Service -Name TermService
        if ($svc.Status -ne "Running") { Start-Service -Name TermService }
    } else {
        Set-Service -Name TermService -StartupType Manual
        $svc = Get-Service -Name TermService
        if ($svc.Status -ne "Stopped") { Stop-Service -Name TermService -Force }
    }
    $after = Get-RdpServiceState
    Write-Host "RDP service $State done: $($after.Status) (startup $($after.StartupType))"
    return [pscustomobject]@{
        Action = $State; DryRun = $false
        StatusBefore = $before.Status; StartupBefore = $before.StartupType
        StatusAfter = $after.Status; StartupAfter = $after.StartupType
    }
}
