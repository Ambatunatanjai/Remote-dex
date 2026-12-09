#Requires -Version 5.1
<#
.SYNOPSIS
  Enforces the 8 GB RAM ceiling for a Penny RDP instance.

.DESCRIPTION
  The ceiling is enforced in three independent layers, so it is not merely
  printed information:

  1. Provisioning layer (infrastructure as code): the cloud instance type is
     validated to expose at most 8 GiB (see infra/terraform/variables.tf) or
     the self-hosted host runs the desktop inside a VM capped at 8 GB.
  2. Guest layer (this file): the running guest asserts that its total
     physical RAM does not exceed the cap and refuses to continue otherwise.
  3. Workload layer: WSL2 is pinned with .wslconfig (memory=8GB) and child
     processes can be confined with a Windows Job Object memory limit via
     Start-LimitedProcess.

  Dot-sourcing this file (optionally with -LibraryOnly) only defines
  functions. Running it directly performs the check and prints a report.
#>
param(
    [switch]$LibraryOnly,
    [string]$LimitValue = "",
    [double]$PhysicalRamMB = 0
)

$ErrorActionPreference = "Stop"

if (-not $LibraryOnly -and $MyInvocation.InvocationName -eq ".") {
    # Dot-sourced without -LibraryOnly: stay a library, do nothing.
    $LibraryOnly = $true
}

function Get-RamLimitGB {
    <#
      Returns the effective RAM cap in GB.
      Hard rule: any requested value above 8 GB is rejected, never clamped
      silently, so a misconfiguration cannot widen the ceiling.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Value)
    $raw = $Value
    if ([string]::IsNullOrWhiteSpace($raw)) {
        $raw = [Environment]::GetEnvironmentVariable("PENNY_RAM_LIMIT_GB")
    }
    if ([string]::IsNullOrWhiteSpace($raw)) { $raw = "8" }
    $parsed = 0.0
    $ok = [double]::TryParse($raw.Trim(), [System.Globalization.NumberStyles]::Float,
        [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)
    if (-not $ok) { throw "RAM limit '$raw' is not a valid number of GB." }
    if ($parsed -le 0) { throw "RAM limit must be greater than 0 GB (got $parsed)." }
    if ($parsed -gt 8) {
        throw "RAM limit $parsed GB exceeds the hard ceiling of 8 GB for Penny RDP instances."
    }
    return $parsed
}

function Get-TotalPhysicalRamMB {
    try {
        $modules = Get-CimInstance -ClassName Win32_PhysicalMemory -ErrorAction Stop
        $bytes = ($modules | Measure-Object -Property Capacity -Sum).Sum
        if ($bytes -gt 0) { return [double]$bytes / 1MB }
    } catch { }
    $fallback = (Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory
    return [double]$fallback / 1MB
}

function Test-WithinRamLimit {
    <# 2 % tolerance absorbs firmware-reported page rounding on cloud VMs. #>
    param(
        [Parameter(Mandatory = $true)][double]$TotalMB,
        [AllowNull()][AllowEmptyString()][string]$LimitValue = ""
    )
    $limitMB = (Get-RamLimitGB -Value $LimitValue) * 1024
    return $TotalMB -le ($limitMB * 1.02)
}

function Assert-RamLimit {
    param(
        [double]$TotalMB = 0,
        [AllowNull()][AllowEmptyString()][string]$LimitValue = ""
    )
    $limitGB = Get-RamLimitGB -Value $LimitValue
    if ($TotalMB -le 0) { $TotalMB = Get-TotalPhysicalRamMB }
    if (-not (Test-WithinRamLimit -TotalMB $TotalMB -LimitValue $limitGB)) {
        throw ("Physical RAM {0:N0} MB exceeds the {1} GB cap. Provision this desktop " +
               "on an instance/VM with at most 8 GB RAM, then run setup again.") -f $TotalMB, $limitGB
    }
    return [pscustomobject]@{ LimitGB = $limitGB; PhysicalMB = [double]$TotalMB; WithinLimit = $true }
}

function Format-GBForWslConfig {
    param([Parameter(Mandatory = $true)][double]$LimitGB)
    if ([math]::Abs($LimitGB - [math]::Round($LimitGB)) -lt 0.0001) {
        return "{0}GB" -f [int][math]::Round($LimitGB)
    }
    return "{0}GB" -f $LimitGB.ToString("0.##", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Set-WslMemoryConfig {
    <# Writes a .wslconfig pinning the WSL2 VM to the cap. Returns the path. #>
    param(
        [AllowNull()][AllowEmptyString()][string]$Path = "",
        [AllowNull()][AllowEmptyString()][string]$LimitValue = ""
    )
    $limitGB = Get-RamLimitGB -Value $LimitValue
    if ([string]::IsNullOrWhiteSpace($Path)) { $Path = Join-Path $HOME ".wslconfig" }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $content = "[wsl2]`r`nmemory=$((Format-GBForWslConfig -LimitGB $limitGB))`r`nswap=2GB`r`n"
    Set-Content -LiteralPath $Path -Value $content -Encoding ASCII
    return $Path
}

function Initialize-MemoryJobType {
    if (-not ([System.Management.Automation.PSTypeName]'PennyDesk.MemoryJob').Type) {
        $code = @"
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;

namespace PennyDesk
{
    public static class MemoryJob
    {
        [StructLayout(LayoutKind.Sequential)]
        struct IO_COUNTERS
        {
            public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
            public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct JOBOBJECT_BASIC_LIMIT_INFORMATION
        {
            public long PerProcessUserTimeLimit;
            public long PerJobUserTimeLimit;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize;
            public UIntPtr MaximumWorkingSetSize;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass;
            public uint SchedulingClass;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
        {
            public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
            public IO_COUNTERS IoInfo;
            public UIntPtr ProcessMemoryLimit;
            public UIntPtr JobMemoryLimit;
            public UIntPtr PeakProcessMemoryUsed;
            public UIntPtr PeakJobMemoryUsed;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern IntPtr CreateJobObject(IntPtr lpAttributes, string lpName);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetInformationJobObject(
            IntPtr hJob, int infoClass, ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION info, uint cbLength);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool CloseHandle(IntPtr hObject);

        const int JobObjectExtendedLimitInformation = 9;
        const uint LimitProcessMemory = 0x00000100;
        const uint LimitJobMemory     = 0x00000200;

        public static int RunWithMemoryLimit(string fileName, string arguments, ulong limitBytes)
        {
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = fileName;
            psi.Arguments = arguments;
            psi.UseShellExecute = false;
            Process process = Process.Start(psi);
            IntPtr job = CreateJobObject(IntPtr.Zero, null);
            if (job == IntPtr.Zero) { throw new InvalidOperationException("CreateJobObject failed"); }
            try
            {
                JOBOBJECT_EXTENDED_LIMIT_INFORMATION info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
                info.BasicLimitInformation.LimitFlags = LimitProcessMemory | LimitJobMemory;
                info.ProcessMemoryLimit = (UIntPtr)limitBytes;
                info.JobMemoryLimit = (UIntPtr)limitBytes;
                int size = Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
                if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, ref info, (uint)size))
                    throw new InvalidOperationException("SetInformationJobObject failed");
                if (!AssignProcessToJobObject(job, process.Handle))
                    throw new InvalidOperationException("AssignProcessToJobObject failed");
                process.WaitForExit();
                return process.ExitCode;
            }
            finally
            {
                CloseHandle(job);
                process.Dispose();
            }
        }
    }
}
"@
        Add-Type -TypeDefinition $code -ErrorAction Stop
    }
}

function Start-LimitedProcess {
    <# Runs a child process inside a Job Object capped at the RAM limit. #>
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$ArgumentList = "",
        [AllowNull()][AllowEmptyString()][string]$LimitValue = ""
    )
    $limitGB = Get-RamLimitGB -Value $LimitValue
    Initialize-MemoryJobType
    $bytes = [uint64]($limitGB * 1024 * 1024 * 1024)
    return [PennyDesk.MemoryJob]::RunWithMemoryLimit($FilePath, $ArgumentList, $bytes)
}

function Apply-RamLimit {
    param(
        [double]$PhysicalRamMB = 0,
        [AllowNull()][AllowEmptyString()][string]$LimitValue = "",
        [string]$WslConfigPath = ""
    )
    $check = Assert-RamLimit -TotalMB $PhysicalRamMB -LimitValue $LimitValue
    $wslPath = $null
    $wslExe = Get-Command "wsl.exe" -ErrorAction SilentlyContinue
    if ($wslExe -or -not [string]::IsNullOrWhiteSpace($WslConfigPath)) {
        $wslPath = Set-WslMemoryConfig -Path $WslConfigPath -LimitValue $check.LimitGB
    }
    [pscustomobject]@{
        LimitGB     = $check.LimitGB
        PhysicalMB  = $check.PhysicalMB
        WithinLimit = $true
        WslConfig   = $wslPath
    }
}

if (-not $LibraryOnly) {
    $result = Apply-RamLimit -PhysicalRamMB $PhysicalRamMB -LimitValue $LimitValue
    Write-Host ("Penny RAM cap: {0} GB | Physical RAM: {1:N0} MB | Within limit: {2}" -f `
        $result.LimitGB, $result.PhysicalMB, $result.WithinLimit)
    if ($result.WslConfig) { Write-Host "WSL memory cap written to $($result.WslConfig)" }
}
