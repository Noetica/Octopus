# Default country code to set/update
$defaultCountryCode = $OctopusParameters["Tenant.DefaultCountryCode"];
$iniFilePath = $OctopusParameters["Noetica.Inf"];

# Validate defaultCountryCode is not empty
if ([string]::IsNullOrWhiteSpace($defaultCountryCode)) {
    Write-Error "DefaultCountryCode in Octopus variables is blank."
    exit 1
}

# Validate defaultCountryCode format: +{digits}
if ($defaultCountryCode -notmatch '^\+\d+$') {
    Write-Error "DefaultCountryCode in Octopus variables must match the pattern '+{digits}' (e.g., +44, +1). Current value is: '$defaultCountryCode'"
    exit 1
}

# Verify file exists
if (-not (Test-Path $iniFilePath)) {
    Write-Error "File $iniFilePath not found"
    exit 1
}

# Read the file as bytes and hold it as Latin-1 text, which maps each byte to one character and back
# unchanged. Every line other than DefaultCountryCode keeps its exact bytes and its own line ending,
# under Windows PowerShell 5.1 and PowerShell 7 (DEF-323). Get-Content -Encoding Default reads UTF-8
# under PowerShell 7 and corrupted Windows-1252 text. The value written is ASCII (+digits).
$latin1 = [System.Text.Encoding]::GetEncoding(28591)
$filePath = (Resolve-Path -LiteralPath $iniFilePath -ErrorAction Stop).ProviderPath
$body = $latin1.GetString([System.IO.File]::ReadAllBytes($filePath))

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

$inSection = $false
$sectionLine = -1
$linesToReplace = @()

Write-Host "Scanning $iniFilePath..."

# Scan for [Predictive] section and find DefaultCountryCode lines
for ($i = 0; $i -lt $content.Count; $i++) {
    if ($content[$i] -match '^\s*\[Predictive\]\s*$') {
        # Found the [Predictive] section header (allowing whitespace)
        $inSection = $true
        $sectionLine = $i
        Write-Host "Found [Predictive] section at line $($i + 1)"
    }
    elseif ($inSection -and $content[$i] -match '^\[.*\]') {
        # Hit another section, stop scanning
        break
    }
    elseif ($inSection -and $content[$i] -match '^DefaultCountryCode=') {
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

try {
    [System.IO.File]::WriteAllBytes($filePath, $latin1.GetBytes($newContent.ToString()))
    Write-Host "Updated successfully. DefaultCountryCode=$defaultCountryCode"
}
catch {
    Write-Error "Failed to update ${iniFilePath}: $($_.Exception.Message)"
    exit 1
}