#Requires -Version 5.1
<#
.SYNOPSIS
  Reports the LIVE state of this Penny machine. Nothing is invented:
  every field is measured on the machine running the script, and fields
  that cannot be read come back as "Unknown"/$null instead of guesses.

.DESCRIPTION
  Collected: actual hostname, actual total RAM vs the 8 GB cap, TermService
  status/startup, whether TCP 3389 is actually listening (and on which
  addresses), Tailscale installed/backend/IP (never any key), whether the
  RDP account exists, session age/deadline from the watcher state file,
  and the newest backup archive in the backup folder.

  Running it directly writes C:\PennyDesk\state\status.local.json and
  prints a short non-secret summary. The workflow status action publishes
  those measured values - if the machine is unreachable, no summary
  claiming "ready" is produced at all.
#>
param(
    [switch]$LibraryOnly,
    [string]$StateDir = "",
    [string]$BackupDir = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "common.ps1") -LibraryOnly
. (Join-Path $PSScriptRoot "ram-limit.ps1") -LibraryOnly
. (Join-Path $PSScriptRoot "access-policy.ps1") -LibraryOnly
. (Join-Path $PSScriptRoot "rdp-service.ps1") -LibraryOnly

function Get-TailscaleLiveStatus {
    param([string]$ExePath = "C:\Program Files\Tailscale\tailscale.exe")
    if (-not (Test-Path -LiteralPath $ExePath)) {
        return [pscustomobject]@{ Installed = $false; BackendState = "NotInstalled"; IPv4 = ""; Online = $false }
    }
    try {
        $json = (& $ExePath status --json 2>$null | Out-String)
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($json)) { throw "tailscale status failed" }
        $j = $json | ConvertFrom-Json
        $ips = @($j.TailscaleIPs | Where-Object { $_ -notmatch ":" })
        return [pscustomobject]@{
            Installed = $true
            BackendState = [string]$j.BackendState
            IPv4 = if ($ips.Count -gt 0) { [string]$ips[0] } else { "" }
            Online = [bool]$j.Self.Online
        }
    } catch {
        return [pscustomobject]@{ Installed = $true; BackendState = "Unknown"; IPv4 = ""; Online = $false }
    }
}

function Get-RdpListenerInfo {
    try {
        $conns = @(Get-NetTCPConnection -LocalPort 3389 -State Listen -ErrorAction Stop)
        $addrs = @($conns | ForEach-Object { [string]$_.LocalAddress } | Select-Object -Unique)
        return [pscustomobject]@{ Listening = ($conns.Count -gt 0); Addresses = $addrs }
    } catch {
        return [pscustomobject]@{ Listening = $false; Addresses = @() }
    }
}

function Get-LatestBackupInfo {
    param([Parameter(Mandatory = $true)][string]$Dir)
    if (-not (Test-Path -LiteralPath $Dir)) { return $null }
    $newest = Get-ChildItem -LiteralPath $Dir -Filter "penny-backup-*.zip" -File |
        Sort-Object -Property Name -Descending | Select-Object -First 1
    if (-not $newest) { return $null }
    return [pscustomobject]@{
        Name = $newest.Name
        SizeBytes = [long]$newest.Length
        LastWriteUtc = $newest.LastWriteTimeUtc.ToString("o")
    }
}

function Get-SessionInfo {
    param(
        [Parameter(Mandatory = $true)][string]$StatePath,
        [int]$LimitMinutes = 0
    )
    $unknown = [pscustomobject]@{
        StartedAt = $null; AgeMinutes = $null; DeadlineAt = $null; BackedUp = $false
    }
    if (-not (Test-Path -LiteralPath $StatePath)) { return $unknown }
    try {
        $state = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
        $started = [datetime]::Parse([string]$state.started_at,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AdjustToUniversal)
        $limit = if ($LimitMinutes -gt 0) { $LimitMinutes } else { 360 }
        $now = (Get-Date).ToUniversalTime()
        return [pscustomobject]@{
            StartedAt = $started.ToString("o")
            AgeMinutes = [math]::Round(($now - $started).TotalMinutes, 1)
            DeadlineAt = $started.AddMinutes($limit).ToString("o")
            BackedUp = -not [string]::IsNullOrWhiteSpace([string]$state.backed_up_at)
        }
    } catch {
        return $unknown
    }
}

function Get-MachineStatus {
    param(
        [string]$StateDirPath = "",
        [string]$BackupDirPath = "",
        [string]$HostNameOverride = "",
        [double]$TotalRamMBOverride = 0,
        [string]$RdStatusOverride = "",
        [string]$RdStartupOverride = "",
        [AllowNull()][Nullable[bool]]$PortListeningOverride = $null,
        [string[]]$PortAddressesOverride = @(),
        [string]$TailscaleBackendOverride = "",
        [string]$TailscaleIpOverride = "",
        [string]$AccountExistsOverride = ""
    )
    if ([string]::IsNullOrWhiteSpace($StateDirPath)) {
        $StateDirPath = Get-EnvOrDefault -Name "PENNY_STATE_DIR" -Default "C:\PennyDesk\state"
    }
    if ([string]::IsNullOrWhiteSpace($BackupDirPath)) {
        $BackupDirPath = Get-EnvOrDefault -Name "PENNY_BACKUP_REMOTE" -Default "C:\PennyDesk\backups"
    }

    $hostName = if ($HostNameOverride) { $HostNameOverride } else { [string]$env:COMPUTERNAME }
    $ramMB = if ($TotalRamMBOverride -gt 0) { $TotalRamMBOverride } else { Get-TotalPhysicalRamMB }
    $limitGB = Get-RamLimitGB

    if ($RdStatusOverride -or $RdStartupOverride) {
        $rdState = [pscustomobject]@{
            Status = if ($RdStatusOverride) { $RdStatusOverride } else { "Unknown" }
            StartupType = if ($RdStartupOverride) { $RdStartupOverride } else { "Unknown" }
        }
    } else {
        $rdState = Get-RdpServiceState
    }

    if ($null -ne $PortListeningOverride) {
        $listener = [pscustomobject]@{ Listening = [bool]$PortListeningOverride; Addresses = @($PortAddressesOverride) }
    } else {
        $listener = Get-RdpListenerInfo
    }

    if ($TailscaleBackendOverride -or $TailscaleIpOverride) {
        $tsLive = [pscustomobject]@{
            Installed = $true; BackendState = $TailscaleBackendOverride
            IPv4 = $TailscaleIpOverride; Online = (-not [string]::IsNullOrWhiteSpace($TailscaleIpOverride))
        }
    } else {
        $tsLive = Get-TailscaleLiveStatus
    }

    $tsEnabled = $false; $tsConfigError = $null
    try {
        $liveConnected = ($tsLive.BackendState -eq "Running" -and -not [string]::IsNullOrWhiteSpace([string]$tsLive.IPv4))
        $tsPlan = Get-TailscalePlan -Toggle ([Environment]::GetEnvironmentVariable("PENNY_TAILSCALE")) `
            -HasAuthKey (-not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable("TS_AUTHKEY"))) `
            -ExistingConnected $liveConnected
        $tsEnabled = $tsPlan.Enabled
    } catch {
        $tsConfigError = $_.Exception.Message
    }

    $user = Get-EnvOrDefault -Name "RDP_USER" -Default "penny"
    $accountExists = $null
    if ($AccountExistsOverride -eq "true") { $accountExists = $true }
    elseif ($AccountExistsOverride -eq "false") { $accountExists = $false }
    else {
        try { $accountExists = [bool](Get-LocalUser -Name $user -ErrorAction Stop) }
        catch { $accountExists = $false }
    }

    $conn = $null
    $connPath = Join-Path $StateDirPath "connection.local.json"
    if (Test-Path -LiteralPath $connPath) {
        try { $conn = Get-Content -LiteralPath $connPath -Raw | ConvertFrom-Json } catch { $conn = $null }
    }

    $session = Get-SessionInfo -StatePath (Join-Path $StateDirPath "session-state.json")

    return [pscustomobject][ordered]@{
        checked_at = (Get-Date).ToUniversalTime().ToString("o")
        hostname = $hostName
        ram_total_mb = [math]::Round([double]$ramMB, 0)
        ram_limit_gb = $limitGB
        ram_within_limit = (Test-WithinRamLimit -TotalMB $ramMB -LimitValue $limitGB.ToString([System.Globalization.CultureInfo]::InvariantCulture))
        rdp_service_status = [string]$rdState.Status
        rdp_service_startup = [string]$rdState.StartupType
        port_3389_listening = [bool]$listener.Listening
        port_3389_addresses = @($listener.Addresses)
        tailscale_enabled_configured = $tsEnabled
        tailscale_config_error = $tsConfigError
        tailscale_installed = [bool]$tsLive.Installed
        tailscale_backend_state = [string]$tsLive.BackendState
        tailscale_ipv4 = [string]$tsLive.IPv4
        rdp_user = $user
        rdp_account_exists = $accountExists
        access_mode = if ($conn -and $conn.access_mode) { [string]$conn.access_mode } else { "unknown" }
        provisioned_ip = if ($conn -and $conn.ip) { [string]$conn.ip } else { "" }
        session_started_at = $session.StartedAt
        session_age_minutes = $session.AgeMinutes
        session_deadline_at = $session.DeadlineAt
        session_backed_up = [bool]$session.BackedUp
        latest_backup = (Get-LatestBackupInfo -Dir $BackupDirPath)
    }
}

function Publish-MachineStatus {
    param(
        [Parameter(Mandatory = $true)]$Status,
        [Parameter(Mandatory = $true)][string]$StateDirPath
    )
    Ensure-Directory $StateDirPath
    $Status | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $StateDirPath "status.local.json") -Encoding UTF8
    $lines = @(
        "PENNY STATUS checked_at=$($Status.checked_at) host=$($Status.hostname)",
        "RAM actual_mb=$($Status.ram_total_mb) limit_gb=$($Status.ram_limit_gb) within_limit=$($Status.ram_within_limit)",
        "RDP service=$($Status.rdp_service_status)/$($Status.rdp_service_startup) listening_3389=$($Status.port_3389_listening) addresses=$(@($Status.port_3389_addresses) -join ',')",
        "Tailscale enabled=$($Status.tailscale_enabled_configured) installed=$($Status.tailscale_installed) backend=$($Status.tailscale_backend_state) ipv4=$($Status.tailscale_ipv4)",
        "Access mode=$($Status.access_mode) user=$($Status.rdp_user) account_exists=$($Status.rdp_account_exists)"
    )
    if ($Status.latest_backup) {
        $lines += "Latest backup: $($Status.latest_backup.Name) ($($Status.latest_backup.SizeBytes) bytes)"
    } else {
        $lines += "Latest backup: none found in backup folder"
    }
    foreach ($line in $lines) { Write-Host (Protect-LogText -Text $line) }
}

if (-not $LibraryOnly -and $MyInvocation.InvocationName -ne ".") {
    $status = Get-MachineStatus -StateDirPath $StateDir -BackupDirPath $BackupDir
    $stateDirResolved = if ($StateDir) { $StateDir } else { Get-EnvOrDefault -Name "PENNY_STATE_DIR" -Default "C:\PennyDesk\state" }
    Publish-MachineStatus -Status $status -StateDirPath $stateDirResolved
}
