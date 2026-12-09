#Requires -Version 5.1
<#
.SYNOPSIS
  Watches the age of the current Penny session and triggers backup/rotation.

.DESCRIPTION
  Decision logic (pure, unit-tested):
    age <  (limit - lead)                 -> none
    age >= (limit - lead), no backup yet  -> backup
    age >= limit                          -> rotate (backup first, then reboot)

  "Rotate" reboots this persistent machine after a verified backup. Creating
  a brand-new replacement instance is orchestrated externally by the GitHub
  Actions control-plane workflow (see docs/GITHUB-LIMITS.md): a guest must
  never hold cloud credentials powerful enough to replace itself.

  Actual reboot only happens when PENNY_AUTO_ROTATE=1; otherwise the watcher
  logs that rotation is due. The scheduled task registered by setup.ps1 sets
  PENNY_AUTO_ROTATE=1 only when rotation was explicitly enabled.
#>
param(
    [string]$StatePath = "",
    [int]$LimitMinutes = 0,
    [int]$BackupLeadMinutes = 30,
    [switch]$DryRun,
    [switch]$LibraryOnly
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "common.ps1") -LibraryOnly

function Resolve-StatePath {
    param([AllowNull()][AllowEmptyString()][string]$Requested)
    if (-not [string]::IsNullOrWhiteSpace($Requested)) { return $Requested }
    $dir = Get-EnvOrDefault -Name "PENNY_STATE_DIR" -Default "C:\PennyDesk\state"
    return (Join-Path $dir "session-state.json")
}

function Resolve-SessionLimitMinutes {
    param([int]$Requested)
    if ($Requested -gt 0) { return $Requested }
    $raw = Get-EnvOrDefault -Name "PENNY_SESSION_MINUTES" -Default "360"
    $n = 0
    if (-not [int]::TryParse($raw, [ref]$n)) { $n = 360 }
    if ($n -lt 1) { $n = 360 }
    return $n
}

function Get-SessionState {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (Test-Path -LiteralPath $Path) {
        return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)
    }
    $state = [pscustomobject]@{
        started_at   = (Get-Date).ToUniversalTime().ToString("o")
        backed_up_at = $null
        rotated_at   = $null
        cycle        = 1
    }
    Save-SessionState -Path $Path -State $state
    return $state
}

function Save-SessionState {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$State
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $State | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Path -Encoding UTF8
}

function New-SessionState {
    <# (Re)starts the rotation clock; called by setup at provisioning time. #>
    param([Parameter(Mandatory = $true)][string]$Path)
    $state = [pscustomobject]@{
        started_at   = (Get-Date).ToUniversalTime().ToString("o")
        backed_up_at = $null
        rotated_at   = $null
        cycle        = 1
    }
    Save-SessionState -Path $Path -State $state
    return $state
}

function Get-SessionAction {
    param(
        [Parameter(Mandatory = $true)][double]$AgeMinutes,
        [Parameter(Mandatory = $true)][int]$LimitMinutesValue,
        [Parameter(Mandatory = $true)][bool]$BackedUp,
        [int]$BackupLeadMinutesValue = 30
    )
    if ($AgeMinutes -ge $LimitMinutesValue) { return "rotate" }
    if ($AgeMinutes -ge ($LimitMinutesValue - $BackupLeadMinutesValue) -and -not $BackedUp) {
        return "backup"
    }
    return "none"
}

function Invoke-SessionWatcher {
    param(
        [string]$StatePath = "",
        [int]$LimitMinutes = 0,
        [int]$BackupLeadMinutes = 30,
        [switch]$DryRun,
        [datetime]$NowUtc = [datetime]::MinValue,
        [string]$BackupScriptPath = ""
    )
    if ($NowUtc -eq [datetime]::MinValue) { $NowUtc = (Get-Date).ToUniversalTime() }
    $path = Resolve-StatePath -Requested $StatePath
    $limit = Resolve-SessionLimitMinutes -Requested $LimitMinutes
    if ($BackupLeadMinutes -lt 1) { $BackupLeadMinutes = 30 }
    if ($BackupLeadMinutes -ge $limit) { $BackupLeadMinutes = [math]::Floor($limit / 2) }

    $state = Get-SessionState -Path $path
    $started = [datetime]::Parse([string]$state.started_at, [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    $age = ($NowUtc - $started).TotalMinutes
    if ($age -lt 0) { $age = 0 }
    $backedUp = -not [string]::IsNullOrWhiteSpace([string]$state.backed_up_at)
    $action = Get-SessionAction -AgeMinutes $age -LimitMinutesValue $limit `
        -BackedUp $backedUp -BackupLeadMinutesValue $BackupLeadMinutes

    Write-Host ("[PENNY] session age {0:N1} min / limit {1} min -> action: {2}" -f $age, $limit, $action)

    $runBackup = {
        param()
        $backupScript = $BackupScriptPath
        if ([string]::IsNullOrWhiteSpace($backupScript)) {
            $backupScript = Join-Path $PSScriptRoot "backup.ps1"
        }
        if (-not (Test-Path -LiteralPath $backupScript)) {
            throw "Backup script not found: $backupScript"
        }
        Write-Step "Session watcher running pre-expiry backup"
        & $backupScript
    }

    if ($action -eq "backup" -or $action -eq "rotate") {
        if (-not $backedUp -and -not $state.rotated_at) {
            if ($DryRun) {
                Write-Host "[DRYRUN] would run backup.ps1 now"
            } else {
                & $runBackup
                $state.backed_up_at = $NowUtc.ToString("o")
                Save-SessionState -Path $path -State $state
                Write-Host "[PENNY] pre-expiry backup recorded in session state."
            }
        }
    }

    if ($action -eq "rotate") {
        $autoRotate = ConvertTo-EnvBool -Value ([Environment]::GetEnvironmentVariable("PENNY_AUTO_ROTATE"))
        if ($DryRun -or -not $autoRotate) {
            $reason = "disabled (PENNY_AUTO_ROTATE != 1)"
            if ($DryRun) { $reason = "skipped in DryRun" }
            Write-Host "[PENNY] rotation due. Reboot/recreate is $reason. External recreate can be triggered from GitHub Actions."
            return [pscustomobject]@{ Action = $action; AgeMinutes = $age; LimitMinutes = $limit; Rebooted = $false }
        }
        $state.rotated_at = $NowUtc.ToString("o")
        Save-SessionState -Path $path -State $state
        Write-Host "[PENNY] backing up complete; rebooting to rotate the session (cycle $($state.cycle))."
        Restart-Computer -Force
        return [pscustomobject]@{ Action = $action; AgeMinutes = $age; LimitMinutes = $limit; Rebooted = $true }
    }

    return [pscustomobject]@{ Action = $action; AgeMinutes = $age; LimitMinutes = $limit; Rebooted = $false }
}

if (-not $LibraryOnly -and $MyInvocation.InvocationName -ne ".") {
    $null = Invoke-SessionWatcher -StatePath $StatePath -LimitMinutes $LimitMinutes `
        -BackupLeadMinutes $BackupLeadMinutes -DryRun:$DryRun
}
