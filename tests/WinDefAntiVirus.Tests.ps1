<#
.SYNOPSIS
    Unit tests for the WinDefAntiVirus.ps1 scan verdict.
.DESCRIPTION
    The script is executed by hMailServer and exits the host process, so it is never run here.
    The suite extracts the configurable threat patterns and the verdict functions with the
    PowerShell parser and feeds them the strings MpCmdRun.exe really produces, including the
    "exit code 2 without a detection marker" case measured on Windows 11 (hr 0x80004005,
    "Product/Feature disabled"), which used to be reported to hMailServer as infected.
.NOTES
    Run with: Invoke-Pester -Path .\tests -Output Detailed
    Requires Pester 5.1+.
#>

BeforeAll {
    $script:ScriptPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'WinDefAntiVirus.ps1'
    if (-not (Test-Path -LiteralPath $script:ScriptPath)) {
        throw "Script not found: $script:ScriptPath"
    }

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        $script:ScriptPath,
        [ref]$tokens,
        [ref]$parseErrors
    )

    # The script runs hMailServer's main block at the end; load only the pieces under test.
    $threatPatternsAst = $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
            $node.Left.Extent.Text -eq '$ThreatPatterns'
        }, $true) | Select-Object -First 1
    if (-not $threatPatternsAst) {
        throw '$ThreatPatterns is not defined in WinDefAntiVirus.ps1'
    }
    . ([scriptblock]::Create($threatPatternsAst.Extent.Text))

    foreach ($name in @('Test-ThreatReportedInOutput', 'Get-ScanVerdict')) {
        $functionAst = $ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq $name
            }, $true) | Select-Object -First 1
        if (-not $functionAst) {
            throw "$name is not defined in WinDefAntiVirus.ps1"
        }
        . ([scriptblock]::Create($functionAst.Extent.Text))
    }
}

Describe 'WinDefAntiVirus.ps1 scan verdict' {
    It 'parses without syntax errors' {
        $parseErrors = $null
        [System.Management.Automation.Language.Parser]::ParseFile(
            $script:ScriptPath,
            [ref]$null,
            [ref]$parseErrors
        ) | Out-Null
        $parseErrors.Count | Should -Be 0
    }

    Context 'clean scan' {
        It 'returns Clean for exit code 0 with no detection text' {
            Get-ScanVerdict -ExitCode 0 -Output "Scan starting...`r`nScan finished.`r`n" | Should -Be 'Clean'
        }

        It 'returns Clean for exit code 0 with empty output' {
            Get-ScanVerdict -ExitCode 0 -Output '' | Should -Be 'Clean'
        }
    }

    Context 'detection reported by the scanner' {
        It 'returns Infected for exit code 2 with "found Threat information"' {
            $output = "Scanning C:\hMailServer\Temp\hms_scan_file.tmp found Threat information:`r`n`tName: EICAR_Test_File"
            Get-ScanVerdict -ExitCode 2 -Output $output | Should -Be 'Infected'
        }

        It 'returns Infected for exit code 2 with "Threat detected"' {
            Get-ScanVerdict -ExitCode 2 -Output 'Threat detected: Trojan:Win32/Example' | Should -Be 'Infected'
        }

        It 'returns Infected when Defender detects but exits 0' {
            # MpCmdRun.exe is documented to return 0 on detection, which is why the output is parsed.
            Get-ScanVerdict -ExitCode 0 -Output 'Threat detected: EICAR_Test_File' | Should -Be 'Infected'
        }
    }

    Context 'exit code 2 without detection evidence' {
        It 'returns Retry for the measured "Product/Feature disabled" failure' {
            # Measured on Windows 11: a clean file, Defender feature disabled.
            $output = 'CmdTool: Failed with hr = 0x80004005. Check C:\Users\user\AppData\Local\Temp\MpCmdRun.log for more information'
            Get-ScanVerdict -ExitCode 2 -Output $output | Should -Be 'Retry'
        }

        It 'returns Retry for exit code 2 with empty output' {
            Get-ScanVerdict -ExitCode 2 -Output '' | Should -Be 'Retry'
        }
    }

    Context 'other failures' {
        It 'returns Error for exit code 1' {
            Get-ScanVerdict -ExitCode 1 -Output 'something went wrong' | Should -Be 'Error'
        }

        It 'returns Error for an unexpected exit code' {
            # Process.ExitCode is Int32, so HRESULT 0x80070005 arrives as -2147024891.
            Get-ScanVerdict -ExitCode -2147024891 -Output '' | Should -Be 'Error'
        }
    }
}
