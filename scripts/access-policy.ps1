#Requires -Version 5.1
<#
.SYNOPSIS
  Decides HOW the RDP port may be reached, and refuses unsafe configurations.

.DESCRIPTION
  Policy (enforced, not advisory):
    * Tailscale enabled  -> firewall allows TCP 3389 ONLY from the Tailscale
      CGNAT range 100.64.0.0/10. No public/LAN rule is created.
    * Tailscale disabled -> firewall allows 3389 only from an explicitly
      configured PRIVATE/LAN CIDR (RFC1918, loopback or the CGNAT range),
      fully contained in a private range. A public CIDR is rejected.
    * Neither            -> NO inbound 3389 firewall rule at all. RDP runs,
      but is reachable only from the machine console itself.

  Tailscale toggle resolution (PENNY_TAILSCALE):
    unset          -> enabled iff a TS_AUTHKEY secret is present
    1/true/yes/on  -> enabled; throws if no auth key is configured
    0/false/no/off -> disabled (setup also runs `tailscale down` when real)
#>
param([switch]$LibraryOnly)

$ErrorActionPreference = "Stop"

function Get-TailscaleCidr { return "100.64.0.0/10" }

function ConvertTo-IPv4UInt32 {
    param([AllowNull()][AllowEmptyString()][string]$Ip)
    if ([string]::IsNullOrWhiteSpace($Ip)) { return $null }
    $addr = $null
    if (-not [System.Net.IPAddress]::TryParse($Ip.Trim(), [ref]$addr)) { return $null }
    if ($addr.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { return $null }
    $bytes = $addr.GetAddressBytes()
    # Cast each byte BEFORE shifting: PowerShell would otherwise shift in
    # signed 32-bit and overflow for addresses >= 128.0.0.0 (e.g. 203.x),
    # misclassifying public IPs as private.
    return (([uint64]$bytes[0] -shl 24) -bor ([uint64]$bytes[1] -shl 16) -bor ([uint64]$bytes[2] -shl 8) -bor [uint64]$bytes[3])
}

function Test-IsPrivateCidr {
    <# True iff the CIDR is valid IPv4 AND fully contained in a private range. #>
    param([AllowNull()][AllowEmptyString()][string]$Cidr)
    if ([string]::IsNullOrWhiteSpace($Cidr)) { return $false }
    $parts = $Cidr.Trim() -split "/"
    if ($parts.Count -ne 2) { return $false }
    $ip = ConvertTo-IPv4UInt32 -Ip $parts[0]
    if ($null -eq $ip) { return $false }
    $prefix = 0
    if (-not [int]::TryParse($parts[1], [ref]$prefix) -or $prefix -lt 0 -or $prefix -gt 32) { return $false }

    $blockSize = [uint64]1 -shl (32 - $prefix)
    if ($prefix -eq 0) { $blockSize = [uint64]4294967296 }
    $mask = if ($prefix -eq 0) { [uint64]0 } else { ([uint64]::MaxValue -shl (32 - $prefix)) }
    $start = $ip -band $mask
    $end = $start + $blockSize - 1

    $ranges = @(
        @("10.0.0.0", 8), @("172.16.0.0", 12), @("192.168.0.0", 16),
        @("100.64.0.0", 10), @("127.0.0.0", 8)
    )
    foreach ($range in $ranges) {
        $rStart = ConvertTo-IPv4UInt32 -Ip $range[0]
        $rSize = [uint64]1 -shl (32 - [int]$range[1])
        $rEnd = $rStart + $rSize - 1
        if ($start -ge $rStart -and $end -le $rEnd) { return $true }
    }
    return $false
}

function Get-TailscaleEnabled {
    param(
        [AllowNull()][AllowEmptyString()][string]$Toggle = "",
        [Parameter(Mandatory = $true)][bool]$HasAuthKey
    )
    $t = ([string]$Toggle).Trim().ToLowerInvariant()
    if ($t -eq "") { return $HasAuthKey }
    if ($t -in @("1", "true", "yes", "on")) {
        if (-not $HasAuthKey) {
            throw "PENNY_TAILSCALE is enabled ($t) but no TS_AUTHKEY secret is configured. Set the TS_AUTHKEY secret or set PENNY_TAILSCALE=0."
        }
        return $true
    }
    if ($t -in @("0", "false", "no", "off")) { return $false }
    throw "Invalid PENNY_TAILSCALE value '$Toggle'. Use empty (auto), 1, or 0."
}

function Get-TailscalePlan {
    <#
      Decides how setup should treat Tailscale:
        JoinNeeded    - configured (key/toggle) -> run `tailscale up`
        UseExisting   - machine is ALREADY connected (e.g. signed in
                        interactively on the RDP machine) -> no key needed,
                        no join; access mode still becomes "tailscale"
        ExplicitlyDisabled - PENNY_TAILSCALE=0 -> caller runs tailscale down
      A PENNY_TAILSCALE=1 requirement is satisfied by a live connection
      even without a TS_AUTHKEY secret; without either, it throws.
    #>
    param(
        [AllowNull()][AllowEmptyString()][string]$Toggle = "",
        [Parameter(Mandatory = $true)][bool]$HasAuthKey,
        [bool]$ExistingConnected = $false,
        [switch]$DryRun
    )
    $t = ([string]$Toggle).Trim().ToLowerInvariant()
    if ($t -in @("0", "false", "no", "off")) {
        return [pscustomobject]@{ Enabled = $false; JoinNeeded = $false; UseExisting = $false; ExplicitlyDisabled = $true }
    }
    $isOnToggle = $t -in @("1", "true", "yes", "on")
    if ($isOnToggle -and -not $HasAuthKey) {
        if ($ExistingConnected -and -not $DryRun) {
            return [pscustomobject]@{ Enabled = $true; JoinNeeded = $false; UseExisting = $true; ExplicitlyDisabled = $false }
        }
        throw "PENNY_TAILSCALE is enabled ($t) but no TS_AUTHKEY secret is configured and no existing Tailscale connection was found. Set the TS_AUTHKEY secret, sign in to Tailscale on this machine first, or set PENNY_TAILSCALE=0."
    }
    $configEnabled = Get-TailscaleEnabled -Toggle $Toggle -HasAuthKey $HasAuthKey
    if ($configEnabled) {
        return [pscustomobject]@{ Enabled = $true; JoinNeeded = $true; UseExisting = $false; ExplicitlyDisabled = $false }
    }
    if ($ExistingConnected -and -not $DryRun) {
        return [pscustomobject]@{ Enabled = $true; JoinNeeded = $false; UseExisting = $true; ExplicitlyDisabled = $false }
    }
    return [pscustomobject]@{ Enabled = $false; JoinNeeded = $false; UseExisting = $false; ExplicitlyDisabled = $false }
}

function Resolve-RdpAccessMode {
    param(
        [AllowNull()][AllowEmptyString()][string]$Toggle = "",
        [Parameter(Mandatory = $true)][bool]$HasAuthKey,
        [AllowNull()][AllowEmptyString()][string]$AllowedCidr = "",
        # Planning/DryRun callers pass $true (join assumed to succeed). The
        # real setup passes the actual post-join state.
        [bool]$TailscaleConnected = $true
    )
    $enabled = Get-TailscaleEnabled -Toggle $Toggle -HasAuthKey $HasAuthKey
    if ($enabled) {
        if (-not $TailscaleConnected) {
            throw "Tailscale is enabled in configuration but the client is not connected. Refusing to open any other RDP path."
        }
        return [pscustomobject]@{
            Mode = "tailscale"; FirewallCidr = (Get-TailscaleCidr); TailscaleEnabled = $true
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($AllowedCidr)) {
        if (-not (Test-IsPrivateCidr -Cidr $AllowedCidr)) {
            throw ("RDP_ALLOWED_CIDR '$AllowedCidr' is not a private/LAN CIDR. Public exposure of port 3389 is refused: " +
                   "enable Tailscale (TS_AUTHKEY secret) or configure a private/LAN CIDR for same-network access.")
        }
        return [pscustomobject]@{
            Mode = "private-cidr"; FirewallCidr = $AllowedCidr.Trim(); TailscaleEnabled = $false
        }
    }
    return [pscustomobject]@{
        Mode = "none"; FirewallCidr = ""; TailscaleEnabled = $false
    }
}

function Assert-RdpAccessConfiguration {
    <# Workflow/setup pre-flight: throws with an actionable message on bad config. #>
    param(
        [AllowNull()][AllowEmptyString()][string]$Toggle = "",
        [Parameter(Mandatory = $true)][bool]$HasAuthKey,
        [AllowNull()][AllowEmptyString()][string]$AllowedCidr = ""
    )
    return (Resolve-RdpAccessMode -Toggle $Toggle -HasAuthKey $HasAuthKey `
        -AllowedCidr $AllowedCidr -TailscaleConnected $true)
}
