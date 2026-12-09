#Requires -Version 5.1
<#
  Self-contained test suite for the PennyDesk PowerShell scripts.
  No Pester dependency (hosts here ship Pester 3.x, whose syntax differs).

  Run:  powershell -NoProfile -ExecutionPolicy Bypass -File tests\Run-Tests.ps1
  Exit code 0 = all assertions passed, 1 = at least one failure.
  Safe on a development machine: setup is exercised only in -DryRun mode and
  all file effects happen under a temp directory.
#>
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$script:Passed = 0
$script:Failed = 0
$script:Failures = @()

function Assert-True {
    param([string]$Name, [bool]$Condition)
    if ($Condition) {
        $script:Passed++
        Write-Host "[PASS] $Name" -ForegroundColor Green
    } else {
        $script:Failed++
        $script:Failures += $Name
        Write-Host "[FAIL] $Name" -ForegroundColor Red
    }
}

function Assert-Throws {
    param([string]$Name, [scriptblock]$Body)
    $threw = $false
    try { & $Body } catch { $threw = $true }
    Assert-True $Name $threw
}

# Clean environment slate for resolvers.
foreach ($n in @("PENNY_RAM_LIMIT_GB", "PENNY_SESSION_MINUTES", "SESSION_MINUTES",
                 "PENNY_BACKUP_REMOTE", "PENNY_BACKUP_BUCKET", "PENNY_BACKUP_SOURCES",
                 "PENNY_WALLPAPER_URL", "TS_AUTHKEY", "RDP_PASSWORD", "PENNY_RDP_PASSWORD")) {
    [Environment]::SetEnvironmentVariable($n, $null, "Process")
}

Write-Host "== 1. PowerShell parse check (all scripts) =="
$parseTargets = @(Get-ChildItem -LiteralPath (Join-Path $root "scripts") -Filter "*.ps1" -File)
foreach ($file in $parseTargets) {
    $tokens = $null; $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    Assert-True "parse $($file.Name) (errors: $(@($errors).Count))" (@($errors).Count -eq 0)
}

Write-Host "== Loading libraries =="
. (Join-Path $root "scripts\common.ps1") -LibraryOnly
. (Join-Path $root "scripts\ram-limit.ps1") -LibraryOnly
. (Join-Path $root "scripts\backup.ps1") -LibraryOnly
. (Join-Path $root "scripts\restore.ps1") -LibraryOnly
. (Join-Path $root "scripts\session-watcher.ps1") -LibraryOnly
. (Join-Path $root "scripts\setup.ps1") -LibraryOnly
. (Join-Path $root "scripts\access-policy.ps1") -LibraryOnly
. (Join-Path $root "scripts\rdp-service.ps1") -LibraryOnly
. (Join-Path $root "scripts\status.ps1") -LibraryOnly

Write-Host "== 2. RAM ceiling =="
Assert-True "default RAM limit is 8 GB" ((Get-RamLimitGB -Value "") -eq 8)
Assert-True "explicit 4 GB is accepted" ((Get-RamLimitGB -Value "4") -eq 4)
Assert-Throws "RAM limit above 8 GB is rejected" { $null = Get-RamLimitGB -Value "16" }
Assert-Throws "non-numeric RAM limit is rejected" { $null = Get-RamLimitGB -Value "eight" }
Assert-True "8192 MB is within 8 GB" (Test-WithinRamLimit -TotalMB 8192 -LimitValue "8")
Assert-True "16384 MB exceeds 8 GB" (-not (Test-WithinRamLimit -TotalMB 16384 -LimitValue "8"))
Assert-Throws "Assert-RamLimit refuses a 16 GB host" { $null = Assert-RamLimit -TotalMB 16384 -LimitValue "8" }

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("pennydesk-tests-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
try {
    $wslPath = Join-Path $testRoot "wsltest\.wslconfig"
    $applied = Apply-RamLimit -PhysicalRamMB 8192 -WslConfigPath $wslPath
    Assert-True "Apply-RamLimit reports within limit" ($applied.WithinLimit -eq $true)
    $wslContent = Get-Content -LiteralPath $wslPath -Raw
    Assert-True ".wslconfig pins memory=8GB" ($wslContent -match 'memory=8GB')

    $cmdExe = Join-Path $env:SystemRoot "System32\cmd.exe"
    $exitCode = Start-LimitedProcess -FilePath $cmdExe -ArgumentList "/c exit 0"
    Assert-True "Start-LimitedProcess runs a child under the Job Object (exit 0)" ($exitCode -eq 0)
} catch {
    Assert-True "RAM application block threw unexpectedly: $($_.Exception.Message)" $false
}

Write-Host "== 3. Session watcher decisions =="
Assert-True "age 0 -> none" ((Get-SessionAction -AgeMinutes 0 -LimitMinutesValue 360 -BackedUp $false) -eq "none")
Assert-True "age 331 (limit 360, lead 30) -> backup" ((Get-SessionAction -AgeMinutes 331 -LimitMinutesValue 360 -BackedUp $false) -eq "backup")
Assert-True "age 355 already backed up -> none" ((Get-SessionAction -AgeMinutes 355 -LimitMinutesValue 360 -BackedUp $true) -eq "none")
Assert-True "age 360 -> rotate" ((Get-SessionAction -AgeMinutes 360 -LimitMinutesValue 360 -BackedUp $true) -eq "rotate")

$statePath = Join-Path $testRoot "state\session-state.json"
$state = New-SessionState -Path $statePath
Assert-True "session state created" (Test-Path -LiteralPath $statePath)
$started = [datetime]::Parse([string]$state.started_at, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
$early = Invoke-SessionWatcher -StatePath $statePath -LimitMinutes 360 -DryRun -NowUtc ($started.AddMinutes(10))
Assert-True "watcher at +10min -> none" ($early.Action -eq "none")
$late = Invoke-SessionWatcher -StatePath $statePath -LimitMinutes 360 -DryRun -NowUtc ($started.AddMinutes(345))
Assert-True "watcher at +345min DryRun -> backup" ($late.Action -eq "backup")

Write-Host "== 4. Setup helpers =="
Assert-True "SESSION minutes default 360" ((Resolve-SessionMinutes -Value "") -eq 360)
Assert-True "SESSION minutes clamped to 360 max" ((Resolve-SessionMinutes -Value "9999") -eq 360)
Assert-True "SESSION minutes clamped to 60 min floor" ((Resolve-SessionMinutes -Value "30") -eq 60)
Assert-Throws "non-numeric SESSION minutes throws a clear error" { $null = Resolve-SessionMinutes -Value "abc" }
Assert-Throws "short password rejected" { Test-StrongPassword -Password "short" }
Assert-Throws "single-class password rejected" { Test-StrongPassword -Password "alllowercase12" }
# Runtime-generated fixture (no credential literal in the repo): satisfies
# every character class and the length rule by construction.
$strongPw = "Aa1!" + [guid]::NewGuid().ToString("N").Substring(0, 16)
$strongOk = $true
try { Test-StrongPassword -Password $strongPw } catch { $strongOk = $false }
Assert-True "strong password accepted" $strongOk

$env:RDP_PASSWORD = $strongPw
$protected = Protect-LogText -Text "the password is $strongPw ok" -SecretValues @($strongPw)
Assert-True "Protect-LogText redacts secrets" ($protected -notmatch "Aa1!")
[Environment]::SetEnvironmentVariable("RDP_PASSWORD", $null, "Process")

Write-Host "== 5. Backup / restore round-trip =="
$srcDir = Join-Path $testRoot "src\PennyData"
New-Item -ItemType Directory -Path (Join-Path $srcDir "docs") -Force | Out-Null
Set-Content -LiteralPath (Join-Path $srcDir "notes.txt") -Value "penny-data-v1" -Encoding UTF8
Set-Content -LiteralPath (Join-Path $srcDir "docs\plan.txt") -Value "backup-me" -Encoding UTF8
$remote = Join-Path $testRoot "remote"

$dry = Invoke-PennyBackup -SourcePaths @($srcDir) -RemotePath $remote -DryRun
Assert-True "backup -DryRun creates nothing" (-not (Test-Path -LiteralPath $remote))

$backup = Invoke-PennyBackup -SourcePaths @($srcDir) -RemotePath $remote `
    -StageRoot (Join-Path $testRoot "stage1") -Timestamp "20260101-120000"
Assert-True "backup archive stored at remote" (Test-Path -LiteralPath (Join-Path $remote "penny-backup-20260101-120000.zip"))
Assert-True "backup sidecar stored" (Test-Path -LiteralPath (Join-Path $remote "penny-backup-20260101-120000.zip.sha256"))
Assert-True "backup copied 2 files" ($backup.FileCount -eq 2)

# Mutate source, then restore into a fresh tree and compare contents.
Set-Content -LiteralPath (Join-Path $srcDir "notes.txt") -Value "changed-after-backup" -Encoding UTF8
$restoreRoot = Join-Path $testRoot "restored"
$restore = Invoke-PennyRestore -RemotePath $remote -DestinationRoot $restoreRoot
Assert-True "restore reports 2 files" ($restore.Restored -eq 2)
$restoredNotes = Get-Content -LiteralPath (Join-Path $restoreRoot "PennyData\notes.txt") -Raw
Assert-True "restored content matches backup (not mutated source)" ($restoredNotes.Trim() -eq "penny-data-v1")

# Corruption must be detected by the sidecar check before anything restores.
$remoteBad = Join-Path $testRoot "remote-bad"
New-Item -ItemType Directory -Path $remoteBad -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $remote "penny-backup-20260101-120000.zip") -Destination $remoteBad
Copy-Item -LiteralPath (Join-Path $remote "penny-backup-20260101-120000.zip.sha256") -Destination $remoteBad
[System.IO.File]::AppendAllText((Join-Path $remoteBad "penny-backup-20260101-120000.zip"), "x")
Assert-Throws "corrupted archive is rejected" {
    $null = Invoke-PennyRestore -RemotePath $remoteBad -DestinationRoot (Join-Path $testRoot "should-not-exist")
}

Assert-Throws "traversal entry rejected" { Assert-SafeArchiveEntry -EntryPath "PennyData/../../evil.txt" }
Assert-Throws "drive-letter entry rejected" { Assert-SafeArchiveEntry -EntryPath "C:\evil.txt" }
$safeOk = $true
try { Assert-SafeArchiveEntry -EntryPath "PennyData/docs/plan.txt" } catch { $safeOk = $false }
Assert-True "normal entry accepted" $safeOk

# Retention prune: add an older dummy archive, keep only the newest.
$dummy = Join-Path $remote "penny-backup-20250101-000000.zip"
New-Item -ItemType File -Path $dummy -Force | Out-Null
$null = Invoke-BackupPrune -Remote $remote -Keep 1
Assert-True "prune removes older archives beyond retention" (-not (Test-Path -LiteralPath $dummy))
Assert-True "prune keeps the newest archive" (Test-Path -LiteralPath (Join-Path $remote "penny-backup-20260101-120000.zip"))

Write-Host "== 6. Setup -DryRun smoke test (no system changes) =="
$env:RDP_USER = "pennytest"
$env:PENNY_STATE_DIR = Join-Path $testRoot "setup-state"
$setupInfo = Invoke-PennySetup -DryRun -StateDirPath (Join-Path $testRoot "setup-state")
Assert-True "setup DryRun returns port 3389" ($setupInfo.port -eq 3389)
Assert-True "setup DryRun returns the configured user" ($setupInfo.username -eq "pennytest")
Assert-True "setup DryRun writes no connection file" `
    (-not (Test-Path -LiteralPath (Join-Path $testRoot "setup-state\connection.local.json")))

Write-Host "== 7. Access policy (no public 3389, ever) =="
$modeTs = Resolve-RdpAccessMode -Toggle "" -HasAuthKey $true -AllowedCidr "203.0.113.4/32"
Assert-True "Tailscale on -> mode tailscale (public CIDR ignored)" ($modeTs.Mode -eq "tailscale")
Assert-True "Tailscale on -> firewall is the CGNAT range only" ($modeTs.FirewallCidr -eq "100.64.0.0/10")
Assert-Throws "Tailscale off + public CIDR is refused" {
    $null = Resolve-RdpAccessMode -Toggle "0" -HasAuthKey $true -AllowedCidr "203.0.113.4/32"
}
Assert-Throws "PENNY_TAILSCALE=1 without auth key throws" {
    $null = Resolve-RdpAccessMode -Toggle "1" -HasAuthKey $false -AllowedCidr ""
}
$modeLan = Resolve-RdpAccessMode -Toggle "0" -HasAuthKey $false -AllowedCidr "192.168.1.0/24"
Assert-True "Tailscale off + private CIDR -> private-cidr" ($modeLan.Mode -eq "private-cidr")
$modeNone = Resolve-RdpAccessMode -Toggle "" -HasAuthKey $false -AllowedCidr ""
Assert-True "nothing configured -> mode none, no firewall rule" `
    ($modeNone.Mode -eq "none" -and [string]::IsNullOrWhiteSpace($modeNone.FirewallCidr))
foreach ($case in @(
    @{ C = "10.0.0.5/32"; E = $true }, @{ C = "172.16.0.0/12"; E = $true },
    @{ C = "172.32.0.0/24"; E = $false }, @{ C = "192.168.0.0/15"; E = $false },
    @{ C = "100.101.0.0/16"; E = $true }, @{ C = "8.8.8.8/32"; E = $false },
    @{ C = "bukan-cidr"; E = $false }, @{ C = "192.168.1.1/33"; E = $false }
)) {
    Assert-True "private classifier $($case.C) = $($case.E)" ((Test-IsPrivateCidr -Cidr $case.C) -eq $case.E)
}

Write-Host "== 8. RDP service control (DryRun) =="
$svcStop = Set-RdpServiceState -State Stop -DryRun
Assert-True "stop DryRun reports plan without changes" ($svcStop.DryRun -and $svcStop.Action -eq "Stop")
$svcStart = Set-RdpServiceState -State Start -DryRun
Assert-True "start DryRun reports plan without changes" ($svcStart.DryRun -and $svcStart.Action -eq "Start")

Write-Host "== 9. Live machine status (injected measurements) =="
$statusStateDir = Join-Path $testRoot "status-state"
$statusBackupDir = Join-Path $testRoot "status-backups"
New-Item -ItemType Directory -Path $statusBackupDir -Force | Out-Null
Set-Content -LiteralPath (Join-Path $statusBackupDir "penny-backup-20260101-000000.zip") -Value "dummy" -Encoding ASCII
$null = New-SessionState -Path (Join-Path $statusStateDir "session-state.json")
$env:PENNY_TAILSCALE = "1"
$env:TS_AUTHKEY = $strongPw
$st = Get-MachineStatus -StateDirPath $statusStateDir -BackupDirPath $statusBackupDir `
    -HostNameOverride "test-host" -TotalRamMBOverride 8192 `
    -RdStatusOverride "Running" -RdStartupOverride "Automatic" `
    -PortListeningOverride $true -PortAddressesOverride @("100.101.1.2") `
    -TailscaleBackendOverride "Running" -TailscaleIpOverride "100.101.1.2" `
    -AccountExistsOverride "true"
[Environment]::SetEnvironmentVariable("PENNY_TAILSCALE", $null, "Process")
[Environment]::SetEnvironmentVariable("TS_AUTHKEY", $null, "Process")
Assert-True "status hostname is the measured one" ($st.hostname -eq "test-host")
Assert-True "status RAM within limit at 8192 MB" ($st.ram_within_limit -eq $true)
Assert-True "status reports listener + Tailscale IP" `
    ($st.port_3389_listening -eq $true -and $st.tailscale_ipv4 -eq "100.101.1.2")
Assert-True "status tailscale_enabled_configured from toggle" ($st.tailscale_enabled_configured -eq $true)
Assert-True "status finds the latest backup" ($st.latest_backup.Name -eq "penny-backup-20260101-000000.zip")
$propNames = (@($st.PSObject.Properties.Name) + @($st.latest_backup.PSObject.Properties.Name)) -join ","
Assert-True "status object carries no credential fields" ($propNames -notmatch "password|authkey|secret")
Publish-MachineStatus -Status $st -StateDirPath $statusStateDir | Out-Null
Assert-True "status file published" (Test-Path -LiteralPath (Join-Path $statusStateDir "status.local.json"))

Write-Host "== 10. Tailscale plan (join vs existing login vs off) =="
$pAuto = Get-TailscalePlan -Toggle "" -HasAuthKey $true -ExistingConnected $false
Assert-True "auto + key -> join needed" ($pAuto.Enabled -and $pAuto.JoinNeeded)
$pExisting = Get-TailscalePlan -Toggle "" -HasAuthKey $false -ExistingConnected $true
Assert-True "no key + existing login -> use existing, no join" `
    ($pExisting.Enabled -and $pExisting.UseExisting -and -not $pExisting.JoinNeeded)
$pRequired = Get-TailscalePlan -Toggle "1" -HasAuthKey $false -ExistingConnected $true
Assert-True "toggle=1 + existing login satisfies requirement" ($pRequired.Enabled -and $pRequired.UseExisting)
Assert-Throws "toggle=1 + no key + no existing login throws" {
    $null = Get-TailscalePlan -Toggle "1" -HasAuthKey $false -ExistingConnected $false
}
$pOff = Get-TailscalePlan -Toggle "0" -HasAuthKey $true -ExistingConnected $true
Assert-True "toggle=0 -> explicitly disabled even if connected" `
    (-not $pOff.Enabled -and $pOff.ExplicitlyDisabled)
$pNone = Get-TailscalePlan -Toggle "" -HasAuthKey $false -ExistingConnected $false
Assert-True "nothing configured -> disabled, no join" (-not $pNone.Enabled -and -not $pNone.JoinNeeded)

Write-Host ""
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:Passed, $script:Failed)
if ($script:Failed -gt 0) {
    Write-Host "Failed assertions:" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  - $_" }
    exit 1
}
exit 0
