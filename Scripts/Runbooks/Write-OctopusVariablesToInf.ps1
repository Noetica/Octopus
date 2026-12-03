<#
.SYNOPSIS
    Writes Octopus variables into an INF file (such as synthesys.inf) using Section|Key|Variable mappings.

.DESCRIPTION
    Only the mapped keys change. Every other byte of the file stays as it was, under both
    Windows PowerShell 5.1 and PowerShell 7 (DEF-323):
      - unrelated lines keep their exact bytes, whatever their encoding;
      - each line keeps its own line ending (CRLF, LF or CR);
      - a byte order mark is kept, and none is added;
      - a file with no final newline still has none, unless a line is inserted after its last line.

    The file is carried as Latin-1 text, which maps each byte to one character and back unchanged.
    Only the text this script writes is encoded in the file's real encoding (-Encoding).
    The script refuses, and writes nothing, when:
      - a value cannot be written in that encoding, such as a Chinese character in Windows-1252;
      - the existing file is not valid in that encoding, such as a Windows-1252 file read as UTF-8.

.PARAMETER Encoding
    The file's encoding. A byte order mark in the file overrides it.
      Default  the system ANSI code page (Windows-1252 on UK and US servers), under both editions.
               PowerShell 7's own 'Default' is UTF-8, which is why this script does not use it.
               Exception: a file with no BOM that is valid UTF-8 and holds non-ASCII text is
               treated as UTF-8, so it is never left in two encodings.
      UTF8     UTF-8.
      Unicode  UTF-16 little-endian.
      ASCII    7-bit ASCII.

.PARAMETER PassThru
    After writing, returns an object with the file's Path, the Encoding the script chose, and the
    PreambleLength (BOM bytes). A caller that reads the file back must decode it with these: running
    encoding detection again on the new bytes can choose differently (DEF-323).
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory = $false)]
    [string]$InfPath,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string[]]$Mappings,

    [Parameter(Mandatory = $false)]
    [switch]$CreateMissingSections,

    [Parameter(Mandatory = $false)]
    [ValidateSet('Default', 'UTF8', 'Unicode', 'ASCII')]
    [string]$Encoding = 'Default',

    [Parameter(Mandatory = $false)]
    [switch]$PassThru
)

function Get-OctopusVariableValue {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    if ($null -eq $OctopusParameters) {
        throw 'OctopusParameters is not available in the current execution context.'
    }

    if (-not $OctopusParameters.ContainsKey($Name)) {
        throw "Octopus variable '$Name' was not found."
    }

    return [string]$OctopusParameters[$Name]
}

function ConvertTo-MappingObject {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Mapping
    )

    $parts = $Mapping.Split('|')
    if ($parts.Count -ne 3) {
        throw "Invalid mapping '$Mapping'. Expected format: Section|Key|Octopus.VariableName"
    }

    $section = $parts[0].Trim()
    $key = $parts[1].Trim()
    $variableName = $parts[2].Trim()

    if ([string]::IsNullOrWhiteSpace($section) -or [string]::IsNullOrWhiteSpace($key) -or [string]::IsNullOrWhiteSpace($variableName)) {
        throw "Invalid mapping '$Mapping'. Section, Key and variable name must all be provided."
    }

    [PSCustomObject]@{
        Section      = $section
        Key          = $key
        VariableName = $variableName
    }
}

function Get-StrictEncoding {
    # Returns the named encoding with exception fallbacks, so bad input throws instead of becoming '?' or U+FFFD.
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    $encoderFallback = [System.Text.EncoderFallback]::ExceptionFallback
    $decoderFallback = [System.Text.DecoderFallback]::ExceptionFallback

    switch ($Name) {
        'Default' {
            # Windows PowerShell 5.1: Encoding.Default is the system ANSI code page.
            # PowerShell 7: Encoding.Default is UTF-8; code page 0 is the system ANSI code page.
            if ($PSVersionTable.PSEdition -eq 'Core') {
                $codePage = [System.Text.Encoding]::GetEncoding(0).CodePage
            }
            else {
                $codePage = [System.Text.Encoding]::Default.CodePage
            }
            return [System.Text.Encoding]::GetEncoding($codePage, $encoderFallback, $decoderFallback)
        }
        'UTF8'      { return New-Object System.Text.UTF8Encoding($false, $true) }
        'Unicode'   { return New-Object System.Text.UnicodeEncoding($false, $false, $true) }
        'BigEndian' { return New-Object System.Text.UnicodeEncoding($true, $false, $true) }
        'UTF32LE'   { return New-Object System.Text.UTF32Encoding($false, $false, $true) }
        'UTF32BE'   { return New-Object System.Text.UTF32Encoding($true, $false, $true) }
        'ASCII'     { return [System.Text.Encoding]::GetEncoding(20127, $encoderFallback, $decoderFallback) }
        default     { throw "Unsupported encoding '$Name'." }
    }
}

function ConvertTo-CarrierText {
    # Encodes $Text in the file's encoding and returns it in the carrier form used for the file's lines.
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Text,

        [Parameter(Mandatory = $true)]
        $FileEncoding,

        [Parameter(Mandatory = $true)]
        $Carrier,

        [Parameter(Mandatory = $true)]
        [string]$Description
    )

    try {
        $bytes = $FileEncoding.GetBytes($Text)
    }
    catch [System.Text.EncoderFallbackException] {
        throw "$Description cannot be written in the file's encoding ($($FileEncoding.WebName)). Nothing was written."
    }

    return $Carrier.GetString($bytes)
}

function Find-SectionBounds {
    param(
        # Untyped to avoid PS 5.1 coercion issues with Object[] vs string[]
        [Parameter(Mandatory = $true)]
        $Lines,

        [Parameter(Mandatory = $true)]
        [string]$SectionName
    )

    $sectionHeaderPattern = '^\s*\[(.+)\]\s*$'
    $start = -1
    $end = $Lines.Count - 1

    for ($index = 0; $index -lt $Lines.Count; $index++) {
        if ($fileEncoding.GetString($carrier.GetBytes($Lines[$index].Text)) -match $sectionHeaderPattern) {
            if ($matches[1] -eq $SectionName) {
                $start = $index
                break
            }
        }
    }

    if ($start -eq -1) {
        return $null
    }

    for ($index = $start + 1; $index -lt $Lines.Count; $index++) {
        if ($fileEncoding.GetString($carrier.GetBytes($Lines[$index].Text)) -match $sectionHeaderPattern) {
            $end = $index - 1
            break
        }
    }

    return [PSCustomObject]@{ Start = $start; End = $end }
}

function Add-InfLine {
    # Inserts a line at $Index. The line before it gains a line ending if it had none (end of file).
    param(
        [Parameter(Mandatory = $true)]
        $Lines,

        [Parameter(Mandatory = $true)]
        [int]$Index,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Text,

        [Parameter(Mandatory = $true)]
        [string]$NewLine
    )

    if ($Index -gt 0 -and $Lines[$Index - 1].Ending -eq '') {
        $Lines[$Index - 1].Ending = $NewLine
    }

    $Lines.Insert($Index, [PSCustomObject]@{ Text = $Text; Ending = $NewLine })
}

if ([string]::IsNullOrWhiteSpace($InfPath)) {
    if ($null -ne $OctopusParameters -and $OctopusParameters.ContainsKey('Noetica.Inf')) {
        $InfPath = $OctopusParameters['Noetica.Inf']
    }
}

if ([string]::IsNullOrWhiteSpace($InfPath)) {
    throw "INF file path not provided. Use -InfPath or set Octopus variable 'Noetica.Inf'."
}

if (-not (Test-Path -LiteralPath $InfPath)) {
    throw "INF file not found: $InfPath"
}

$resolvedPath = (Resolve-Path -LiteralPath $InfPath).Path
$mappingsToApply = @($Mappings | ForEach-Object { ConvertTo-MappingObject -Mapping $_ })

$provider = $null
$drive = $null
$filePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($resolvedPath, [ref]$provider, [ref]$drive)
if ($provider.Name -ne 'FileSystem') {
    throw "INF path must point to a file on the file system: $resolvedPath"
}
# A .NET exception does not stop a script under the default error preference, so I/O errors are
# rethrown with throw. Otherwise a failed read would go on to write the file from nothing.
try {
    $fileBytes = [System.IO.File]::ReadAllBytes($filePath)
}
catch {
    throw "Could not read INF file ${filePath}: $(if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }) Nothing was written."
}

# A byte order mark overrides -Encoding. It is kept as found and never added.
$encodingName = $Encoding
$bomLength = 0
if ($fileBytes.Length -ge 3 -and $fileBytes[0] -eq 0xEF -and $fileBytes[1] -eq 0xBB -and $fileBytes[2] -eq 0xBF) {
    $encodingName = 'UTF8'; $bomLength = 3
}
elseif ($fileBytes.Length -ge 4 -and $fileBytes[0] -eq 0xFF -and $fileBytes[1] -eq 0xFE -and $fileBytes[2] -eq 0 -and $fileBytes[3] -eq 0) {
    $encodingName = 'UTF32LE'; $bomLength = 4
}
elseif ($fileBytes.Length -ge 4 -and $fileBytes[0] -eq 0 -and $fileBytes[1] -eq 0 -and $fileBytes[2] -eq 0xFE -and $fileBytes[3] -eq 0xFF) {
    $encodingName = 'UTF32BE'; $bomLength = 4
}
elseif ($fileBytes.Length -ge 2 -and $fileBytes[0] -eq 0xFF -and $fileBytes[1] -eq 0xFE) {
    $encodingName = 'Unicode'; $bomLength = 2
}
elseif ($fileBytes.Length -ge 2 -and $fileBytes[0] -eq 0xFE -and $fileBytes[1] -eq 0xFF) {
    $encodingName = 'BigEndian'; $bomLength = 2
}
elseif ($Encoding -eq 'Default') {
    # A BOM-less file that is valid UTF-8 and holds non-ASCII text is UTF-8: the earlier
    # PowerShell 7 writer left some sites' files like this. Windows-1252 text with accented
    # characters is almost never valid UTF-8, so this does not misread ANSI files.
    # Otherwise the file is ANSI. Writing ANSI into a UTF-8 file would leave it in two encodings.
    try {
        $asUtf8 = (Get-StrictEncoding -Name 'UTF8').GetString($fileBytes)
        if ($asUtf8 -match '[^\x00-\x7F]') {
            $encodingName = 'UTF8'
        }
    }
    catch [System.Text.DecoderFallbackException] {
        # Not valid UTF-8: keep the ANSI code page.
    }
}

$fileEncoding = Get-StrictEncoding -Name $encodingName

# Carrier: the encoding the file's lines are held in while they are edited.
# Byte-oriented encodings use Latin-1, which round-trips every byte unchanged.
# UTF-16 and UTF-32 use multibyte line endings, so each is carried as itself.
if ($encodingName -in 'Unicode', 'BigEndian', 'UTF32LE', 'UTF32BE') {
    $carrier = $fileEncoding
}
else {
    $carrier = [System.Text.Encoding]::GetEncoding(28591)
}

$bom = New-Object byte[] $bomLength
[System.Array]::Copy($fileBytes, $bom, $bomLength)
$bodyLength = $fileBytes.Length - $bomLength

# Refuse a file that is not valid in its encoding, rather than rewriting it.
try {
    [void]$fileEncoding.GetString($fileBytes, $bomLength, $bodyLength)
}
catch [System.Text.DecoderFallbackException] {
    throw "INF file is not valid $($fileEncoding.WebName): $resolvedPath. Check -Encoding. Nothing was written."
}

$body = $carrier.GetString($fileBytes, $bomLength, $bodyLength)

# Split into lines, keeping each line's own ending. A final empty piece with no ending is not a line.
# Use ArrayList (no type constraints) to avoid PS 5.1 generic List[string] coercion issues
$updatedLines = New-Object System.Collections.ArrayList
$position = 0
foreach ($match in [regex]::Matches($body, "\r\n|\n|\r")) {
    [void]$updatedLines.Add([PSCustomObject]@{ Text = $body.Substring($position, $match.Index - $position); Ending = $match.Value })
    $position = $match.Index + $match.Length
}
if ($position -lt $body.Length) {
    [void]$updatedLines.Add([PSCustomObject]@{ Text = $body.Substring($position); Ending = '' })
}

# Inserted lines use the file's first line ending, or CRLF for a file with none.
$firstEnding = [regex]::Match($body, "\r\n|\n|\r")
$newLine = if ($firstEnding.Success) { $firstEnding.Value } else { "`r`n" }

$changes = 0

foreach ($mapping in $mappingsToApply) {
    $section = ConvertTo-CarrierText -Text $mapping.Section -FileEncoding $fileEncoding -Carrier $carrier -Description "Section name [$($mapping.Section)]"
    $replacementValue = Get-OctopusVariableValue -Name $mapping.VariableName
    $newLineText = ConvertTo-CarrierText -Text "$($mapping.Key)=$replacementValue" -FileEncoding $fileEncoding -Carrier $carrier -Description "Value for [$($mapping.Section)] $($mapping.Key)"

    $sectionBounds = Find-SectionBounds -Lines $updatedLines -SectionName $mapping.Section
    if ($null -eq $sectionBounds) {
        if (-not $CreateMissingSections) {
            throw "Section [$($mapping.Section)] was not found. Use -CreateMissingSections to add it."
        }

        if ($updatedLines.Count -gt 0 -and $updatedLines[$updatedLines.Count - 1].Text.Trim() -ne '') {
            Add-InfLine -Lines $updatedLines -Index $updatedLines.Count -Text '' -NewLine $newLine
        }

        Add-InfLine -Lines $updatedLines -Index $updatedLines.Count -Text "[$section]" -NewLine $newLine
        Add-InfLine -Lines $updatedLines -Index $updatedLines.Count -Text $newLineText -NewLine $newLine
        $changes++
        continue
    }

    $keyPattern = '^\s*' + [regex]::Escape($mapping.Key) + '\s*='
    $targetIndex = -1

    for ($index = $sectionBounds.Start + 1; $index -le $sectionBounds.End; $index++) {
        if ($fileEncoding.GetString($carrier.GetBytes($updatedLines[$index].Text)) -match $keyPattern) {
            $targetIndex = $index
            break
        }
    }

    if ($targetIndex -ge 0) {
        $updatedLines[$targetIndex].Text = $newLineText
    }
    else {
        Add-InfLine -Lines $updatedLines -Index ($sectionBounds.End + 1) -Text $newLineText -NewLine $newLine
    }

    $changes++
}

$builder = New-Object System.Text.StringBuilder
foreach ($line in $updatedLines) {
    [void]$builder.Append($line.Text).Append($line.Ending)
}
$bodyBytes = $carrier.GetBytes($builder.ToString())
$outputBytes = New-Object byte[] ($bom.Length + $bodyBytes.Length)
[System.Array]::Copy($bom, 0, $outputBytes, 0, $bom.Length)
[System.Array]::Copy($bodyBytes, 0, $outputBytes, $bom.Length, $bodyBytes.Length)

$targetDescription = "$resolvedPath ($changes mappings)"
if ($PSCmdlet.ShouldProcess($targetDescription, 'Update INF values')) {
    # Never write the live INF in place: a write that failed partway would truncate it. Stage the
    # whole output in a new file in the same directory, then replace the INF with it in one step.
    # File.Replace keeps the INF's ACL and attributes, and fails on a read-only INF.
    # Rethrow, so success output and the -PassThru result come only after the replace succeeds.
    $stagingPath = Join-Path (Split-Path -Parent $filePath) ('.' + [System.IO.Path]::GetFileName($filePath) + '.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [System.IO.File]::WriteAllBytes($stagingPath, $outputBytes)
        # Another process, such as a virus scanner, can hold the INF or the new file open for a
        # moment, and the replace then fails with an IOException. Retry a few times; the INF is
        # untouched until a replace succeeds. [NullString]::Value passes a real null (no backup):
        # PowerShell turns $null into an empty string for a .NET string parameter.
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
    }
    catch {
        throw "Could not write INF file ${filePath}: $(if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }) The INF is unchanged."
    }
    finally {
        if (Test-Path -LiteralPath $stagingPath) {
            Remove-Item -LiteralPath $stagingPath -Force -ErrorAction SilentlyContinue
        }
    }
    Write-Host "Updated INF file: $resolvedPath"
    Write-Host "Mappings applied: $changes"

    if ($PassThru) {
        [PSCustomObject]@{
            Path           = $filePath
            Encoding       = $fileEncoding
            PreambleLength = $bom.Length
        }
    }
}
