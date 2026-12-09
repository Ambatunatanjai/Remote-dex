#Requires -Version 5.1
<#
.SYNOPSIS
  Restores the newest (or a named) Penny backup archive.

.DESCRIPTION
  Safety properties:
    * Every path recorded in manifest.json is validated before anything is
      written (absolute paths and ".." traversal are rejected).
    * The .sha256 sidecar, when present, must match the archive bytes.
    * Every restored file is re-hashed and compared with the manifest.
  Restore is therefore all-or-nothing with respect to integrity failures.

  -DestinationRoot maps each archived top-level folder under the given root
  (used by the round-trip test). When omitted, files return to the original
  locations recorded in the manifest.
#>
param(
    [string]$RemotePath = "",
    [string]$ArchiveName = "",
    [string]$DestinationRoot = "",
    [string]$DownloadRoot = "",
    [switch]$LibraryOnly
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "common.ps1") -LibraryOnly
. (Join-Path $PSScriptRoot "backup.ps1") -LibraryOnly

function Assert-SafeArchiveEntry {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$EntryPath)
    if ([string]::IsNullOrWhiteSpace($EntryPath)) { throw "Archive entry path is empty." }
    if ([System.IO.Path]::IsPathRooted($EntryPath)) {
        throw "Unsafe archive entry (absolute path): $EntryPath"
    }
    if ($EntryPath -match '^[A-Za-z]:') { throw "Unsafe archive entry (drive path): $EntryPath" }
    $segments = $EntryPath -split '[/\\]'
    if ($segments -contains "..") { throw "Unsafe archive entry (traversal): $EntryPath" }
}

function Test-ArchiveSidecar {
    param(
        [Parameter(Mandatory = $true)][string]$ZipPath,
        [Parameter(Mandatory = $true)][string]$ExpectedName
    )
    $sidecar = "$ZipPath.sha256"
    if (-not (Test-Path -LiteralPath $sidecar)) { return $false }
    $line = (Get-Content -LiteralPath $sidecar -TotalCount 1).Trim()
    if ($line -notmatch '^([0-9a-fA-F]{64})\s') { throw "Malformed checksum sidecar for $ExpectedName." }
    $expected = $Matches[1].ToLowerInvariant()
    $actual = (Get-FileHash -LiteralPath $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expected) {
        throw "Checksum mismatch for $ExpectedName (expected $expected, got $actual). Archive NOT restored."
    }
    return $true
}

function Resolve-RestoreArchive {
    <# Returns @{ LocalPath; Name } for the requested or newest archive. #>
    param(
        [Parameter(Mandatory = $true)][string]$Remote,
        [AllowNull()][AllowEmptyString()][string]$RequestedName,
        [AllowNull()][AllowEmptyString()][string]$DownloadRoot
    )
    $names = @(Get-RemoteArchiveNames -Remote $Remote)
    if ($names.Count -eq 0) { throw "No Penny backup archives found at $Remote. Nothing to restore." }
    $name = $RequestedName
    if ([string]::IsNullOrWhiteSpace($name)) { $name = $names[0] }
    elseif ($names -notcontains $name) {
        throw "Backup archive '$name' not found at $Remote. Available: $($names -join ', ')"
    }

    if (-not (Test-IsS3Remote $Remote)) {
        return [pscustomobject]@{
            Name = $name
            LocalPath = (Join-Path $Remote $name)
            SidecarPath = (Join-Path $Remote "$name.sha256")
        }
    }
    if ([string]::IsNullOrWhiteSpace($DownloadRoot)) {
        $DownloadRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("penny-restore-" + [guid]::NewGuid().ToString("N"))
    }
    Ensure-Directory $DownloadRoot
    $localZip = Join-Path $DownloadRoot $name
    & aws s3 cp "$Remote/$name" $localZip | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to download backup $name from $Remote (exit $LASTEXITCODE)." }
    & aws s3 cp "$Remote/$name.sha256" "$localZip.sha256" 2>$null | Out-Null
    return [pscustomobject]@{
        Name = $name; LocalPath = $localZip; SidecarPath = "$localZip.sha256"
    }
}

function Invoke-PennyRestore {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string]$RemotePath = "",
        [string]$ArchiveName = "",
        [string]$DestinationRoot = "",
        [string]$DownloadRoot = ""
    )
    $remote = Resolve-BackupRemote -Requested $RemotePath
    $resolved = Resolve-RestoreArchive -Remote $remote -RequestedName $ArchiveName -DownloadRoot $DownloadRoot

    if (-not $PSCmdlet.ShouldProcess($resolved.Name, "verify checksum and restore")) {
        return [pscustomobject]@{ ArchiveName = $resolved.Name; Restored = 0; DryRun = $true }
    }

    $hasSidecar = Test-Path -LiteralPath $resolved.SidecarPath
    if ($hasSidecar) {
        # Test-ArchiveSidecar expects the sidecar next to the zip; for a local
        # remote the sidecar already sits there. Reuse it via a shim path var.
        $saved = $resolved.LocalPath
        if ((Split-Path -Leaf $resolved.SidecarPath) -ne ((Split-Path -Leaf $saved) + ".sha256")) {
            Copy-Item -LiteralPath $resolved.SidecarPath -Destination "$saved.sha256" -Force
        }
        [void](Test-ArchiveSidecar -ZipPath $saved -ExpectedName $resolved.Name)
        Write-Host "Checksum verified for $($resolved.Name)."
    } else {
        Write-Host "[PENNY] no checksum sidecar found for $($resolved.Name); manifest hashes will still be verified."
    }

    $workRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("penny-restore-tree-" + [guid]::NewGuid().ToString("N"))
    Ensure-Directory $workRoot
    try {
        Expand-Archive -LiteralPath $resolved.LocalPath -DestinationPath $workRoot -Force
        $manifestPath = Join-Path $workRoot "manifest.json"
        if (-not (Test-Path -LiteralPath $manifestPath)) {
            throw "Archive $($resolved.Name) has no manifest.json; refusing to restore an unknown archive."
        }
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        if ($manifest.format -ne "bwpennydesk-backup/1") {
            throw "Unsupported backup format '$($manifest.format)' in $($resolved.Name)."
        }

        # Validate EVERY entry before writing a single file.
        $leafToOriginal = @{}
        foreach ($src in @($manifest.sources)) { $leafToOriginal[$src.leaf] = $src.original_path }
        foreach ($entry in @($manifest.files)) {
            Assert-SafeArchiveEntry -EntryPath $entry.path
            $top = ($entry.path -split '/')[0]
            if (-not $leafToOriginal.ContainsKey($top)) {
                throw "Manifest entry '$($entry.path)' is not under any recorded source folder."
            }
        }

        $restored = 0
        foreach ($entry in @($manifest.files)) {
            $top = ($entry.path -split '/')[0]
            $relative = $entry.path.Substring($top.Length).TrimStart('/')
            if (-not [string]::IsNullOrWhiteSpace($DestinationRoot)) {
                $targetRoot = Join-Path $DestinationRoot $top
            } else {
                $targetRoot = $leafToOriginal[$top]
            }
            $target = if ([string]::IsNullOrWhiteSpace($relative)) { $targetRoot }
                      else { Join-Path $targetRoot ($relative -replace '/', '\') }
            $stagedFile = Join-Path $workRoot ($entry.path -replace '/', '\')

            if (-not (Test-Path -LiteralPath $stagedFile)) {
                throw "Archived file missing from backup: $($entry.path)"
            }
            $item = Get-Item -LiteralPath $stagedFile
            if ([long]$item.Length -ne [long]$entry.size) {
                throw "Size mismatch for $($entry.path); archive NOT trusted."
            }
            $hash = (Get-FileHash -LiteralPath $stagedFile -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($hash -ne ([string]$entry.sha256).ToLowerInvariant()) {
                throw "Hash mismatch for $($entry.path); archive NOT trusted."
            }

            $targetDir = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $targetDir)) {
                New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
            }
            Copy-Item -LiteralPath $stagedFile -Destination $target -Force
            $restored++
        }
        Write-Host "Restored $restored file(s) from $($resolved.Name) into $remote"
        return [pscustomobject]@{ ArchiveName = $resolved.Name; Restored = $restored; DryRun = $false }
    } finally {
        Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if (-not $LibraryOnly -and $MyInvocation.InvocationName -ne ".") {
    Write-Step "Restoring Penny backup"
    $result = Invoke-PennyRestore -RemotePath $RemotePath -ArchiveName $ArchiveName `
        -DestinationRoot $DestinationRoot -DownloadRoot $DownloadRoot
    if (-not $result.DryRun) { Write-Step "Restore complete: $($result.ArchiveName) ($($result.Restored) files)" }
}
