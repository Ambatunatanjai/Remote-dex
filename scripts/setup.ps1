#Requires -Version 5.1
<#
.SYNOPSIS
  Builds the Penny Windows desktop on a persistent Windows machine/VM
  that hosts the self-hosted GitHub Actions runner (labels: self-hosted,
  Windows, X64). It is NOT run as a long-lived GitHub-hosted job.

.DESCRIPTION
  Changes versus the original script (see CHANGELOG.md):
    * The desktop account password is validated, NLA is enforced
      (UserAuthentication = 1; the original disabled it), and the RDP
      firewall follows access-policy.ps1: Tailscale CGNAT range only when
      Tailscale is on, a private CIDR only when explicitly configured,
      otherwise no inbound 3389 rule at all. The built-in any-source
      firewall group is never enabled.
    * The total physical RAM is asserted against the 8 GB cap
      (ram-limit.ps1) before anything else is configured.
    * The Tailscale auth key is passed through the TS_AUTHKEY environment
      variable, never as a command-line argument.
    * The wallpaper is opt-in (PENNY_WALLPAPER_URL) instead of a hard-coded
      third-party URL downloaded over implicit TLS defaults.
    * Connection details are written to a local state file (git-ignored,
      never committed). The password is never printed.
    * Instead of sleep-looping until a runner timeout kills the job, this
      script registers a session watcher + hourly backup tasks and exits;
      the machine itself provides the persistent session.
    * -DryRun prints every intended change without applying it (used by the
      test suite; safe on a development machine).
#>
param(
    [switch]$DryRun,
    [switch]$LibraryOnly,
    [string]$StateDir = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "common.ps1") -LibraryOnly
. (Join-Path $PSScriptRoot "ram-limit.ps1") -LibraryOnly
. (Join-Path $PSScriptRoot "access-policy.ps1") -LibraryOnly

function Resolve-SessionMinutes {
    param([AllowNull()][AllowEmptyString()][string]$Value)
    $raw = $Value
    if ([string]::IsNullOrWhiteSpace($raw)) {
        $raw = Get-EnvOrDefault -Name "PENNY_SESSION_MINUTES" -Default ""
    }
    if ([string]::IsNullOrWhiteSpace($raw)) {
        $raw = Get-EnvOrDefault -Name "SESSION_MINUTES" -Default "360"
    }
    $minutes = 0
    if (-not [int]::TryParse($raw.Trim(), [ref]$minutes)) {
        # Empty/missing is the historical failure mode of the original
        # script ([int]$env:SESSION_MINUTES on an unset secret). Fail with a
        # message that says exactly what to set instead.
        throw "Session minutes value '$raw' is not an integer. Set PENNY_SESSION_MINUTES (e.g. 360)."
    }
    if ($minutes -lt 60) {
        Write-Host "[PENNY] session minutes $minutes is below the 60-minute floor; using 60."
        $minutes = 60
    }
    if ($minutes -gt 360) {
        Write-Host "[PENNY] session rotation is capped at 360 minutes by design; using 360."
        $minutes = 360
    }
    return $minutes
}

function Test-StrongPassword {
    param([Parameter(Mandatory = $true)][string]$Password)
    if ($Password.Length -lt 12) {
        throw "RDP password must be at least 12 characters (got $($Password.Length))."
    }
    $classes = 0
    # -cmatch: PowerShell -match is case-insensitive and would count both
    # cases for any letter, inflating the class score.
    if ($Password -cmatch '[a-z]') { $classes++ }
    if ($Password -cmatch '[A-Z]') { $classes++ }
    if ($Password -cmatch '\d') { $classes++ }
    if ($Password -cmatch '[^A-Za-z0-9]') { $classes++ }
    if ($classes -lt 3) {
        throw "RDP password must mix at least 3 of: lowercase, uppercase, digit, symbol."
    }
}

function New-PennyDirectories {
    param([switch]$DryRun)
    foreach ($dir in @("C:\PennyData", "C:\PennyDesk\state", "C:\PennyDesk\scripts", "C:\PennyDesk\config")) {
        if ($DryRun) { Write-Host "[DRYRUN] ensure directory $dir" }
        else { Ensure-Directory $dir }
    }
}

function Set-DesktopAccount {
    # The password necessarily arrives as a plain string (GitHub secret ->
    # environment). It is converted to SecureString immediately below for
    # New-LocalUser, never logged, and never written to disk by this script.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSAvoidUsingUsernameAndPasswordParams", "",
        Justification = "Secret arrives as an env string by design; see comment above.")]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSAvoidUsingConvertToSecureStringWithPlainText", "",
        Justification = "Required boundary conversion; the SecureString result is used only for New-LocalUser/Set-LocalUser.")]
    param(
        [Parameter(Mandatory = $true)][string]$User,
        # AllowEmptyString: -DryRun previews must work without a real password;
        # Invoke-PennySetup enforces presence + strength before any real run.
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Password,
        [switch]$DryRun
    )
    if ($DryRun) {
        Write-Host "[DRYRUN] create/update local user '$User', add to Administrators + Remote Desktop Users"
        return
    }
    $secure = ConvertTo-SecureString $Password -AsPlainText -Force
    if (-not (Get-LocalUser -Name $User -ErrorAction SilentlyContinue)) {
        New-LocalUser -Name $User -Password $secure -FullName "Penny" -PasswordNeverExpires | Out-Null
    } else {
        Set-LocalUser -Name $User -Password $secure
    }
    Add-LocalGroupMember -Group "Administrators" -Member $User -ErrorAction SilentlyContinue
    Add-LocalGroupMember -Group "Remote Desktop Users" -Member $User -ErrorAction SilentlyContinue
    Write-Host "Desktop account '$User' is ready. (Password is never printed.)"
}

function Set-RdpConfiguration {
    <# Applies the access-policy decision. There is intentionally NO code
       path that enables the built-in "Remote Desktop" firewall group:
       that group allows 3389 from any source. The built-in group is
       disabled on every run, and at most one scoped rule (Tailscale
       CGNAT range, or an explicitly private CIDR) is created. #>
    param(
        [Parameter(Mandatory = $true)][ValidateSet("tailscale", "private-cidr", "none")][string]$AccessMode,
        [AllowEmptyString()][string]$FirewallCidr = "",
        [switch]$DryRun
    )
    if ($DryRun) {
        Write-Host "[DRYRUN] enable RDP (fDenyTSConnections=0), enforce NLA (UserAuthentication=1), access mode=$AccessMode"
        Write-Host "[DRYRUN] firewall: disable built-in Remote Desktop group (no any-source rule is ever enabled)"
        if (-not [string]::IsNullOrWhiteSpace($FirewallCidr)) {
            Write-Host "[DRYRUN] firewall: allow TCP 3389 from $FirewallCidr only"
        } else {
            Write-Host "[DRYRUN] firewall: NO inbound 3389 rule (local console only until Tailscale/private CIDR is configured)"
        }
        Write-Host "[DRYRUN] TermService startup=Automatic, start service"
        return
    }

    Set-ItemProperty -Path "HKLM:\System\CurrentControlSet\Control\Terminal Server" -Name "fDenyTSConnections" -Value 0
    # NLA stays ON. The original script set this to 0, which weakens RDP
    # against pre-auth attacks; do not reintroduce that.
    Set-ItemProperty -Path "HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp" -Name "UserAuthentication" -Value 1

    Disable-NetFirewallRule -DisplayGroup "Remote Desktop" -ErrorAction SilentlyContinue
    $existing = Get-NetFirewallRule -DisplayName "Penny RDP (scoped)" -ErrorAction SilentlyContinue
    if ($existing) { Remove-NetFirewallRule -DisplayName "Penny RDP (scoped)" -ErrorAction SilentlyContinue }
    if (-not [string]::IsNullOrWhiteSpace($FirewallCidr)) {
        New-NetFirewallRule -DisplayName "Penny RDP (scoped)" -Direction Inbound -Action Allow `
            -Protocol TCP -LocalPort 3389 -RemoteAddress $FirewallCidr -Profile Any | Out-Null
        Write-Host "Firewall: TCP 3389 allowed from $FirewallCidr only (access mode: $AccessMode)."
    } else {
        Write-Warning "Access mode 'none': no inbound 3389 firewall rule created. RDP is reachable only from this machine's console until Tailscale or a private CIDR is configured."
    }

    Set-Service -Name TermService -StartupType Automatic
    Start-Service TermService
    Write-Host "Remote Desktop is listening on port 3389 (NLA enforced)."
}

function Set-WallpaperFromUrl {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [switch]$DryRun
    )
    if ($DryRun) {
        Write-Host "[DRYRUN] download wallpaper from configured URL (TLS 1.2, max 20 MB) and apply"
        return
    }
    [Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $wallpaper = "C:\Users\Public\penny-wallpaper.jpg"
    Invoke-WebRequest -Uri $Url -OutFile $wallpaper -UseBasicParsing
    $size = (Get-Item -LiteralPath $wallpaper).Length
    if ($size -gt 20MB) {
        Remove-Item -LiteralPath $wallpaper -Force -ErrorAction SilentlyContinue
        throw "Configured wallpaper exceeds the 20 MB safety cap ($size bytes); not applied."
    }
    $personal = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\PersonalizationCSP"
    New-Item -Path $personal -Force | Out-Null
    Set-ItemProperty -Path $personal -Name "DesktopImagePath" -Value $wallpaper
    Set-ItemProperty -Path $personal -Name "DesktopImageUrl" -Value $wallpaper
    Set-ItemProperty -Path $personal -Name "DesktopImageStatus" -Value 1 -Type DWord
    Set-ItemProperty -Path "HKCU:\Control Panel\Desktop" -Name "Wallpaper" -Value $wallpaper
    Set-ItemProperty -Path "HKCU:\Control Panel\Desktop" -Name "WallpaperStyle" -Value "10"
    Set-ItemProperty -Path "HKCU:\Control Panel\Desktop" -Name "TileWallpaper" -Value "0"
    Add-Type -TypeDefinition 'using System.Runtime.InteropServices; public class PennyWall { [DllImport("user32.dll")] public static extern int SystemParametersInfo(int action, int param, string value, int update); }' -ErrorAction SilentlyContinue
    [void][PennyWall]::SystemParametersInfo(20, 0, $wallpaper, 3)
    Write-Host "Wallpaper applied."
}

function Get-TailscaleIpv4 {
    $exe = "C:\Program Files\Tailscale\tailscale.exe"
    if (Test-Path -LiteralPath $exe) {
        $out = & $exe ip -4 2>$null
        if ($LASTEXITCODE -eq 0 -and $out) { return ([string]($out | Select-Object -First 1)).Trim() }
    }
    return ""
}

function Disable-TailscaleNetwork {
    <# Explicit PENNY_TAILSCALE=0: disconnect the client (does not delete
       the machine from the tailnet; `tailscale down` only). #>
    param([switch]$DryRun)
    $exe = "C:\Program Files\Tailscale\tailscale.exe"
    if ($DryRun) {
        Write-Host "[DRYRUN] tailscale down (PENNY_TAILSCALE explicitly disabled)"
        return
    }
    if (Test-Path -LiteralPath $exe) {
        & $exe down 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "Tailscale disconnected (PENNY_TAILSCALE=0)."
        } else {
            Write-Host "[PENNY] tailscale down returned exit $LASTEXITCODE; continuing (firewall policy still applied)."
        }
    }
}

function Join-TailscaleNetwork {
    param(
        [AllowNull()][AllowEmptyString()][string]$AuthKey = "",
        [Parameter(Mandatory = $true)][string]$HostName,
        [switch]$DryRun
    )
    if ([string]::IsNullOrWhiteSpace($AuthKey)) {
        Write-Host "[PENNY] Tailscale skipped: no TS_AUTHKEY configured."
        return ""
    }
    if ($DryRun) {
        Write-Host "[DRYRUN] tailscale up --hostname $HostName --unattended --accept-dns=false (key via TS_AUTHKEY env, never argv)"
        return ""
    }
    [Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $tailscale = "C:\Program Files\Tailscale\tailscale.exe"
    if (-not (Test-Path -LiteralPath $tailscale)) {
        $installer = Join-Path $env:TEMP "tailscale-setup.exe"
        Invoke-WebRequest -Uri "https://pkgs.tailscale.com/stable/tailscale-setup-latest.exe" -OutFile $installer -UseBasicParsing
        Start-Process -FilePath $installer -ArgumentList "/quiet" -Wait
    }
    # The CLI reads TS_AUTHKEY from the environment; keeping the key out of
    # argv keeps it out of process listings and CI command echo.
    $env:TS_AUTHKEY = $AuthKey
    & $tailscale up --hostname $HostName --unattended --accept-dns=false
    if ($LASTEXITCODE -ne 0) {
        throw "Tailscale could not join the network. Check that the auth key is still valid (its value is never printed)."
    }
    $ip = Get-TailscaleIpv4
    Write-Host "Tailnet address: $ip"
    return $ip
}

function Get-PrimaryIpv4 {
    param([AllowNull()][AllowEmptyString()][string]$TailscaleIp = "")
    if (-not [string]::IsNullOrWhiteSpace($TailscaleIp)) { return $TailscaleIp }
    try {
        $addr = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' } |
            Select-Object -First 1
        if ($addr) { return [string]$addr.IPAddress }
    } catch { }
    return ""
}

function Register-PennyScheduledTasks {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptDir,
        [bool]$AutoRotate = $false,
        [switch]$DryRun
    )
    $backupScript = Join-Path $ScriptDir "backup.ps1"
    $watcherScript = Join-Path $ScriptDir "session-watcher.ps1"
    if ($DryRun) {
        Write-Host "[DRYRUN] register tasks: PennyBackupHourly (backup.ps1 hourly), PennySessionWatcher (watcher every 5 min, auto-rotate=$AutoRotate)"
        return
    }
    $psExe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"

    $backupAction = New-ScheduledTaskAction -Execute $psExe `
        -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$backupScript`""
    $backupTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddHours(1) `
        -RepetitionInterval (New-TimeSpan -Hours 1) -RepetitionDuration (New-TimeSpan -Days 3650)
    Register-ScheduledTask -TaskName "PennyBackupHourly" -Action $backupAction -Trigger $backupTrigger `
        -RunLevel Highest -Force | Out-Null

    if ($AutoRotate) {
        $watcherArg = "-NoProfile -ExecutionPolicy Bypass -Command `"`$env:PENNY_AUTO_ROTATE='1'; & '$watcherScript'`""
    } else {
        $watcherArg = "-NoProfile -ExecutionPolicy Bypass -File `"$watcherScript`""
    }
    $watcherAction = New-ScheduledTaskAction -Execute $psExe -Argument $watcherArg
    $watcherTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) `
        -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
    Register-ScheduledTask -TaskName "PennySessionWatcher" -Action $watcherAction -Trigger $watcherTrigger `
        -RunLevel Highest -Force | Out-Null
    Write-Host "Scheduled tasks registered: PennyBackupHourly, PennySessionWatcher."
}

function Publish-ConnectionInfo {
    <# Writes connection details to a LOCAL state file and to the log.
       The file is git-ignored and must never be committed (the original
       script committed a live IP + run id to the repository). #>
    param(
        [Parameter(Mandatory = $true)][string]$Ip,
        [Parameter(Mandatory = $true)][string]$User,
        [Parameter(Mandatory = $true)][string]$HostNameText,
        [Parameter(Mandatory = $true)][int]$Minutes,
        [Parameter(Mandatory = $true)][string]$StateDirPath,
        [string]$AccessMode = "unknown",
        [bool]$TailscaleEnabled = $false,
        [switch]$DryRun
    )
    $started = (Get-Date).ToUniversalTime()
    $expires = $started.AddMinutes($Minutes)
    $remotelyReachable = ($AccessMode -eq "tailscale" -or $AccessMode -eq "private-cidr")
    $info = [ordered]@{
        ready             = $remotelyReachable
        status            = if ($remotelyReachable) { "ready" } else { "local-only" }
        hostname          = $HostNameText
        ip                = $Ip
        username          = $User
        port              = 3389
        access_mode       = $AccessMode
        tailscale_enabled = $TailscaleEnabled
        remote_reachable  = $remotelyReachable
        ram_limit_gb      = (Get-RamLimitGB)
        started_at        = $started.ToString("o")
        expires_at        = $expires.ToString("o")
        rotation_after    = "backup + reboot at expiry; see docs/BACKUP-RESTORE.md"
        password_note     = "Password is the RDP_PASSWORD secret you configured in GitHub. It is never printed or stored in this file."
    }
    if (-not $DryRun) {
        Ensure-Directory $StateDirPath
        $info | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $StateDirPath "connection.local.json") -Encoding UTF8
    }
    $lines = @(
        "================ PENNY RDP CONNECTION ================",
        "Status   : $($info.status)",
        "Host     : $HostNameText",
        "Address  : $Ip",
        "Port     : 3389",
        "Username : $User",
        "Access   : $AccessMode (tailscale_enabled=$TailscaleEnabled)",
        "Password : (not shown - use the secret you configured)",
        "RAM cap  : $((Get-RamLimitGB)) GB (enforced at provisioning + guest level)",
        "Rotation : backup before $($expires.ToString('o'))",
        "========================================================"
    )
    foreach ($line in $lines) { Write-Host (Protect-LogText -Text $line) }
    return $info
}

function Invoke-PennySetup {
    param(
        [switch]$DryRun,
        [string]$StateDirPath = ""
    )
    [Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    if ([string]::IsNullOrWhiteSpace($StateDirPath)) {
        $StateDirPath = Get-EnvOrDefault -Name "PENNY_STATE_DIR" -Default "C:\PennyDesk\state"
    }

    Write-Step "Enforcing the 8 GB RAM ceiling"
    if ($DryRun) {
        Write-Host "[DRYRUN] assert physical RAM <= $((Get-RamLimitGB)) GB and pin WSL2 memory"
    } else {
        $ram = Apply-RamLimit
        Write-Host "RAM cap enforced: $($ram.LimitGB) GB (physical $($ram.PhysicalMB) MB, within limit)."
    }

    Write-Step "Preparing directories and machine settings"
    New-PennyDirectories -DryRun:$DryRun
    if (-not $DryRun) {
        # Machine-wide settings so scheduled tasks (SYSTEM) inherit them.
        [Environment]::SetEnvironmentVariable("PENNY_RAM_LIMIT_GB", [string](Get-RamLimitGB), "Machine")
        foreach ($pair in @(
            @("PENNY_BACKUP_REMOTE", ""), @("PENNY_TAILSCALE", ""),
            @("PENNY_SESSION_MINUTES", ""), @("PENNY_AUTO_ROTATE", "")
        )) {
            $current = [Environment]::GetEnvironmentVariable($pair[0], "Process")
            if (-not [string]::IsNullOrWhiteSpace($current)) {
                [Environment]::SetEnvironmentVariable($pair[0], $current, "Machine")
            }
        }
    }

    $user = Get-EnvOrDefault -Name "RDP_USER" -Default "penny"
    $password = [Environment]::GetEnvironmentVariable("RDP_PASSWORD")
    if ([string]::IsNullOrWhiteSpace($password)) {
        $password = [Environment]::GetEnvironmentVariable("PENNY_RDP_PASSWORD")
    }
    if (-not $DryRun) {
        if ([string]::IsNullOrWhiteSpace($password)) {
            throw "RDP_PASSWORD is not set. Provide it via the GitHub secret / environment (never hard-code it in the repo)."
        }
        Test-StrongPassword -Password $password
    }

    Write-Step "Creating the desktop account"
    Set-DesktopAccount -User $user -Password $password -DryRun:$DryRun

    # Resolve the access policy BEFORE touching the firewall. Tailscale is
    # joined first so the firewall decision uses the real connection state;
    # a public CIDR is refused here (see access-policy.ps1).
    $cidr = Get-EnvOrDefault -Name "RDP_ALLOWED_CIDR" -Default ""
    $tsToggle = [Environment]::GetEnvironmentVariable("PENNY_TAILSCALE")
    $tsKey = Get-EnvOrDefault -Name "TS_AUTHKEY" -Default ""
    $hasTsKey = -not [string]::IsNullOrWhiteSpace($tsKey)
    # (Resolved into $tsPlan below, which also honours an existing login.)

    $minutes = Resolve-SessionMinutes -Value ""
    $env:PENNY_SESSION_MINUTES = [string]$minutes
    $runId = Get-EnvOrDefault -Name "GITHUB_RUN_ID" -Default ""
    $hostName = if (-not [string]::IsNullOrWhiteSpace($runId)) { "penny-$runId" } else { "penny-$env:COMPUTERNAME".ToLowerInvariant() }

    # A machine already signed in to Tailscale (interactive login on the
    # RDP console) counts as Tailscale-enabled without any auth key secret.
    $preTsIp = ""
    if (-not $DryRun) { $preTsIp = Get-TailscaleIpv4 }
    $tsPlan = Get-TailscalePlan -Toggle $tsToggle -HasAuthKey $hasTsKey `
        -ExistingConnected (-not [string]::IsNullOrWhiteSpace($preTsIp)) -DryRun:$DryRun
    $tsEnabled = $tsPlan.Enabled
    $tsIp = $preTsIp
    if ($tsPlan.JoinNeeded) {
        Write-Step "Joining Tailscale network (before firewall configuration)"
        $tsIp = Join-TailscaleNetwork -AuthKey $tsKey -HostName $hostName -DryRun:$DryRun
    } elseif ($tsPlan.UseExisting) {
        Write-Step "Using the existing Tailscale login on this machine (no auth key join needed)"
        Write-Host "Tailscale address already present: $tsIp"
    } else {
        Write-Step "Tailscale disabled or not configured"
        if ($tsPlan.ExplicitlyDisabled) {
            Disable-TailscaleNetwork -DryRun:$DryRun
        }
    }

    $accessToggle = if ($tsPlan.UseExisting) { "1" } else { $tsToggle }
    $accessHasKey = $hasTsKey -or $tsPlan.UseExisting
    $access = Resolve-RdpAccessMode -Toggle $accessToggle -HasAuthKey $accessHasKey `
        -AllowedCidr $cidr `
        -TailscaleConnected:($tsEnabled -and ($DryRun -or -not [string]::IsNullOrWhiteSpace($tsIp)))
    Write-Step "Access policy resolved: mode=$($access.Mode) firewall_cidr=$(if ($access.FirewallCidr) { $access.FirewallCidr } else { '(none)' })"

    Write-Step "Turning on Remote Desktop (NLA enforced, firewall per access policy)"
    Set-RdpConfiguration -AccessMode $access.Mode -FirewallCidr $access.FirewallCidr -DryRun:$DryRun

    $wallpaperUrl = Get-EnvOrDefault -Name "PENNY_WALLPAPER_URL" -Default ""
    if (-not [string]::IsNullOrWhiteSpace($wallpaperUrl)) {
        Write-Step "Setting wallpaper from configured URL"
        Set-WallpaperFromUrl -Url $wallpaperUrl -DryRun:$DryRun
    } else {
        Write-Step "Wallpaper skipped (PENNY_WALLPAPER_URL not set; the original hard-coded third-party URL was removed)"
    }

    Write-Step "Registering backup + session watcher tasks"
    $autoRotate = ConvertTo-EnvBool -Value ([Environment]::GetEnvironmentVariable("PENNY_AUTO_ROTATE"))
    Register-PennyScheduledTasks -ScriptDir $PSScriptRoot -AutoRotate $autoRotate -DryRun:$DryRun

    Write-Step "Publishing connection details (local state only, never committed)"
    $ip = Get-PrimaryIpv4 -TailscaleIp $tsIp
    if ([string]::IsNullOrWhiteSpace($ip)) { $ip = $env:COMPUTERNAME }
    $info = Publish-ConnectionInfo -Ip $ip -User $user -HostNameText $hostName `
        -Minutes $minutes -StateDirPath $StateDirPath `
        -AccessMode $access.Mode -TailscaleEnabled $tsEnabled -DryRun:$DryRun

    Write-Step "Desktop ready. This script exits now; the session is provided by this machine, not by holding a CI job open."
    Write-Host "[PENNY] next rotation/backup deadline: $($info.expires_at). See docs/BACKUP-RESTORE.md."
    return $info
}

if (-not $LibraryOnly -and $MyInvocation.InvocationName -ne ".") {
    $null = Invoke-PennySetup -DryRun:$DryRun -StateDirPath $StateDir
}
