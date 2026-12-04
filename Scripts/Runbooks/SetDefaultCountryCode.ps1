# Default country code to set/update

function Write-InfFileSafely {
    # Replaces the INF at $Path with $Bytes, never writing the INF in place (DEF-323).
    # Write-OctopusVariablesToInf.ps1, SetDefaultCountryCode.ps1 and AddTalkdeskBranding.ps1 carry
    # identical copies of this function, so each stays self-contained;
    # Tests\Write-InfFileSafely.Tests.ps1 checks they match.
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

# Never write the live INF in place: a write that failed partway would truncate it.
# Write-InfFileSafely stages the content next to it and swaps it in, or stops with an error that
# says whether the INF is unchanged (DEF-323).
try {
    Write-InfFileSafely -Path $filePath -Bytes ($preamble + $carrier.GetBytes($newContent.ToString()))
    Write-Host "Updated successfully. DefaultCountryCode=$defaultCountryCode"
}
catch {
    Write-Error "Failed to update ${iniFilePath}: $($_.Exception.Message)"
    exit 1
}
