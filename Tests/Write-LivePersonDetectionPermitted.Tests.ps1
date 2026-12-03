<#
.SYNOPSIS
    Tests for Scripts/Runbooks/Write-LivePersonDetectionPermitted.ps1 (DEF-323).

.DESCRIPTION
    The runbook writes through the shared INF writer, then reads the value back to verify it.
    The read-back must use the writer's encoding rules, so a correct write is never reported as a
    failure, under Windows PowerShell 5.1 and PowerShell 7. Run under both editions:

        powershell -NoProfile -File .\Tests\Write-LivePersonDetectionPermitted.Tests.ps1
        pwsh       -NoProfile -File .\Tests\Write-LivePersonDetectionPermitted.Tests.ps1

    Exits 0 when every case passes, 1 otherwise. Pure ASCII; fixtures are built from byte values.
#>

$ErrorActionPreference = 'Stop'

$runbook = Join-Path (Split-Path -Parent $PSScriptRoot) 'Scripts\Runbooks\Write-LivePersonDetectionPermitted.ps1'
. (Join-Path $PSScriptRoot 'InfTestHelpers.ps1')

function Invoke-Runbook {
    # Writes $Bytes to a temp INF, runs the runbook, returns the resulting bytes (or the error).
    param(
        [byte[]]$Bytes,
        [string]$Permitted
    )

    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("def323-" + [guid]::NewGuid().ToString('N') + '.inf')
    [System.IO.File]::WriteAllBytes($path, $Bytes)
    $err = $null
    try {
        & $runbook -Permitted $Permitted -InfPath $path -Confirm:$false 6>$null | Out-Null
    }
    catch {
        $err = $_
    }
    $after = [System.IO.File]::ReadAllBytes($path)
    Remove-Item -LiteralPath $path -Force
    return [PSCustomObject]@{ Bytes = $after; Error = $err }
}

$desactive = 'd' + [char]0xE9 + 'sactiv' + [char]0xE9

Write-Host "Write-LivePersonDetectionPermitted.ps1 tests under PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

# 1. A non-ASCII value in a Windows-1252 file is written and verified (PR #65 review, finding 4).
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF, '[Campaign Manager]', $CRLF, 'LivePersonDetectionPermitted=no', $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF, '[Campaign Manager]', $CRLF, 'LivePersonDetectionPermitted=d', $eAcute, 'sactiv', $eAcute, $CRLF)
Assert-Bytes 'Windows-1252 value is written and verified' $expected (Invoke-Runbook $in $desactive)

# 2. A Windows-1252 no-break space (A0) before the header does not break verification of "yes" (finding 4).
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF, 0xA0, '[Campaign Manager]', $CRLF, 'LivePersonDetectionPermitted=no', $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF, 0xA0, '[Campaign Manager]', $CRLF, 'LivePersonDetectionPermitted=yes', $CRLF)
Assert-Bytes 'Windows-1252 no-break space before the header verifies' $expected (Invoke-Runbook $in 'yes')

# 3. A non-ASCII value in a BOM-less UTF-8 file is written as UTF-8 and verified.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcuteUtf8, $CRLF, '[Campaign Manager]', $CRLF, 'LivePersonDetectionPermitted=no', $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcuteUtf8, $CRLF, '[Campaign Manager]', $CRLF, 'LivePersonDetectionPermitted=d', $eAcuteUtf8, 'sactiv', $eAcuteUtf8, $CRLF)
Assert-Bytes 'BOM-less UTF-8 value is written and verified' $expected (Invoke-Runbook $in $desactive)

# 4. A UTF-8 file with a BOM is written and verified.
$bom = [byte[]](0xEF, 0xBB, 0xBF)
$in = ConvertTo-Bytes @($bom, '[Campaign Manager]', $CRLF, 'LivePersonDetectionPermitted=no', $CRLF)
$expected = ConvertTo-Bytes @($bom, '[Campaign Manager]', $CRLF, 'LivePersonDetectionPermitted=d', $eAcuteUtf8, 'sactiv', $eAcuteUtf8, $CRLF)
Assert-Bytes 'UTF-8 file with BOM is written and verified' $expected (Invoke-Runbook $in $desactive)

# 5. The section is created when missing, and "yes" verifies.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'A=1', $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'A=1', $CRLF, $CRLF, '[Campaign Manager]', $CRLF, 'LivePersonDetectionPermitted=yes', $CRLF)
Assert-Bytes 'Missing section is created and verified' $expected (Invoke-Runbook $in 'yes')

# 6. A write that changes what encoding detection would pick still verifies (second review, finding 1).
#    Before the write the file is Windows-1252: its only non-UTF-8 byte is the E9 in the old value.
#    C2 A0 is then "A-circumflex, no-break space", so line 1 is not a header. After the write the
#    bytes happen to be valid UTF-8, where C2 A0 is a no-break space and line 1 would be a header.
$in = ConvertTo-Bytes @([byte[]](0xC2, 0xA0), '[Campaign Manager]', $CRLF, 'LivePersonDetectionPermitted=no', $CRLF, '[Campaign Manager]', $CRLF, 'LivePersonDetectionPermitted=old', $eAcute, $CRLF)
$expected = ConvertTo-Bytes @([byte[]](0xC2, 0xA0), '[Campaign Manager]', $CRLF, 'LivePersonDetectionPermitted=no', $CRLF, '[Campaign Manager]', $CRLF, 'LivePersonDetectionPermitted=yes', $CRLF)
Assert-Bytes 'Write that makes the file valid UTF-8 still verifies' $expected (Invoke-Runbook $in 'yes')

# 7. The writer reports the encoding it chose (-PassThru), which the read-back uses.
$writer = Join-Path (Split-Path -Parent $PSScriptRoot) 'Scripts\Runbooks\Write-OctopusVariablesToInf.ps1'
$path = Join-Path ([System.IO.Path]::GetTempPath()) ("def323-" + [guid]::NewGuid().ToString('N') + '.inf')
[System.IO.File]::WriteAllBytes($path, (ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcuteUtf8, $CRLF)))
$OctopusParameters = @{ K = 'v' }
$result = $null
try { $result = & $writer -InfPath $path -Mappings @('System|Key|K') -PassThru -Confirm:$false 6>$null } catch { }
Remove-Item -LiteralPath $path -Force
if ($null -ne $result -and $result.Encoding.WebName -eq 'utf-8' -and $result.PreambleLength -eq 0) {
    $script:passes++
    Write-Host "PASS  Writer -PassThru reports the encoding it chose" -ForegroundColor Green
}
else {
    $script:failures++
    Write-Host "FAIL  Writer -PassThru reports the encoding it chose" -ForegroundColor Red
    Write-Host "      result: $($result | Out-String)"
}

Write-Host ""
Write-Host "$script:passes passed, $script:failures failed"
if ($script:failures -gt 0) { exit 1 }
exit 0
