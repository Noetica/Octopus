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

.PARAMETER PlanOnly
    Return Original and Updated bytes without writing. Both can contain passwords.
    Capture the result privately. Never log it or pass it to Octopus output variables.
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
    [switch]$PassThru,

    # For transactional callers only. The result holds secrets. Never emit it to a log.
    [switch]$PlanOnly
)

function Write-InfFileSafely {
    # Replaces the INF at $Path with $Bytes, never writing the INF in place (DEF-323).
    # Every runbook that edits the INF carries an identical copy of this function, so each stays
    # self-contained; Tests\Write-InfFileSafely.Tests.ps1 lists the copies and checks they match.
    #
    #   1. Refuse a read-only INF, or one with more than one name (hard link): replacing one name
    #      would leave the others with the old settings.
    #   2. Create an empty staging file next to the INF, give it the INF's own access rules, then
    #      write the new content into it.
    #   3. Swap it in with File.Replace, keeping the old INF as a backup file. Retry while the INF
    #      and the staging file are both intact, for example when a virus scanner holds one open.
    #      Just before each attempt, including the first, the INF must read back with the bytes the
    #      new content was built from (-ExpectedBytes, or the INF as read here): stop if another
    #      process changed it, rather than undo that change, and never replace an INF unread. Only
    #      the moment between that check and File.Replace is unguarded; this is accepted risk.
    #   4. On success, delete the backup; it holds the old INF, which may include passwords.
    #   5. On failure, decide from the disk: report the INF unchanged only if it still holds its
    #      original bytes; restore it from the backup if Windows left it missing; otherwise keep
    #      the backup and the new content and report both paths.
    #
    # -ExpectedBytes is the INF as the caller read it to build $Bytes. Pass it, so a change made
    # after that read is not undone. Without it, the INF as read here is used.
    # -ReplaceAction is for tests only. It defaults to [System.IO.File]::Replace.
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [byte[]]$Bytes,

        [AllowEmptyCollection()]
        [byte[]]$ExpectedBytes,

        [scriptblock]$ReplaceAction = { param($Source, $Destination, $Backup) [System.IO.File]::Replace($Source, $Destination, $Backup) }
    )

    $onWindows = ($PSVersionTable.PSEdition -ne 'Core') -or $IsWindows

    function Get-ExceptionMessage($ErrorRecord) {
        $e = $ErrorRecord.Exception
        if ($e -is [System.Management.Automation.MethodInvocationException] -and $e.InnerException) { $e = $e.InnerException }
        return $e.Message
    }

    function Test-HoldsBytes([string]$File, [byte[]]$Expected) {
        # True only if $File exists, can be read, and holds exactly $Expected.
        if (-not [System.IO.File]::Exists($File)) { return $false }
        try { $actual = [System.IO.File]::ReadAllBytes($File) } catch { return $false }
        return ([Convert]::ToBase64String($actual) -ceq [Convert]::ToBase64String($Expected))
    }

    $changedText = 'Another process changed the INF after this run read it, so it was not replaced. The INF keeps that change and has none of this run''s. Run again.'

    $original = [System.IO.File]::ReadAllBytes($Path)
    if ($PSBoundParameters.ContainsKey('ExpectedBytes')) {
        if ([Convert]::ToBase64String($original) -cne [Convert]::ToBase64String($ExpectedBytes)) {
            throw "Could not replace INF file ${Path}: $changedText"
        }
        $original = $ExpectedBytes
    }

    if ((New-Object System.IO.FileInfo($Path)).IsReadOnly) {
        throw "INF file is read-only: $Path. Nothing was written."
    }

    # 1. Hard links. If they cannot be counted, stop: the update might silently miss a name.
    try {
        if ($onWindows) {
            if (-not ('Noetica.Def323.InfFileLinks' -as [type])) {
                Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace Noetica.Def323 {
    public static class InfFileLinks {
        [StructLayout(LayoutKind.Sequential)]
        private struct ByHandleFileInformation {
            public uint FileAttributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME CreationTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastAccessTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastWriteTime;
            public uint VolumeSerialNumber;
            public uint FileSizeHigh;
            public uint FileSizeLow;
            public uint NumberOfLinks;
            public uint FileIndexHigh;
            public uint FileIndexLow;
        }
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandle(SafeFileHandle handle, out ByHandleFileInformation info);
        public static uint GetLinkCount(string path) {
            using (FileStream stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                ByHandleFileInformation info;
                if (!GetFileInformationByHandle(stream.SafeFileHandle, out info)) {
                    throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                }
                return info.NumberOfLinks;
            }
        }
    }
}
'@
            }
            $links = [Noetica.Def323.InfFileLinks]::GetLinkCount($Path)
        }
        else {
            $links = [int](& stat '-c' '%h' "$Path")
            if ($LASTEXITCODE -ne 0) { throw "stat exited with code $LASTEXITCODE" }
        }
    }
    catch {
        throw "Could not check whether INF file $Path has other names (hard links): $(Get-ExceptionMessage $_) Nothing was written."
    }
    if ($links -gt 1) {
        throw "INF file $Path has $links names (hard links). Replacing it would leave the other names with the old settings. Nothing was written."
    }

    $directory = [System.IO.Path]::GetDirectoryName($Path)
    $name = [System.IO.Path]::GetFileName($Path)
    $id = [guid]::NewGuid().ToString('N')
    $staging = [System.IO.Path]::Combine($directory, ".$name.$id.tmp")
    $backup = [System.IO.Path]::Combine($directory, ".$name.$id.bak")

    # 2. Stage: create the file empty, give it the INF's access rules, then write the content.
    try {
        (New-Object System.IO.FileStream($staging, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)).Dispose()
        if ($onWindows) {
            # Copy only the access rules (DACL); the staging file keeps its own owner. .NET is used
            # rather than Get-Acl/Set-Acl, whose module can fail to load in a mixed-edition session.
            $access = [System.Security.AccessControl.AccessControlSections]::Access
            $stagingSecurity = New-Object System.Security.AccessControl.FileSecurity
            if ($PSVersionTable.PSEdition -eq 'Core') {
                $rules = [System.IO.FileSystemAclExtensions]::GetAccessControl((New-Object System.IO.FileInfo($Path)), $access).GetSecurityDescriptorSddlForm($access)
                $stagingSecurity.SetSecurityDescriptorSddlForm($rules, $access)
                [System.IO.FileSystemAclExtensions]::SetAccessControl((New-Object System.IO.FileInfo($staging)), $stagingSecurity)
            }
            else {
                $rules = [System.IO.File]::GetAccessControl($Path, $access).GetSecurityDescriptorSddlForm($access)
                $stagingSecurity.SetSecurityDescriptorSddlForm($rules, $access)
                [System.IO.File]::SetAccessControl($staging, $stagingSecurity)
            }
        }
        else {
            [System.IO.File]::SetUnixFileMode($staging, [System.IO.File]::GetUnixFileMode($Path))
        }
        [System.IO.File]::WriteAllBytes($staging, $Bytes)
    }
    catch {
        $reason = Get-ExceptionMessage $_
        if ([System.IO.File]::Exists($staging)) { Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue }
        throw "Could not stage the new content next to INF file ${Path}: $reason The INF is unchanged."
    }

    # 3. Replace, keeping a backup. Retry only while nothing has moved.
    $failure = $null
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        if ($attempt -gt 1) { Start-Sleep -Milliseconds (200 * ($attempt - 1)) }
        # Just before each attempt, including the first, the INF must still hold the bytes the new
        # content was built from. Another process may have written it since, and replacing it would
        # undo that change. An INF that cannot be read (held open) is not replaced: the next attempt
        # checks again. Only the moment between this check and the replace is unguarded.
        # The read shares only Read: while it reads, no other process can write, rename, replace or
        # delete the INF, so the bytes checked are the bytes at $Path, whole, not a file swapped out
        # or partly rewritten mid-read. A virus scanner that only reads the INF does not block it. A
        # process that holds the INF open for writing does: the next attempt checks again.
        $earlier = if ($null -ne $failure) { "$(Get-ExceptionMessage $failure) " } else { '' }
        $current = $null
        try {
            $stream = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
            try {
                $reader = New-Object System.IO.MemoryStream
                $stream.CopyTo($reader)
                $current = $reader.ToArray()
            }
            finally { $stream.Dispose() }
        }
        catch { }
        if ($null -eq $current) {
            if ($attempt -lt 5) { continue }
            if ([System.IO.File]::Exists($staging)) { Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue }
            throw "Could not replace INF file ${Path}: ${earlier}The INF could not be read to confirm that no other process had changed it, so it was not replaced. The INF has none of this run's changes. Run again."
        }
        if ([Convert]::ToBase64String($current) -cne [Convert]::ToBase64String($original)) {
            if ([System.IO.File]::Exists($staging)) { Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue }
            throw "Could not replace INF file ${Path}: ${earlier}$changedText"
        }
        try {
            & $ReplaceAction $staging $Path $backup
            $failure = $null
            break
        }
        catch {
            $failure = $_
            $cause = $_.Exception
            if ($cause -is [System.Management.Automation.MethodInvocationException] -and $cause.InnerException) { $cause = $cause.InnerException }
            $intact = [System.IO.File]::Exists($staging) -and (Test-HoldsBytes $Path $original)
            if (-not $intact -or $cause -isnot [System.IO.IOException] -or $attempt -ge 5) { break }
            # The INF still holds its original bytes, so a backup made by this attempt is a spare copy.
            if ([System.IO.File]::Exists($backup)) { Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue }
        }
    }

    # 4. Success.
    if ($null -eq $failure) {
        if ([System.IO.File]::Exists($backup)) {
            try {
                [System.IO.File]::Delete($backup)
            }
            catch {
                Write-Warning "INF file $Path was updated, but its backup could not be deleted: $backup. It holds the previous INF, which may include passwords. Delete it by hand."
            }
        }
        return
    }

    # 5. Failure: decide from the disk.
    $reason = Get-ExceptionMessage $failure
    if (Test-HoldsBytes $Path $original) {
        if ([System.IO.File]::Exists($staging)) { Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue }
        if ([System.IO.File]::Exists($backup)) { Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue }
        throw "Could not replace INF file ${Path}: $reason The INF is unchanged."
    }
    if (-not [System.IO.File]::Exists($Path) -and (Test-HoldsBytes $backup $original)) {
        $restoreError = $null
        try {
            [System.IO.File]::Move($backup, $Path)
        }
        catch {
            $restoreError = Get-ExceptionMessage $_
        }
        if ($null -eq $restoreError) {
            if ([System.IO.File]::Exists($staging)) { Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue }
            throw "Could not replace INF file ${Path}: $reason The INF was restored from its backup and is unchanged."
        }
        $reason = "$reason Restoring the backup also failed: $restoreError"
    }
    $kept = @()
    if ([System.IO.File]::Exists($backup)) { $kept += "the previous INF is at $backup" }
    if ([System.IO.File]::Exists($staging)) { $kept += "the new content is at $staging" }
    if ($kept.Count -eq 0) { $kept += 'neither the backup nor the new content was found' }
    throw "Could not replace INF file ${Path}: $reason The INF could not be restored: $($kept -join '; '). Restore $Path by hand."
}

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

if ($PlanOnly) {
    return [PSCustomObject]@{ Original = $fileBytes; Updated = $outputBytes }
}
$targetDescription = "$resolvedPath ($changes mappings)"
if ($PSCmdlet.ShouldProcess($targetDescription, 'Update INF values')) {
    # Never write the live INF in place: a write that failed partway would truncate it.
    # Write-InfFileSafely stages the content next to it and swaps it in, or stops with an error
    # that says whether the INF is unchanged. Success output comes only after it returns.
    Write-InfFileSafely -Path $filePath -Bytes $outputBytes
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
