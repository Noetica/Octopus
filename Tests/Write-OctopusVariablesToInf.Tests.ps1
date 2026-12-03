<#
.SYNOPSIS
    Byte-level tests for Scripts/Runbooks/Write-OctopusVariablesToInf.ps1 (DEF-323).

.DESCRIPTION
    Writing one key must leave every other byte of the INF as it was, under Windows PowerShell 5.1
    and PowerShell 7. Run under both editions:

        powershell -NoProfile -File .\Tests\Write-OctopusVariablesToInf.Tests.ps1
        pwsh       -NoProfile -File .\Tests\Write-OctopusVariablesToInf.Tests.ps1

    Exits 0 when every case passes, 1 otherwise.

    This file is pure ASCII on purpose: the two editions read a BOM-less .ps1 in different encodings.
    Fixtures are built from byte values, never from literal non-ASCII characters.
#>

$ErrorActionPreference = 'Stop'

$writer = Join-Path (Split-Path -Parent $PSScriptRoot) 'Scripts\Runbooks\Write-OctopusVariablesToInf.ps1'
. (Join-Path $PSScriptRoot 'InfTestHelpers.ps1')

function Invoke-Writer {
    # Writes $Bytes to a temp INF, runs the writer, returns the resulting bytes (or the error).
    param(
        [byte[]]$Bytes,
        [string[]]$Mappings,
        [hashtable]$Values,
        [hashtable]$Extra = @{}
    )

    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("def323-" + [guid]::NewGuid().ToString('N') + '.inf')
    [System.IO.File]::WriteAllBytes($path, $Bytes)
    $OctopusParameters = $Values
    $err = $null
    try {
        & $writer -InfPath $path -Mappings $Mappings -Confirm:$false @Extra 6>$null | Out-Null
    }
    catch {
        $err = $_
    }
    $after = [System.IO.File]::ReadAllBytes($path)
    Remove-Item -LiteralPath $path -Force
    return [PSCustomObject]@{ Bytes = $after; Error = $err }
}


Write-Host "Write-OctopusVariablesToInf.ps1 tests under PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

# 1. The DEF-323 report: an unrelated Windows-1252 line survives a write to another key.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF, 'NatsUrl=old', $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF, 'NatsUrl=nats://x:4222', $CRLF)
Assert-Bytes 'Windows-1252 byte on an unrelated line is preserved' $expected (Invoke-Writer $in @('System|NatsUrl|N') @{ N = 'nats://x:4222' })

# 2. A non-ASCII value is written in the file's code page (Default = system ANSI code page).
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=old', $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF)
Assert-Bytes 'Non-ASCII value is written as Windows-1252' $expected (Invoke-Writer $in @('System|TenantName|T') @{ T = 'Caf' + [char]0xE9 })

# 3. Every byte value except CR and LF survives on an unrelated line.
$all = [byte[]](0..255 | Where-Object { $_ -ne 10 -and $_ -ne 13 })
$in = ConvertTo-Bytes @('[Other]', $CRLF, 'Blob=', $all, $CRLF, '[System]', $CRLF, 'Key=old', $CRLF)
$expected = ConvertTo-Bytes @('[Other]', $CRLF, 'Blob=', $all, $CRLF, '[System]', $CRLF, 'Key=new', $CRLF)
Assert-Bytes 'All 254 non-newline byte values on an unrelated line are preserved' $expected (Invoke-Writer $in @('System|Key|K') @{ K = 'new' })

# 4. A file without a trailing newline keeps that shape.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'A=1', $CRLF, 'Key=old')
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'A=1', $CRLF, 'Key=new')
Assert-Bytes 'Missing trailing newline is not added' $expected (Invoke-Writer $in @('System|Key|K') @{ K = 'new' })

# 5. An LF-only file stays LF-only, including the inserted line.
$in = ConvertTo-Bytes @('[System]', $LF, 'A=1', $LF, '[Next]', $LF, 'B=2', $LF)
$expected = ConvertTo-Bytes @('[System]', $LF, 'A=1', $LF, 'Key=new', $LF, '[Next]', $LF, 'B=2', $LF)
Assert-Bytes 'LF line endings are preserved and used for an inserted key' $expected (Invoke-Writer $in @('System|Key|K') @{ K = 'new' })

# 6. Mixed line endings keep each line's own terminator.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'A=1', $LF, 'Key=old', $CR, 'B=2', $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'A=1', $LF, 'Key=new', $CR, 'B=2', $CRLF)
Assert-Bytes 'Mixed line endings are preserved line by line' $expected (Invoke-Writer $in @('System|Key|K') @{ K = 'new' })

# 7. A UTF-8 file with a BOM keeps its BOM and its UTF-8 text.
$bom = [byte[]](0xEF, 0xBB, 0xBF)
$in = ConvertTo-Bytes @($bom, '[System]', $CRLF, 'TenantName=Caf', $eAcuteUtf8, $CRLF, 'Key=old', $CRLF)
$expected = ConvertTo-Bytes @($bom, '[System]', $CRLF, 'TenantName=Caf', $eAcuteUtf8, $CRLF, 'Key=Caf', $eAcuteUtf8, $CRLF)
Assert-Bytes 'UTF-8 BOM and UTF-8 text are preserved with -Encoding UTF8' $expected (Invoke-Writer $in @('System|Key|K') @{ K = 'Caf' + [char]0xE9 } @{ Encoding = 'UTF8' })

# 8. A UTF-8 file without a BOM does not gain one.
$in = ConvertTo-Bytes @('[System]', $LF, 'Key=old', $LF)
$expected = ConvertTo-Bytes @('[System]', $LF, 'Key=Caf', $eAcuteUtf8, $LF)
Assert-Bytes 'UTF-8 without BOM does not gain a BOM' $expected (Invoke-Writer $in @('System|Key|K') @{ K = 'Caf' + [char]0xE9 } @{ Encoding = 'UTF8' })

# 9. Creating a missing section on a file with no trailing newline.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'A=1')
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'A=1', $CRLF, $CRLF, '[New]', $CRLF, 'Key=v', $CRLF)
Assert-Bytes 'Missing section is appended after a file with no trailing newline' $expected (Invoke-Writer $in @('New|Key|K') @{ K = 'v' } @{ CreateMissingSections = $true })

# 10. A value the code page cannot hold is refused, and nothing is written.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'Key=old', $CRLF)
Assert-Throws 'Value outside the code page is refused and the file is unchanged' $in (Invoke-Writer $in @('System|Key|K') @{ K = 'x' + [char]0x4E2D }) '*cannot be written*'

# 11. A file that is not valid in the chosen encoding is refused, and nothing is written.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF, 'Key=old', $CRLF)
Assert-Throws 'Windows-1252 file read as UTF-8 is refused and the file is unchanged' $in (Invoke-Writer $in @('System|Key|K') @{ K = 'new' } @{ Encoding = 'UTF8' }) '*not valid*'

# 12. A UTF-16 LE file with a BOM is edited as UTF-16 and keeps its BOM and CRLF endings.
$utf16 = New-Object System.Text.UnicodeEncoding($false, $false)
$in = ConvertTo-Bytes @([byte[]](0xFF, 0xFE), $utf16.GetBytes("[System]`r`nTenantName=Caf" + [char]0xE9 + "`r`nKey=old`r`n"))
$expected = ConvertTo-Bytes @([byte[]](0xFF, 0xFE), $utf16.GetBytes("[System]`r`nTenantName=Caf" + [char]0xE9 + "`r`nKey=new`r`n"))
Assert-Bytes 'UTF-16 LE file with BOM is preserved' $expected (Invoke-Writer $in @('System|Key|K') @{ K = 'new' })

# 13. Several mappings in one call: one creates a section, the next inserts into it, a third replaces.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF, 'A=old', $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF, 'A=1', $CRLF, $CRLF, '[New]', $CRLF, 'X=2', $CRLF, 'Y=3', $CRLF)
Assert-Bytes 'Several mappings in one call' $expected (Invoke-Writer $in @('New|X|X', 'New|Y|Y', 'System|A|A') @{ X = '2'; Y = '3'; A = '1' } @{ CreateMissingSections = $true })

# 14. A zero-byte file gets the section with CRLF endings.
$in = New-Object byte[] 0
$expected = ConvertTo-Bytes @('[New]', $CRLF, 'Key=v', $CRLF)
Assert-Bytes 'Zero-byte file with -CreateMissingSections' $expected (Invoke-Writer $in @('New|Key|K') @{ K = 'v' } @{ CreateMissingSections = $true })

# 15. -WhatIf writes nothing.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'Key=old', $CRLF)
Assert-Bytes '-WhatIf leaves the file unchanged' $in (Invoke-Writer $in @('System|Key|K') @{ K = 'new' } @{ WhatIf = $true })

# 16. A BOM-less file that is valid UTF-8 with non-ASCII text stays UTF-8 under -Encoding Default.
#     The old PowerShell 7 writer left some sites' INF files like this (PR #65 review, finding 1).
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcuteUtf8, $CRLF, 'Owner=old', $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcuteUtf8, $CRLF, 'Owner=Andr', $eAcuteUtf8, $CRLF)
Assert-Bytes 'BOM-less UTF-8 file is detected and written as UTF-8' $expected (Invoke-Writer $in @('System|Owner|O') @{ O = 'Andr' + [char]0xE9 })

# 17. A BOM-less UTF-8 file with a non-ASCII section name is matched in UTF-8.
$in = ConvertTo-Bytes @('[Caf', $eAcuteUtf8, ']', $LF, 'Key=old', $LF)
$expected = ConvertTo-Bytes @('[Caf', $eAcuteUtf8, ']', $LF, 'Key=new', $LF)
Assert-Bytes 'Non-ASCII section name in a BOM-less UTF-8 file is matched' $expected (Invoke-Writer $in @(('Caf' + [char]0xE9 + '|Key|K')) @{ K = 'new' })

function Assert-IoFailureStops {
    # Runs the writer in a new process of this PowerShell edition, with the default error preference
    # and no enclosing try (as an Octopus step does), while $Arrange makes the file fail to read or
    # write. An enclosing try would turn the error into a stop and hide the bug.
    # Passes only if the run fails, returns no -PassThru result, and the bytes survive.
    param([string]$Name, [byte[]]$Original, [scriptblock]$Arrange, [scriptblock]$Release)

    $id = [guid]::NewGuid().ToString('N')
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("def323-$id.inf")
    $wrapper = Join-Path ([System.IO.Path]::GetTempPath()) ("def323-$id.ps1")
    [System.IO.File]::WriteAllBytes($path, $Original)
    Set-Content -LiteralPath $wrapper -Encoding ASCII -Value @(
        '$OctopusParameters = @{ K = ''v'' }'
        "`$r = & '$writer' -InfPath '$path' -Mappings @('New|Key|K') -CreateMissingSections -PassThru -Confirm:`$false"
        'if ($null -ne $r) { ''PASSTHRU-RETURNED'' }'
    )
    $exe = (Get-Process -Id $PID).Path
    $state = & $Arrange $path
    try {
        # Windows PowerShell 5.1 turns the child's stderr into an error record; do not stop on it here.
        $ErrorActionPreference = 'Continue'
        $output = & $exe -NoProfile -NonInteractive -File $wrapper 2>&1 | Out-String
        $exitCode = $LASTEXITCODE
    }
    finally {
        & $Release $path $state
    }
    $after = [System.IO.File]::ReadAllBytes($path)
    Remove-Item -LiteralPath $path, $wrapper -Force
    $unchanged = ((Format-Bytes $after) -eq (Format-Bytes $Original))
    $passThru = $output -match 'PASSTHRU-RETURNED'
    if ($exitCode -ne 0 -and -not $passThru -and $unchanged) {
        $script:passes++
        Write-Host "PASS  $Name" -ForegroundColor Green
    }
    else {
        $script:failures++
        Write-Host "FAIL  $Name" -ForegroundColor Red
        Write-Host "      exit code: $exitCode; PassThru returned: $passThru; file unchanged: $unchanged"
    }
}

# 18. A failed read stops the writer before it writes anything (third review, finding 1).
#     The file is held open with no sharing, so the writer cannot read it.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF)
Assert-IoFailureStops 'Failed read stops the writer and the file is unchanged' $in `
    { param($p) [System.IO.File]::Open($p, 'Open', 'ReadWrite', 'None') } `
    { param($p, $stream) $stream.Dispose() }

# 19. A failed write stops the writer: no success message and no -PassThru result (third review, finding 2).
$in = ConvertTo-Bytes @('[System]', $CRLF, 'Key=old', $CRLF)
Assert-IoFailureStops 'Failed write on a read-only file stops the writer' $in `
    { param($p) Set-ItemProperty -LiteralPath $p -Name IsReadOnly -Value $true } `
    { param($p, $s) Set-ItemProperty -LiteralPath $p -Name IsReadOnly -Value $false }

# 20. The writer never writes the live INF in place: it stages the output in a new file next to it,
#     then replaces the INF (fourth review). A write that fails partway can then only damage the
#     staging file. Windows offers no simple way to fail a write midway, so this case makes the
#     staging file impossible to create while the INF stays writable in place. Writing in place
#     would succeed here; staging must fail, write nothing, and leave no staging file behind.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=x', $CRLF, 'FinalSetting=on', $CRLF)
$path = New-NoCreateDirectory $in
$OctopusParameters = @{ T = 'new' }
$err = $null
try { & $writer -InfPath $path -Mappings @('System|TenantName|T') -Confirm:$false 6>$null | Out-Null } catch { $err = $_ }
$after = [System.IO.File]::ReadAllBytes($path)
$leftovers = @(Get-ChildItem -LiteralPath (Split-Path -Parent $path) -Force | Where-Object { $_.Name -ne 'synthesys.inf' })
Remove-NoCreateDirectory $path
Assert-Throws 'INF is not written in place: a failed staging write leaves it unchanged' $in ([PSCustomObject]@{ Bytes = $after; Error = $err }) '*The INF is unchanged*'
if ($leftovers.Count -ne 0) {
    $script:failures++
    Write-Host "FAIL  No staging file is left behind ($($leftovers.Name -join ', '))" -ForegroundColor Red
}

# 21. A successful staged write replaces the INF, leaves no staging file, and keeps the INF's
#     read-only attribute unset and its other bytes unchanged.
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("def323-dir-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir | Out-Null
$path = Join-Path $dir 'synthesys.inf'
[System.IO.File]::WriteAllBytes($path, (ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=x', $CRLF, 'FinalSetting=on', $CRLF)))
$OctopusParameters = @{ T = 'new' }
& $writer -InfPath $path -Mappings @('System|TenantName|T') -Confirm:$false 6>$null | Out-Null
$after = [System.IO.File]::ReadAllBytes($path)
$names = @(Get-ChildItem -LiteralPath $dir -Force | ForEach-Object Name)
Remove-Item -LiteralPath $dir -Recurse -Force
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=new', $CRLF, 'FinalSetting=on', $CRLF)
Assert-Bytes 'Staged write replaces the INF' $expected ([PSCustomObject]@{ Bytes = $after; Error = $null })
if ($names.Count -ne 1) {
    $script:failures++
    Write-Host "FAIL  Only synthesys.inf remains after a staged write ($($names -join ', '))" -ForegroundColor Red
}

Write-Host ""
Write-Host "$script:passes passed, $script:failures failed"
if ($script:failures -gt 0) { exit 1 }
exit 0
