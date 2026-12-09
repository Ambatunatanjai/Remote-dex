#Requires -Version 5.1
<#
.SYNOPSIS
  Shared helpers for the BWPennyDesk RDP scripts.
.DESCRIPTION
  Dot-source this file ($LibraryOnly is accepted for symmetry with the other
  scripts). It only defines functions; it has no side effects.
#>
param([switch]$LibraryOnly)

$ErrorActionPreference = "Stop"

function Write-Step {
    param([Parameter(Mandatory = $true)][string]$Message)
    Write-Host ""
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Note {
    param([Parameter(Mandatory = $true)][string]$Message)
    Write-Host "[PENNY] $Message"
}

function Get-EnvOrDefault {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$Default = ""
    )
    $value = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($value)) { return $Default }
    return $value
}

function Assert-RequiredEnv {
    param([Parameter(Mandatory = $true)][string[]]$Names)
    $missing = @($Names | Where-Object {
        [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($_))
    })
    if ($missing.Count -gt 0) {
        # Only names are reported, never values.
        throw "Missing required environment variable(s): $($missing -join ', ')"
    }
}

function ConvertTo-EnvBool {
    param([AllowNull()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    return $Value.Trim() -in @("1", "true", "True", "TRUE", "yes", "on")
}

function Protect-LogText {
    <# Replaces every known secret value in $Text with *** before logging. #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [string[]]$SecretValues = @()
    )
    $result = $Text
    $candidates = @($SecretValues)
    foreach ($name in @("RDP_PASSWORD", "TS_AUTHKEY", "PENNY_RDP_PASSWORD")) {
        $v = [Environment]::GetEnvironmentVariable($name)
        if (-not [string]::IsNullOrEmpty($v)) { $candidates += $v }
    }
    foreach ($secret in $candidates) {
        if (-not [string]::IsNullOrEmpty($secret) -and $result.Contains($secret)) {
            $result = $result.Replace($secret, "***")
        }
    }
    return $result
}

function Ensure-Directory {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Get-RelativePathCompat {
    <# Get ... -Relative is unavailable in some restricted hosts; do it manually. #>
    param(
        [Parameter(Mandatory = $true)][string]$BasePath,
        [Parameter(Mandatory = $true)][string]$FullPath
    )
    $base = [System.IO.Path]::GetFullPath($BasePath).TrimEnd('\')
    $full = [System.IO.Path]::GetFullPath($FullPath)
    if ($full.StartsWith($base, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $full.Substring($base.Length).TrimStart('\')
    }
    return $full
}

function New-ManifestEntry {
    param(
        [Parameter(Mandatory = $true)][string]$BasePath,
        [Parameter(Mandatory = $true)][string]$FullPath
    )
    $item = Get-Item -LiteralPath $FullPath
    $hash = (Get-FileHash -LiteralPath $FullPath -Algorithm SHA256).Hash.ToLowerInvariant()
    return [pscustomobject]@{
        path   = (Get-RelativePathCompat -BasePath $BasePath -FullPath $FullPath) -replace '\\', '/'
        size   = [long]$item.Length
        sha256 = $hash
    }
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
