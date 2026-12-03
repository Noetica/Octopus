<#
.SYNOPSIS
    Shared helpers for the byte-level INF tests (DEF-323). Dot-source from a test script.

.DESCRIPTION
    Pure ASCII on purpose: the two PowerShell editions read a BOM-less .ps1 in different encodings.
#>

$script:failures = 0
$script:passes = 0

function ConvertTo-Bytes {
    # Builds a byte array from a mix of ASCII strings and integer byte values.
    param([object[]]$Parts)
    $list = New-Object System.Collections.Generic.List[byte]
    foreach ($part in $Parts) {
        if ($part -is [string]) {
            foreach ($b in [System.Text.Encoding]::ASCII.GetBytes($part)) { $list.Add($b) }
        }
        elseif ($part -is [byte[]]) {
            $list.AddRange($part)
        }
        else {
            $list.Add([byte]$part)
        }
    }
    return ,$list.ToArray()
}

function Format-Bytes {
    param([byte[]]$Bytes)
    return (($Bytes | ForEach-Object { '{0:x2}' -f $_ }) -join ' ')
}
function Assert-Bytes {
    param([string]$Name, [byte[]]$Expected, $Result)
    if ($null -ne $Result.Error) {
        $script:failures++
        Write-Host "FAIL  $Name" -ForegroundColor Red
        Write-Host "      threw: $($Result.Error)"
        return
    }
    $actual = [byte[]]$Result.Bytes
    $same = ($actual.Length -eq $Expected.Length)
    if ($same) {
        for ($i = 0; $i -lt $actual.Length; $i++) {
            if ($actual[$i] -ne $Expected[$i]) { $same = $false; break }
        }
    }
    if ($same) {
        $script:passes++
        Write-Host "PASS  $Name" -ForegroundColor Green
    }
    else {
        $script:failures++
        Write-Host "FAIL  $Name" -ForegroundColor Red
        Write-Host "      expected: $(Format-Bytes $Expected)"
        Write-Host "      actual:   $(Format-Bytes $actual)"
    }
}

function Assert-Throws {
    param([string]$Name, [byte[]]$Original, $Result, [string]$MessageLike)
    $unchanged = ((Format-Bytes $Result.Bytes) -eq (Format-Bytes $Original))
    if ($null -ne $Result.Error -and $unchanged -and "$($Result.Error)" -like $MessageLike) {
        $script:passes++
        Write-Host "PASS  $Name" -ForegroundColor Green
    }
    else {
        $script:failures++
        Write-Host "FAIL  $Name" -ForegroundColor Red
        Write-Host "      error: $($Result.Error)"
        Write-Host "      file unchanged: $unchanged"
    }
}

$CRLF = [byte[]](13, 10)
$LF = [byte[]](10)
$CR = [byte[]](13)
$eAcute = 0xE9                       # e-acute in Windows-1252
$eAcuteUtf8 = [byte[]](0xC3, 0xA9)   # e-acute in UTF-8
