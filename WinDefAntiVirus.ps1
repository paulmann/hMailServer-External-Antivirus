<#
.SYNOPSIS
    hMailServer External Antivirus - Windows Defender Integration

.DESCRIPTION
    This script integrates Windows Defender (Microsoft Defender Antivirus) as an
    external antivirus scanner for hMailServer. It is designed to be called by
    hMailServer's external antivirus feature to scan incoming and outgoing email
    attachments and message bodies for malware threats.

    The script accepts a file path as an argument, invokes a Windows Defender scan
    on the specified file, parses the scan results, and returns the appropriate
    exit code to hMailServer indicating whether the file is clean or infected.

    MpCmdRun.exe is not a reliable single signal: it returns 0 for a clean file but
    can also return 0 on detection, and it returns 2 both for "threat found" and for
    an unrunnable scan (for example "Product/Feature disabled" with hr 0x80004005).
    The verdict therefore combines the exit code with the scanner output, and an
    ambiguous exit code 2 is retried before the file is treated as unscanned.

.PARAMETER FilePath
    The full path to the file or directory to be scanned. This parameter is
    automatically passed by hMailServer when invoking the external scanner.

.OUTPUTS
    Exit Code 0 - File is clean, no threats detected
    Exit Code 1 - Scan error, ambiguous result or engine failure (treated by
                  hMailServer as "not infected", because only exit code 2 matches
                  the configured return code for infected)
    Exit Code 2 - Threat detected, file should be quarantined/rejected

.NOTES
    Author:      Mikhail Deynekin
    Repository:  https://github.com/paulmann/hMailServer-External-Antivirus
    Version:     1.1.0
    Requires:    Windows Defender (Microsoft Defender Antivirus) must be active
    Requires:    PowerShell 5.1 or Core 7.x
    Requires:    hMailServer 5.x or higher with External Antivirus feature enabled

.EXAMPLE
    # Called automatically by hMailServer:
    pwsh.exe -NoProfile -NonInteractive -File "C:\hMailServer\Scripts\WinDefAntiVirus.ps1" "C:\temp\hms_scan_file.tmp"

.LINK
    https://github.com/paulmann/hMailServer-External-Antivirus
#>

param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$FilePath
)

# ============================================================
# Configuration
# ============================================================

# Path to the Windows Defender command-line scanner
$MpCmdRunPath = "$env:ProgramFiles\Windows Defender\MpCmdRun.exe"

# Log file path (set to $null to disable logging)
$LogFile = "C:\hMailServer\Logs\WinDefAntiVirus.log"

# Attempts for an exit code 2 that carries no detection evidence (locked file, disabled feature)
$ScanAttempts = 3

# Delay between those attempts, in seconds
$RetryDelaySec = 2

# Strings MpCmdRun.exe prints when it has actually detected something
$ThreatPatterns = @(
    'Threat detected'
    'Threat information'
    'found Threat'
    '\bDETECTION\b'
)

# ============================================================
# Functions
# ============================================================

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    if ($LogFile) {
        $Timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $LogEntry  = "[$Timestamp] [$Level] $Message"
        try {
            Add-Content -Path $LogFile -Value $LogEntry -Encoding UTF8 -ErrorAction SilentlyContinue
        } catch {
            # Silently ignore log write failures to avoid interfering with scan result
        }
    }
}

function Test-WindowsDefender {
    if (-not (Test-Path $MpCmdRunPath)) {
        Write-Log "Windows Defender MpCmdRun.exe not found at: $MpCmdRunPath" -Level "ERROR"
        return $false
    }
    return $true
}

function Test-ThreatReportedInOutput {
    <#
        True when the scanner output contains one of the detection strings.
        MpCmdRun.exe writes "found Threat information:" when it detects something,
        and may still exit with 0, so the output is a second, independent signal.
    #>
    param([string]$Output)
    if ([string]::IsNullOrWhiteSpace($Output)) {
        return $false
    }
    foreach ($pattern in $ThreatPatterns) {
        if ($Output -match $pattern) {
            return $true
        }
    }
    return $false
}

function Get-ScanVerdict {
    <#
        Maps one scan attempt to one of: Clean, Infected, Retry, Error.
        Retry means "exit code 2 without detection evidence": the file may have been
        locked or unreadable, so one more attempt can produce a real answer.
    #>
    param(
        [int]$ExitCode,
        [string]$Output
    )

    $threatReported = Test-ThreatReportedInOutput -Output $Output

    switch ($ExitCode) {
        0 {
            if ($threatReported) { return 'Infected' }
            return 'Clean'
        }
        2 {
            if ($threatReported) { return 'Infected' }
            return 'Retry'
        }
        default { return 'Error' }
    }
}

function Invoke-DefenderScan {
    param([string]$Path)

    $StdOutFile = Join-Path $env:TEMP 'WinDef_stdout.tmp'
    $StdErrFile = Join-Path $env:TEMP 'WinDef_stderr.tmp'

    Write-Log "Starting scan: $Path"

    try {
        $ProcessArgs = "-Scan -ScanType 3 -File `"$Path`" -DisableRemediation"
        $Process = Start-Process -FilePath $MpCmdRunPath `
                                 -ArgumentList $ProcessArgs `
                                 -Wait `
                                 -PassThru `
                                 -NoNewWindow `
                                 -RedirectStandardOutput $StdOutFile `
                                 -RedirectStandardError  $StdErrFile

        $Output = ''
        foreach ($File in @($StdOutFile, $StdErrFile)) {
            if (Test-Path -LiteralPath $File) {
                $Text = Get-Content -LiteralPath $File -Raw -ErrorAction SilentlyContinue
                if ($Text) { $Output += $Text }
            }
        }

        Write-Log "MpCmdRun.exe exited with code: $($Process.ExitCode)"
        if (-not [string]::IsNullOrWhiteSpace($Output)) {
            Write-Log ("MpCmdRun.exe output: " + ($Output -replace '\s+', ' ').Trim()) -Level "DEBUG"
        }

        return [PSCustomObject]@{
            ExitCode = $Process.ExitCode
            Output   = $Output
        }
    } catch {
        Write-Log "Failed to execute MpCmdRun.exe: $_" -Level "ERROR"
        return [PSCustomObject]@{
            ExitCode = -1
            Output   = "$_"
        }
    } finally {
        Remove-Item -LiteralPath $StdOutFile, $StdErrFile -Force -ErrorAction SilentlyContinue
    }
}

# ============================================================
# Main Execution
# ============================================================

Write-Log "=== hMailServer Windows Defender Scanner invoked ==="
Write-Log "Target file: $FilePath"

if ([string]::IsNullOrWhiteSpace($FilePath) -or -not (Test-Path -LiteralPath $FilePath)) {
    Write-Log "Invalid file path: $FilePath" -Level "ERROR"
    exit 1
}

if (-not (Test-WindowsDefender)) {
    Write-Log "Windows Defender is unavailable." -Level "ERROR"
    exit 1
}

# MpCmdRun.exe exit codes:
#   0 = no threat found, but a detection is also reported as 0 - the output decides
#   2 = threat found, or a scan that could not run - the output decides
$Attempt = 0
$Verdict = 'Error'
$LastExitCode = 1

while ($Attempt -lt $ScanAttempts) {
    $Attempt++
    $ScanResult = Invoke-DefenderScan -Path $FilePath
    $LastExitCode = $ScanResult.ExitCode
    $Verdict = Get-ScanVerdict -ExitCode $ScanResult.ExitCode -Output $ScanResult.Output

    if ($Verdict -ne 'Retry') { break }

    Write-Log ("MpCmdRun.exe returned 2 without a detection marker (attempt {0} of {1}): the file may be locked or unreadable, or the Defender feature may be disabled. Retrying in {2}s." -f $Attempt, $ScanAttempts, $RetryDelaySec) -Level "WARN"
    if ($Attempt -lt $ScanAttempts) {
        Start-Sleep -Seconds $RetryDelaySec
    }
}

switch ($Verdict) {
    'Clean' {
        Write-Log "Scan CLEAN: No threats detected."
        exit 0
    }
    'Infected' {
        Write-Log "Scan INFECTED: Threat detected." -Level "WARN"
        exit 2
    }
    'Retry' {
        Write-Log ("Scan ERROR: MpCmdRun.exe reported exit code 2 {0} time(s) without a detection marker; the file was not successfully scanned (fail-open)." -f $ScanAttempts) -Level "ERROR"
        exit 1
    }
    default {
        Write-Log "Scan ERROR: Unexpected exit code $LastExitCode" -Level "ERROR"
        exit 1
    }
}
