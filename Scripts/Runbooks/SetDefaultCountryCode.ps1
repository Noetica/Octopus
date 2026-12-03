# Default country code to set/update
$defaultCountryCode = $OctopusParameters["Tenant.DefaultCountryCode"];
$iniFilePath = $OctopusParameters["Noetica.Inf"];

# Validate defaultCountryCode is not empty
if ([string]::IsNullOrWhiteSpace($defaultCountryCode)) {
    Write-Error "DefaultCountryCode in Octopus variables is blank."
    exit 1
}

# Validate defaultCountryCode format: +{digits}. [0-9], not \d: \d also accepts non-ASCII digits.
# \z, not $: $ also matches before a final line feed, which would add a blank line to the INF.
if ($defaultCountryCode -notmatch '^\+[0-9]+\z') {
    Write-Error "DefaultCountryCode in Octopus variables must match the pattern '+{digits}' (e.g., +44, +1). Current value is: '$defaultCountryCode'"
    exit 1
}

# Verify file exists. Noetica.Inf may be a wildcard, as Get-Content allowed before DEF-323, but it
# must match exactly one file. The same resolved file is read and written.
if (-not (Test-Path $iniFilePath)) {
    Write-Error "File $iniFilePath not found"
    exit 1
}
$resolvedInf = @(Resolve-Path -Path $iniFilePath -ErrorAction Stop)
if ($resolvedInf.Count -ne 1) {
    Write-Error "Noetica.Inf '$iniFilePath' matches $($resolvedInf.Count) files. It must match exactly one."
    exit 1
}

# Read the file as bytes and hold it as Latin-1 text, which maps each byte to one character and back
# unchanged. Every line other than DefaultCountryCode keeps its exact bytes and its own line ending,
# under Windows PowerShell 5.1 and PowerShell 7 (DEF-323). Get-Content -Encoding Default reads UTF-8
# under PowerShell 7 and corrupted Windows-1252 text. The value written is ASCII (+digits).
$latin1 = [System.Text.Encoding]::GetEncoding(28591)
$filePath = $resolvedInf[0].ProviderPath
$fileBytes = [System.IO.File]::ReadAllBytes($filePath)
# BOM-less files keep the byte carrier. For Unicode files, scan decoded lines
# and restore the original preamble. Check four-byte BOMs before UTF-16.
$prefix = [BitConverter]::ToString($fileBytes, 0, [Math]::Min(4, $fileBytes.Length))
$codePage = switch -Wildcard ($prefix) {
    'FF-FE-00-00' { 12000; break }
    '00-00-FE-FF' { 12001; break }
    'EF-BB-BF*'   { 65001; break }
    'FF-FE*'      { 1200; break }
    'FE-FF*'      { 1201; break }
}
$carrier = $latin1
if ($codePage) {
    $carrier = [Text.Encoding]::GetEncoding($codePage, [Text.EncoderFallback]::ExceptionFallback, [Text.DecoderFallback]::ExceptionFallback)
}
$preamble = $carrier.GetPreamble()
$body = $carrier.GetString($fileBytes, $preamble.Length, $fileBytes.Length - $preamble.Length)

# Lines are matched as text in the file's real encoding, so a byte such as Windows-1252 85 (an
# ellipsis) is not taken for whitespace. A BOM-marked file is already decoded. A BOM-less file is
# UTF-8 if it is valid UTF-8 and holds non-ASCII text, otherwise the system ANSI code page.
# This is the same rule as Write-OctopusVariablesToInf.ps1.
$matchEncoding = $null
if (-not $codePage) {
    try {
        $asUtf8 = (New-Object System.Text.UTF8Encoding($false, $true)).GetString($fileBytes)
        if ($asUtf8 -match '[^\x00-\x7F]') { $matchEncoding = [System.Text.Encoding]::UTF8 }
    }
    catch [System.Text.DecoderFallbackException] { }
    if ($null -eq $matchEncoding) {
        if ($PSVersionTable.PSEdition -eq 'Core') { $matchEncoding = [System.Text.Encoding]::GetEncoding(0) }
        else { $matchEncoding = [System.Text.Encoding]::Default }
    }
}

$content = @()
$endings = @()
$position = 0
foreach ($match in [regex]::Matches($body, "\r\n|\n|\r")) {
    $content += $body.Substring($position, $match.Index - $position)
    $endings += $match.Value
    $position = $match.Index + $match.Length
}
if ($position -lt $body.Length) {
    # Last line with no line ending
    $content += $body.Substring($position)
    $endings += ''
}

# An inserted line uses the file's first line ending, or CRLF for a file with none.
$firstEnding = [regex]::Match($body, "\r\n|\n|\r")
$newLine = if ($firstEnding.Success) { $firstEnding.Value } else { "`r`n" }

$matchText = foreach ($line in $content) {
    if ($matchEncoding) { $matchEncoding.GetString($latin1.GetBytes($line)) } else { $line }
}
$matchText = @($matchText)

$inSection = $false
$sectionLine = -1
$linesToReplace = @()

Write-Host "Scanning $iniFilePath..."

# Scan for [Predictive] section and find DefaultCountryCode lines
for ($i = 0; $i -lt $content.Count; $i++) {
    if ($matchText[$i] -match '^\s*\[Predictive\]\s*$') {
        # Found the [Predictive] section header (allowing whitespace)
        $inSection = $true
        $sectionLine = $i
        Write-Host "Found [Predictive] section at line $($i + 1)"
    }
    elseif ($inSection -and $matchText[$i] -match '^\s*\[.*\]') {
        # Hit another section, stop scanning (headers may be indented, as for [Predictive])
        break
    }
    elseif ($inSection -and $matchText[$i] -match '^DefaultCountryCode=') {
        # Found DefaultCountryCode variable (ignores lines starting with ";")
        Write-Host "Found DefaultCountryCode at line $($i + 1)"
        $linesToReplace += $i
    }
}

# Ensure [Predictive] section was found
if ($sectionLine -lt 0) {
    Write-Error "[Predictive] section not found"
    exit 1
}

# Build new content: replace existing or add new DefaultCountryCode. Each line keeps its own ending.
$newContent = New-Object System.Text.StringBuilder
for ($i = 0; $i -lt $content.Count; $i++) {
    if ($linesToReplace -contains $i) {
        # Replace existing DefaultCountryCode line
        [void]$newContent.Append("DefaultCountryCode=$defaultCountryCode").Append($endings[$i])
    }
    elseif ($linesToReplace.Count -eq 0 -and $i -eq $sectionLine) {
        # Add DefaultCountryCode after [Predictive] header if it wasn't found.
        # A header that is the unterminated last line gains a line ending first.
        $headerEnding = if ($endings[$i] -eq '') { $newLine } else { $endings[$i] }
        [void]$newContent.Append($content[$i]).Append($headerEnding)
        [void]$newContent.Append("DefaultCountryCode=$defaultCountryCode").Append($newLine)
    }
    else {
        # Keep the original line
        [void]$newContent.Append($content[$i]).Append($endings[$i])
    }
}

# Never write the live INF in place: a write that failed partway would truncate it. Stage the whole
# output in a new file in the same directory, then replace the INF with it in one step (DEF-323).
# File.Replace keeps the INF's ACL and attributes.
$stagingPath = Join-Path (Split-Path -Parent $filePath) ('.' + [System.IO.Path]::GetFileName($filePath) + '.' + [guid]::NewGuid().ToString('N') + '.tmp')
try {
    [System.IO.File]::WriteAllBytes($stagingPath, ($preamble + $carrier.GetBytes($newContent.ToString())))
    # Another process, such as a virus scanner, can hold the INF or the new file open for a moment,
    # and the replace then fails with an IOException. Retry a few times; the INF is untouched until a
    # replace succeeds. [NullString]::Value passes a real null (no backup): PowerShell turns $null
    # into an empty string for a .NET string parameter.
    for ($attempt = 1; ; $attempt++) {
        try {
            [System.IO.File]::Replace($stagingPath, $filePath, [NullString]::Value)
            break
        }
        catch {
            $cause = if ($_.Exception.InnerException) { $_.Exception.InnerException } else { $_.Exception }
            if ($cause -isnot [System.IO.IOException] -or $attempt -ge 5) { throw }
            Start-Sleep -Milliseconds (200 * $attempt)
        }
    }
    Write-Host "Updated successfully. DefaultCountryCode=$defaultCountryCode"
}
catch {
    if (Test-Path -LiteralPath $stagingPath) {
        Remove-Item -LiteralPath $stagingPath -Force -ErrorAction SilentlyContinue
    }
    Write-Error "Failed to update ${iniFilePath}: $($_.Exception.Message) The INF is unchanged."
    exit 1
}