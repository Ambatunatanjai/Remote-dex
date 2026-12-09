#Requires -Version 5.1
<#
.SYNOPSIS
  Creates a timestamped, integrity-checked backup archive and stores it in
  persistent external storage (S3, or a local directory in self-hosted mode).

.DESCRIPTION
  A backup contains:
    * every configured source folder (default: C:\PennyData),
    * manifest.json with per-file size + SHA256 and the original locations.

  The archive is named penny-backup-YYYYMMDD-HHmmss.zip (lexicographically
  sortable, so "latest" is simply the greatest name) and is accompanied by a
  .sha256 sidecar. Only the newest PENNY_BACKUP_RETENTION archives are kept
  (default 10).

  Transport is selected by -RemotePath / PENNY_BACKUP_REMOTE:
    s3://bucket/prefix   -> uploaded with the AWS CLI
    any other local path -> copied to that directory (self-hosted servers,
                            and the place where the round-trip test runs)

  Run with -DryRun to preview the plan without writing anything.
#>
param(
    [string[]]$SourcePaths = @(),
    [string]$RemotePath = "",
    [string]$StageRoot = "",
    [string]$Timestamp = "",
    [switch]$DryRun,
    [switch]$LibraryOnly
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "common.ps1") -LibraryOnly

function Resolve-BackupSources {
    param([string[]]$Requested)
    if ($Requested -and $Requested.Count -gt 0) { return @($Requested) }
    $configured = Get-EnvOrDefault -Name "PENNY_BACKUP_SOURCES" -Default ""
    if (-not [string]::IsNullOrWhiteSpace($configured)) {
        return @($configured -split ";" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    return @("C:\PennyData")
}

function Resolve-BackupRemote {
    param([AllowNull()][AllowEmptyString()][string]$Requested)
    if (-not [string]::IsNullOrWhiteSpace($Requested)) { return $Requested }
    $remote = Get-EnvOrDefault -Name "PENNY_BACKUP_REMOTE" -Default ""
    if (-not [string]::IsNullOrWhiteSpace($remote)) { return $remote }
    $bucket = Get-EnvOrDefault -Name "PENNY_BACKUP_BUCKET" -Default ""
    if (-not [string]::IsNullOrWhiteSpace($bucket)) { return "s3://$bucket/backups" }
    return "C:\PennyDesk\backups"
}

function Test-IsS3Remote {
    param([Parameter(Mandatory = $true)][string]$Remote)
    return $Remote.StartsWith("s3://", [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-BackupRetention {
    $raw = Get-EnvOrDefault -Name "PENNY_BACKUP_RETENTION" -Default "10"
    $n = 0
    if (-not [int]::TryParse($raw, [ref]$n) -or $n -lt 1) { $n = 10 }
    return $n
}

function Get-RemoteArchiveNames {
    <# Names of penny-backup-*.zip archives at the remote, newest first. #>
    param([Parameter(Mandatory = $true)][string]$Remote)
    if (Test-IsS3Remote $Remote) {
        $output = & aws s3 ls $Remote 2>&1
        if ($LASTEXITCODE -ne 0) { throw "aws s3 ls failed for backup prefix (exit $LASTEXITCODE)." }
        $names = @($output | ForEach-Object {
            if ($_ -match '(\S+\.zip)\s*$') { $Matches[1] }
        })
        return @($names | Sort-Object -Descending)
    }
    if (-not (Test-Path -LiteralPath $Remote)) { return @() }
    $files = Get-ChildItem -LiteralPath $Remote -Filter "penny-backup-*.zip" -File
    return @($files | Sort-Object -Property Name -Descending | ForEach-Object { $_.Name })
}

function Invoke-BackupPrune {
    <# Keeps only the newest $Keep archives at the remote. Local dirs only in tests; S3 via aws s3 rm. #>
    param(
        [Parameter(Mandatory = $true)][string]$Remote,
        [int]$Keep = 0
    )
    if ($Keep -lt 1) { $Keep = Get-BackupRetention }
    $names = @(Get-RemoteArchiveNames -Remote $Remote)
    if ($names.Count -le $Keep) { return @() }
    $removed = @()
    foreach ($stale in ($names | Select-Object -Skip $Keep)) {
        if (Test-IsS3Remote $Remote) {
            & aws s3 rm "$Remote/$stale" | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Failed to prune old backup $stale (exit $LASTEXITCODE)." }
            & aws s3 rm "$Remote/$stale.sha256" 2>$null | Out-Null
        } else {
            Remove-Item -LiteralPath (Join-Path $Remote $stale) -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath (Join-Path $Remote "$stale.sha256") -Force -ErrorAction SilentlyContinue
        }
        $removed += $stale
    }
    return $removed
}

function Copy-SourceTree {
    <# Copies one source folder; locked/denied files are skipped and reported, never fatal by themselves. #>
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$DestinationPath
    )
    $skipped = @()
    $copied = 0
    $files = Get-ChildItem -LiteralPath $SourcePath -Recurse -File -Force
    foreach ($file in $files) {
        $relative = Get-RelativePathCompat -BasePath $SourcePath -FullPath $file.FullName
        $target = Join-Path $DestinationPath $relative
        $targetDir = Split-Path -Parent $target
        if (-not (Test-Path -LiteralPath $targetDir)) {
            New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        }
        try {
            Copy-Item -LiteralPath $file.FullName -Destination $target -Force -ErrorAction Stop
            $copied++
        } catch {
            $skipped += $relative
            Write-Host "[PENNY] backup skipped locked/inaccessible file: $relative"
        }
    }
    return [pscustomobject]@{ Copied = $copied; Skipped = $skipped }
}

function Invoke-PennyBackup {
    param(
        [string[]]$SourcePaths = @(),
        [string]$RemotePath = "",
        [string]$StageRoot = "",
        [string]$Timestamp = "",
        [switch]$DryRun
    )
    $sources = @(Resolve-BackupSources -Requested $SourcePaths)
    $remote = Resolve-BackupRemote -Requested $RemotePath
    $existing = @($sources | Where-Object { Test-Path -LiteralPath $_ })
    $missing = @($sources | Where-Object { -not (Test-Path -LiteralPath $_) })
    foreach ($m in $missing) { Write-Host "[PENNY] backup source not present (skipped): $m" }
    if ($existing.Count -eq 0) { throw "No backup source folders exist: $($sources -join ', ')" }

    if ([string]::IsNullOrWhiteSpace($Timestamp)) {
        $Timestamp = (Get-Date).ToString("yyyyMMdd-HHmmss")
    }
    $archiveName = "penny-backup-$Timestamp.zip"

    if ($DryRun) {
        Write-Host "[DRYRUN] would archive $($existing -join ', ') into $archiveName"
        Write-Host "[DRYRUN] remote: $remote"
        return [pscustomobject]@{
            ArchiveName = $archiveName; Remote = $remote; DryRun = $true
            SourcePaths = $existing; FileCount = 0; SizeBytes = 0; Sha256 = ""
        }
    }

    if ([string]::IsNullOrWhiteSpace($StageRoot)) {
        $StageRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("penny-backup-" + [guid]::NewGuid().ToString("N"))
    }
    Ensure-Directory $StageRoot
    $staging = Join-Path $StageRoot "tree"
    Ensure-Directory $staging

    $usedLeaves = @{}
    $sourceRecords = @()
    $allSkipped = @()
    $totalCopied = 0
    try {
        foreach ($source in $existing) {
            $leaf = Split-Path -Leaf $source.TrimEnd('\')
            if ([string]::IsNullOrWhiteSpace($leaf)) { $leaf = "source" }
            $uniqueLeaf = $leaf
            $i = 2
            while ($usedLeaves.ContainsKey($uniqueLeaf.ToLowerInvariant())) {
                $uniqueLeaf = "{0}-{1}" -f $leaf, $i; $i++
            }
            $usedLeaves[$uniqueLeaf.ToLowerInvariant()] = $true

            $result = Copy-SourceTree -SourcePath $source -DestinationPath (Join-Path $staging $uniqueLeaf)
            $totalCopied += $result.Copied
            $allSkipped += @($result.Skipped)
            $sourceRecords += [pscustomobject]@{
                leaf          = $uniqueLeaf
                original_path = [System.IO.Path]::GetFullPath($source)
            }
        }
        if ($totalCopied -eq 0) { throw "Backup sources contained no readable files; refusing to store an empty backup." }

        $entries = @()
        foreach ($file in (Get-ChildItem -LiteralPath $staging -Recurse -File)) {
            $entries += New-ManifestEntry -BasePath $staging -FullPath $file.FullName
        }
        $manifest = [ordered]@{
            format       = "bwpennydesk-backup/1"
            created_at   = (Get-Date).ToUniversalTime().ToString("o")
            hostname     = $env:COMPUTERNAME
            sources      = $sourceRecords
            skipped      = $allSkipped
            files        = $entries
        }
        $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $staging "manifest.json") -Encoding UTF8

        $zipPath = Join-Path $StageRoot $archiveName
        Compress-Archive -Path (Join-Path $staging "*") -DestinationPath $zipPath -Force
        $hash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $sidecarPath = "$zipPath.sha256"
        Set-Content -LiteralPath $sidecarPath -Value ("{0}  {1}" -f $hash, $archiveName) -Encoding ASCII

        if (Test-IsS3Remote $remote) {
            Write-Host "Uploading $archiveName to $remote ..."
            & aws s3 cp $zipPath "$remote/$archiveName" | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Backup upload failed (aws exit $LASTEXITCODE). Archive kept locally at $zipPath" }
            & aws s3 cp $sidecarPath "$remote/$archiveName.sha256" | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Backup checksum upload failed (aws exit $LASTEXITCODE)." }
        } else {
            Ensure-Directory $remote
            Copy-Item -LiteralPath $zipPath -Destination (Join-Path $remote $archiveName) -Force
            Copy-Item -LiteralPath $sidecarPath -Destination (Join-Path $remote "$archiveName.sha256") -Force
        }

        $pruned = @(Invoke-BackupPrune -Remote $remote)
        foreach ($p in $pruned) { Write-Host "[PENNY] pruned old backup $p (retention: newest $(Get-BackupRetention))" }

        $zipItem = Get-Item -LiteralPath $zipPath
        Write-Host "Backup stored: $archiveName ($($zipItem.Length) bytes, sha256 $hash) at $remote"
        return [pscustomobject]@{
            ArchiveName = $archiveName; Remote = $remote; DryRun = $false
            SourcePaths = $existing; FileCount = $totalCopied
            SizeBytes = [long]$zipItem.Length; Sha256 = $hash
        }
    } finally {
        Remove-Item -LiteralPath $StageRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if (-not $LibraryOnly -and $MyInvocation.InvocationName -ne ".") {
    Write-Step "Creating Penny backup"
    $result = Invoke-PennyBackup -SourcePaths $SourcePaths -RemotePath $RemotePath `
        -StageRoot $StageRoot -Timestamp $Timestamp -DryRun:$DryRun
    if (-not $result.DryRun) {
        Write-Step "Backup complete: $($result.ArchiveName)"
    }
}
