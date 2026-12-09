#Requires -Version 5.1
<#
  EC2 user_data bootstrap (wrapped in <powershell>...</powershell> by Terraform).
  Runs as SYSTEM at first boot. It:
    1. installs the AWS CLI (the Windows AMI does not ship it),
    2. reads all configuration + secrets from SSM Parameter Store
       (nothing secret is embedded in user_data, which is visible via API),
    3. downloads the scripts bundle from the backup bucket,
    4. runs setup.ps1, then restores the newest backup if one exists,
    5. starts the 6-hour rotation clock for the session watcher.

  Transcript: C:\PennyDesk\bootstrap.log (retrieve later via SSM if needed).
#>
$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

$baseDir = "C:\PennyDesk"
$stateDir = Join-Path $baseDir "state"
New-Item -ItemType Directory -Path $baseDir -Force | Out-Null
New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
$logFile = Join-Path $baseDir "bootstrap.log"
Start-Transcript -Path $logFile -Force | Out-Null

function Get-ImdsRegion {
    try {
        $token = (Invoke-WebRequest -Uri "http://169.254.169.254/latest/api/token" -Method Put `
            -Headers @{ "X-aws-ec2-metadata-token-ttl-seconds" = "120" } -UseBasicParsing -TimeoutSec 5).Content
        $zone = (Invoke-WebRequest -Uri "http://169.254.169.254/latest/meta-data/placement/availability-zone" `
            -Headers @{ "X-aws-ec2-metadata-token" = $token } -UseBasicParsing -TimeoutSec 5).Content
        return ([string]$zone).Substring(0, ([string]$zone).Length - 1)
    } catch {
        return "us-east-1"
    }
}

function Get-SsmValue {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$Region,
        [bool]$Required = $true
    )
    $callArgs = @("ssm", "get-parameter", "--name", $Name, "--with-decryption",
                  "--query", "Parameter.Value", "--output", "text")
    if ($Region) { $callArgs += @("--region", $Region) }
    $value = & aws @callArgs 2>$null
    if ($LASTEXITCODE -ne 0) {
        if ($Required) { throw "SSM parameter $Name could not be read." }
        return ""
    }
    if ($null -eq $value) { return "" }
    return ([string]($value | Select-Object -First 1)).Trim()
}

try {
    Write-Host "Penny bootstrap starting..."
    $region = Get-ImdsRegion
    Write-Host "AWS region: $region"

    $awsExe = "C:\Program Files\Amazon\AWSCLIV2\aws.exe"
    if (-not (Test-Path -LiteralPath $awsExe)) {
        Write-Host "Installing AWS CLI..."
        $msi = Join-Path $env:TEMP "AWSCLIV2.msi"
        Invoke-WebRequest -Uri "https://awscli.amazonaws.com/AWSCLIV2.msi" -OutFile $msi -UseBasicParsing
        Start-Process -FilePath "msiexec.exe" -ArgumentList @("/i", $msi, "/qn", "/norestart") -Wait
        if (-not (Test-Path -LiteralPath $awsExe)) { throw "AWS CLI installation failed." }
    }
    $env:Path = (Split-Path -Parent $awsExe) + ";" + $env:Path
    & aws configure set region $region | Out-Null

    Write-Host "Reading configuration from SSM Parameter Store..."
    $bucket = Get-SsmValue -Name "/penny-rdp/bucket" -Region $region
    $env:RDP_USER = Get-SsmValue -Name "/penny-rdp/username" -Region $region
    Set-Item -Path Env:RDP_PASSWORD -Value (Get-SsmValue -Name "/penny-rdp/rdp-password" -Region $region)
    # No public CIDR exists anymore (Tailscale-only design); the variable
    # stays empty and setup applies the Tailscale firewall policy.
    $env:RDP_ALLOWED_CIDR = ""
    $env:PENNY_BACKUP_BUCKET = $bucket
    $env:PENNY_SESSION_MINUTES = Get-SsmValue -Name "/penny-rdp/session-minutes" -Region $region
    $env:PENNY_RAM_LIMIT_GB = Get-SsmValue -Name "/penny-rdp/ram-limit-gb" -Region $region
    $env:PENNY_AUTO_ROTATE = Get-SsmValue -Name "/penny-rdp/auto-rotate" -Region $region
    $env:PENNY_TAILSCALE = Get-SsmValue -Name "/penny-rdp/tailscale-enabled" -Region $region -Required $false
    $env:PENNY_STATE_DIR = $stateDir

    $tsKey = Get-SsmValue -Name "/penny-rdp/tailscale-authkey" -Region $region -Required $false
    if (-not [string]::IsNullOrWhiteSpace($tsKey)) { $env:TS_AUTHKEY = $tsKey }
    $wallpaper = Get-SsmValue -Name "/penny-rdp/wallpaper-url" -Region $region -Required $false
    if (-not [string]::IsNullOrWhiteSpace($wallpaper)) { $env:PENNY_WALLPAPER_URL = $wallpaper }

    Write-Host "Downloading scripts bundle from s3://$bucket/scripts/scripts.zip ..."
    $scriptsDir = Join-Path $baseDir "scripts"
    $zipPath = Join-Path $baseDir "scripts.zip"
    & aws s3 cp "s3://$bucket/scripts/scripts.zip" $zipPath --region $region | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to download scripts bundle from backup bucket." }
    if (Test-Path -LiteralPath $scriptsDir) { Remove-Item -LiteralPath $scriptsDir -Recurse -Force }
    Expand-Archive -LiteralPath $zipPath -DestinationPath $scriptsDir -Force

    Write-Host "Running setup.ps1..."
    & (Join-Path $scriptsDir "setup.ps1")

    Write-Host "Checking for a previous backup to restore..."
    try {
        & (Join-Path $scriptsDir "restore.ps1")
    } catch {
        Write-Host "[PENNY] restore skipped or found nothing to restore: $($_.Exception.Message)"
    }

    . (Join-Path $scriptsDir "session-watcher.ps1") -LibraryOnly
    $null = New-SessionState -Path (Join-Path $stateDir "session-state.json")
    Write-Host "Penny bootstrap complete. Session rotation clock started."
} catch {
    Write-Host "BOOTSTRAP FAILED: $($_.Exception.Message)"
    Set-Content -LiteralPath (Join-Path $stateDir "bootstrap-failed.txt") `
        -Value ("{0:o} {1}" -f (Get-Date).ToUniversalTime(), $_.Exception.Message) -Encoding UTF8
    throw
} finally {
    Stop-Transcript | Out-Null
}
