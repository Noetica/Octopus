<#
.SYNOPSIS
    Byte-level tests for Scripts/Runbooks/SetDefaultCountryCode.ps1 (DEF-323).

.DESCRIPTION
    Setting [Predictive] DefaultCountryCode must leave every other byte of the INF as it was, under
    Windows PowerShell 5.1 and PowerShell 7. Run under both editions:

        powershell -NoProfile -File .\Tests\SetDefaultCountryCode.Tests.ps1
        pwsh       -NoProfile -File .\Tests\SetDefaultCountryCode.Tests.ps1

    Exits 0 when every case passes, 1 otherwise. Pure ASCII; fixtures are built from byte values.
#>

$ErrorActionPreference = 'Stop'

$runbook = Join-Path (Split-Path -Parent $PSScriptRoot) 'Scripts\Runbooks\SetDefaultCountryCode.ps1'
. (Join-Path $PSScriptRoot 'InfTestHelpers.ps1')

function Invoke-Runbook {
    # Writes $Bytes to a temp INF, runs the runbook, returns the resulting bytes and exit code.
    param(
        [byte[]]$Bytes,
        [string]$CountryCode,
        # Pass Noetica.Inf as a wildcard that matches only this file, such as def32?-<guid>.inf.
        [switch]$Wildcard
    )

    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("def323-" + [guid]::NewGuid().ToString('N') + '.inf')
    [System.IO.File]::WriteAllBytes($path, $Bytes)
    $infSetting = $path
    if ($Wildcard) { $infSetting = $path.Replace('def323-', 'def32?-') }
    $OctopusParameters = @{ 'Tenant.DefaultCountryCode' = $CountryCode; 'Noetica.Inf' = $infSetting }
    $err = $null
    $global:LASTEXITCODE = 0
    try {
        $ErrorActionPreference = 'Continue'
        & $runbook 6>$null 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { $err = "exit code $LASTEXITCODE" }
    }
    catch {
        $err = $_
    }
    $after = [System.IO.File]::ReadAllBytes($path)
    Remove-Item -LiteralPath $path -Force
    return [PSCustomObject]@{ Bytes = $after; Error = $err }
}

Write-Host "SetDefaultCountryCode.ps1 tests under PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

# 1. The DEF-323 report: an unrelated Windows-1252 line survives.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF, '[Predictive]', $CRLF, 'DefaultCountryCode=+1', $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF, '[Predictive]', $CRLF, 'DefaultCountryCode=+44', $CRLF)
Assert-Bytes 'Windows-1252 byte on an unrelated line is preserved' $expected (Invoke-Runbook $in '+44')

# 2. Every byte value except CR and LF survives on an unrelated line.
$all = [byte[]](0..255 | Where-Object { $_ -ne 10 -and $_ -ne 13 })
$in = ConvertTo-Bytes @('[Other]', $CRLF, 'Blob=', $all, $CRLF, '[Predictive]', $CRLF, 'DefaultCountryCode=+1', $CRLF)
$expected = ConvertTo-Bytes @('[Other]', $CRLF, 'Blob=', $all, $CRLF, '[Predictive]', $CRLF, 'DefaultCountryCode=+44', $CRLF)
Assert-Bytes 'All 254 non-newline byte values on an unrelated line are preserved' $expected (Invoke-Runbook $in '+44')

# 3. A missing key is inserted after the section header, using the file's LF endings.
$in = ConvertTo-Bytes @('[Predictive]', $LF, 'A=1', $LF)
$expected = ConvertTo-Bytes @('[Predictive]', $LF, 'DefaultCountryCode=+44', $LF, 'A=1', $LF)
Assert-Bytes 'Missing key is inserted after the header with LF endings' $expected (Invoke-Runbook $in '+44')

# 4. A file without a trailing newline keeps that shape.
$in = ConvertTo-Bytes @('[Predictive]', $CRLF, 'DefaultCountryCode=+1')
$expected = ConvertTo-Bytes @('[Predictive]', $CRLF, 'DefaultCountryCode=+44')
Assert-Bytes 'Missing trailing newline is not added' $expected (Invoke-Runbook $in '+44')

# 5. Mixed line endings keep each line's own terminator.
$in = ConvertTo-Bytes @('[Predictive]', $CRLF, 'A=1', $LF, 'DefaultCountryCode=+1', $CR, 'B=2', $CRLF)
$expected = ConvertTo-Bytes @('[Predictive]', $CRLF, 'A=1', $LF, 'DefaultCountryCode=+44', $CR, 'B=2', $CRLF)
Assert-Bytes 'Mixed line endings are preserved line by line' $expected (Invoke-Runbook $in '+44')

# 6. A header with no line ending at the end of the file gains one before the inserted key.
$in = ConvertTo-Bytes @('A=1', $CRLF, '[Predictive]')
$expected = ConvertTo-Bytes @('A=1', $CRLF, '[Predictive]', $CRLF, 'DefaultCountryCode=+44', $CRLF)
Assert-Bytes 'Key inserted after an unterminated last-line header' $expected (Invoke-Runbook $in '+44')

# 7. Existing behaviour: every DefaultCountryCode line in the section is replaced.
$in = ConvertTo-Bytes @('[Predictive]', $CRLF, 'DefaultCountryCode=+1', $CRLF, 'DefaultCountryCode=+2', $CRLF, '[Next]', $CRLF, 'DefaultCountryCode=+9', $CRLF)
$expected = ConvertTo-Bytes @('[Predictive]', $CRLF, 'DefaultCountryCode=+44', $CRLF, 'DefaultCountryCode=+44', $CRLF, '[Next]', $CRLF, 'DefaultCountryCode=+9', $CRLF)
Assert-Bytes 'Every DefaultCountryCode line in [Predictive] is replaced, others are not' $expected (Invoke-Runbook $in '+44')

# 8. Existing behaviour: a missing [Predictive] section fails and writes nothing.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'A=1', $CRLF)
Assert-Throws 'Missing [Predictive] section fails and the file is unchanged' $in (Invoke-Runbook $in '+44') '*exit code 1*'

# 9. Existing behaviour: a malformed code fails and writes nothing.
$in = ConvertTo-Bytes @('[Predictive]', $CRLF, 'DefaultCountryCode=+1', $CRLF)
Assert-Throws 'Malformed country code fails and the file is unchanged' $in (Invoke-Runbook $in '44') '*exit code 1*'

# 10. A Windows-1252 ellipsis (byte 85) before "[Predictive]" is text, not whitespace (PR #65 review, finding 2).
$in = ConvertTo-Bytes @('[Other]', $CRLF, 0x85, '[Predictive]', $CRLF, 'DefaultCountryCode=+7', $CRLF, '[Predictive]', $CRLF, 'DefaultCountryCode=+1', $CRLF)
$expected = ConvertTo-Bytes @('[Other]', $CRLF, 0x85, '[Predictive]', $CRLF, 'DefaultCountryCode=+7', $CRLF, '[Predictive]', $CRLF, 'DefaultCountryCode=+44', $CRLF)
Assert-Bytes 'Windows-1252 ellipsis before a header is not whitespace' $expected (Invoke-Runbook $in '+44')

# 11. A UTF-8 no-break space (C2 A0) before the header is whitespace in a BOM-less UTF-8 file (finding 2).
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcuteUtf8, $CRLF, [byte[]](0xC2, 0xA0), '[Predictive]', $CRLF, 'DefaultCountryCode=+1', $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcuteUtf8, $CRLF, [byte[]](0xC2, 0xA0), '[Predictive]', $CRLF, 'DefaultCountryCode=+44', $CRLF)
Assert-Bytes 'UTF-8 no-break space before the header is whitespace' $expected (Invoke-Runbook $in '+44')

# 12. Only ASCII digits are accepted: Arabic-Indic digits are refused and nothing is written (finding 3).
$in = ConvertTo-Bytes @('[Predictive]', $CRLF, 'DefaultCountryCode=+1', $CRLF)
Assert-Throws 'Non-ASCII digits are refused and the file is unchanged' $in (Invoke-Runbook $in ('+' + [char]0x0664 + [char]0x0664)) '*exit code 1*'

# 13. A header indented with a space ends [Predictive] (finding 5).
$in = ConvertTo-Bytes @('[Predictive]', $CRLF, 'DefaultCountryCode=+1', $CRLF, ' [Other]', $CRLF, 'DefaultCountryCode=+9', $CRLF)
$expected = ConvertTo-Bytes @('[Predictive]', $CRLF, 'DefaultCountryCode=+44', $CRLF, ' [Other]', $CRLF, 'DefaultCountryCode=+9', $CRLF)
Assert-Bytes 'Indented header ends the [Predictive] section' $expected (Invoke-Runbook $in '+44')

# 14. A Noetica.Inf wildcard that matches one file still works, as it did before the PR (second review, finding 2).
$in = ConvertTo-Bytes @('[Predictive]', $CRLF, 'DefaultCountryCode=+1', $CRLF)
$expected = ConvertTo-Bytes @('[Predictive]', $CRLF, 'DefaultCountryCode=+44', $CRLF)
Assert-Bytes 'Wildcard path that matches one file is updated' $expected (Invoke-Runbook $in '+44' -Wildcard)

# 15. A code with a trailing line feed is refused and nothing is written (second review, finding 3).
$in = ConvertTo-Bytes @('[Predictive]', $CRLF, 'DefaultCountryCode=+1', $CRLF)
Assert-Throws 'Code with a trailing line feed is refused and the file is unchanged' $in (Invoke-Runbook $in "+44`n") '*exit code 1*'

# 16. The runbook never writes the live INF in place (fourth review). See the writer's test 20:
#     the staging file cannot be created, the INF stays writable in place, and must stay unchanged.
$in = ConvertTo-Bytes @('[Predictive]', $CRLF, 'DefaultCountryCode=+1', $CRLF, 'FinalSetting=on', $CRLF)
$path = New-NoCreateDirectory $in
$OctopusParameters = @{ 'Tenant.DefaultCountryCode' = '+44'; 'Noetica.Inf' = $path }
$err = $null
$global:LASTEXITCODE = 0
try {
    $ErrorActionPreference = 'Continue'
    & $runbook 6>$null 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { $err = "exit code $LASTEXITCODE" }
}
catch { $err = $_ }
finally { $ErrorActionPreference = 'Stop' }
$after = [System.IO.File]::ReadAllBytes($path)
$leftovers = @(Get-ChildItem -LiteralPath (Split-Path -Parent $path) -Force | Where-Object { $_.Name -ne 'synthesys.inf' })
Remove-NoCreateDirectory $path
Assert-Throws 'INF is not written in place: a failed staging write leaves it unchanged' $in ([PSCustomObject]@{ Bytes = $after; Error = $err }) '*exit code 1*'
if ($leftovers.Count -ne 0) {
    $script:failures++
    Write-Host "FAIL  No staging file is left behind ($($leftovers.Name -join ', '))" -ForegroundColor Red
}

Write-Host ""
Write-Host "$script:passes passed, $script:failures failed"
if ($script:failures -gt 0) { exit 1 }
exit 0
