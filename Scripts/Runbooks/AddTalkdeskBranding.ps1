<#
.SYNOPSIS
    Adds the Talkdesk Branding property and its settings to a Synthesys server.

.DESCRIPTION
    Three steps. Each one is safe to run again: it adds only what is missing.

      1. Adds these keys to the [SynthesysSwitch] section of synthesys.inf:
             TalkdeskOAUTHUrl=
             TalkdeskOAUTHScope=cas-call:authenticate
             TalkdeskOAUTHClientId=
             TalkdeskOAUTHClientSecret=
             BrandingAuthenticateUrl=
             BrandingTimeoutMs=1000
         A key that is already there keeps its value, so a secret filled in by hand survives a
         re-run. A commented-out key (;Key=) does not count as there. New keys go after the
         section's last non-blank line, and before any comment lines directly above the next
         section's header. If no key is missing, the INF is not written.
         1000 ms is the ENG-617 Call Trust baseline and NVP's own default; tune it per tenant.
      2. Creates Properties\TalkdeskBranded.xml, the property definition (UTF-8 with BOM, CRLF,
         as the other property files are). An existing file is left alone.
      3. Creates OptionalProperties\TalkdeskBranded.txt holding the property name. An existing
         file is left alone. Campaign Manager offers the property once this file is there.

    The INF is written first. If the INF write is refused (read-only, hard link, failed replace),
    no property file is created, so Campaign Manager never offers the property without its
    settings. If a property file then fails, the error says the INF was already updated.
    Under -Confirm, declining a step stops the steps after it, for the same reason.

    The INF is changed the same way as Write-OctopusVariablesToInf.ps1 changes it (DEF-323):
    every other line keeps its exact bytes and its own line ending, a byte order mark is kept,
    and the file is replaced through a staged copy (Write-InfFileSafely), never written in place.

    Before anything is written, the script checks that both folders exist and that the INF has a
    [SynthesysSwitch] section. If a check fails it stops and changes nothing. It also stops, and
    writes nothing, when the INF looks like UTF-16 or UTF-32 without a byte order mark (it holds
    NUL bytes), or when the INF changed on disk between being read and being replaced. That is
    checked just before each replace attempt; only the moment between the check and the replace
    itself is unguarded, which is accepted risk.

.PARAMETER InfPath
    The INF to update, taken literally, so [ and ] in the path are not wildcards. Defaults to the
    Octopus variable Noetica.Inf, which may be a wildcard matching exactly one file, as in
    SetDefaultCountryCode.ps1; or to C:\Synthesys\Etc\synthesys.inf when that is not set.

.PARAMETER PropertiesPath
    The folder for TalkdeskBranded.xml. Defaults to C:\Synthesys\Etc\Properties.

.PARAMETER OptionalPropertiesPath
    The folder for TalkdeskBranded.txt. Defaults to C:\Synthesys\Etc\OptionalProperties.

.EXAMPLE
    .\AddTalkdeskBranding.ps1

.EXAMPLE
    .\AddTalkdeskBranding.ps1 -WhatIf
    Shows what would be created and added without changing anything.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory = $false)]
    [string]$InfPath,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$PropertiesPath = 'C:\Synthesys\Etc\Properties',

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$OptionalPropertiesPath = 'C:\Synthesys\Etc\OptionalProperties'
)

$ErrorActionPreference = 'Stop'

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

function Get-ExceptionText($ErrorRecord) {
    $e = $ErrorRecord.Exception
    if ($e -is [System.Management.Automation.MethodInvocationException] -and $e.InnerException) { $e = $e.InnerException }
    return $e.Message
}

function New-FileIfMissing {
    # Creates $Path holding exactly $Bytes. An existing file is left alone. Returns 'Created',
    # 'Exists', or 'Declined' (at a -Confirm prompt, or under -WhatIf).
    # The content is written to a hidden .tmp file in the same folder, flushed to disk, then moved
    # to $Path. So $Path never exists empty or part-written, even if the process is killed: a
    # re-run would otherwise take such a file as complete. A killed run can leave only the .tmp
    # file, which Campaign Manager ignores (it is not .xml or .txt).
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [byte[]]$Bytes
    )

    $Path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if ([System.IO.File]::Exists($Path)) {
        Write-Host "Already exists, left unchanged: $Path"
        return 'Exists'
    }
    if (-not $PSCmdlet.ShouldProcess($Path, 'Create file')) {
        return 'Declined'
    }

    $temp = [System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($Path), ".$([System.IO.Path]::GetFileName($Path)).$([guid]::NewGuid().ToString('N')).tmp")
    try {
        $stream = New-Object System.IO.FileStream($temp, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $stream.Write($Bytes, 0, $Bytes.Length)
            $stream.Flush($true)
        }
        finally {
            $stream.Dispose()
        }
        # File.Move never overwrites: it fails if $Path appeared since the check above.
        [System.IO.File]::Move($temp, $Path)
    }
    catch {
        $reason = Get-ExceptionText $_
        if ([System.IO.File]::Exists($temp)) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
        throw "Could not create ${Path}: $reason"
    }

    Write-Host "Created: $Path"
    return 'Created'
}

# --- What to write -----------------------------------------------------------------------------

$propertyName = 'TalkdeskBranded'
$infSection = 'SynthesysSwitch'

# Key order is the order they are added in. Values are ASCII.
$infSettings = @(
    @{ Key = 'TalkdeskOAUTHUrl';          Value = '' }
    @{ Key = 'TalkdeskOAUTHScope';        Value = 'cas-call:authenticate' }
    @{ Key = 'TalkdeskOAUTHClientId';     Value = '' }
    @{ Key = 'TalkdeskOAUTHClientSecret'; Value = '' }
    @{ Key = 'BrandingAuthenticateUrl';   Value = '' }
    @{ Key = 'BrandingTimeoutMs';         Value = '1000' }
)

# The property definition. Line endings are set to CRLF below, whatever this script file uses.
$propertyXml = @'
<?xml version="1.0" encoding="utf-8"?>
<Property name="TalkdeskBranded" type="Boolean">
	<DisplayName>Talkdesk Branding</DisplayName>
	<EnabledType>Optional</EnabledType>
	<Enabled>true</Enabled>
	<Modules>
    SynthesysSwitch
	</Modules>
	<Classes>
		<Class>
			Campaign
		</Class>
		<Class>
			OutboundList
		</Class>
	</Classes>
	<Hint>This setting allows you to control Talkdesk Branding</Hint>
	<Default>False</Default>
	<Widget>
		<Type>Checkbox</Type>
		<TrueValue>True</TrueValue>
		<FalseValue>False</FalseValue>
	</Widget>
	<Validation>
		<Type/>
		<Value/>
		<ErrorText/>
	</Validation>
</Property>
'@

$xmlText = ($propertyXml -replace "`r`n", "`n" -replace "`n", "`r`n") + "`r`n"
$utf8WithBom = New-Object System.Text.UTF8Encoding($true)
$xmlBytes = [byte[]]($utf8WithBom.GetPreamble() + $utf8WithBom.GetBytes($xmlText))
$txtBytes = [System.Text.Encoding]::ASCII.GetBytes($propertyName)

# --- Check everything before changing anything --------------------------------------------------

# An explicit or default path is literal. Only Noetica.Inf may be a wildcard.
$infPathIsWildcard = $false
if ([string]::IsNullOrWhiteSpace($InfPath)) {
    if ($null -ne $OctopusParameters -and -not [string]::IsNullOrWhiteSpace($OctopusParameters['Noetica.Inf'])) {
        $InfPath = $OctopusParameters['Noetica.Inf']
        $infPathIsWildcard = $true
    }
    else {
        $InfPath = 'C:\Synthesys\Etc\synthesys.inf'
    }
}

foreach ($folder in @($PropertiesPath, $OptionalPropertiesPath)) {
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
        throw "Folder not found: $folder. Nothing was changed."
    }
}

# Noetica.Inf may be a wildcard, as in SetDefaultCountryCode.ps1, but must match exactly one file.
if ($infPathIsWildcard) {
    $resolvedInf = @(Resolve-Path -Path $InfPath -ErrorAction SilentlyContinue | Where-Object { $_.Provider.Name -eq 'FileSystem' })
}
else {
    $resolvedInf = @(Resolve-Path -LiteralPath $InfPath -ErrorAction SilentlyContinue | Where-Object { $_.Provider.Name -eq 'FileSystem' })
}
if ($resolvedInf.Count -ne 1) {
    throw "INF path '$InfPath' matches $($resolvedInf.Count) files. It must match exactly one. Nothing was changed."
}
$infFile = $resolvedInf[0].ProviderPath
if (-not (Test-Path -LiteralPath $infFile -PathType Leaf)) {
    throw "INF path '$InfPath' is not a file. Nothing was changed."
}

# A .NET exception does not stop a script under every error preference, so I/O errors are rethrown.
try {
    $fileBytes = [System.IO.File]::ReadAllBytes($infFile)
}
catch {
    throw "Could not read INF file ${infFile}: $(Get-ExceptionText $_) Nothing was changed."
}

# Hold the file as Latin-1 text, which maps each byte to one character and back unchanged, so every
# line this script does not add keeps its exact bytes. A UTF-16 or UTF-32 file is decoded as itself
# and its BOM restored. A UTF-8 BOM is kept aside. Check four-byte BOMs before UTF-16 (DEF-323).
$prefix = [BitConverter]::ToString($fileBytes, 0, [Math]::Min(4, $fileBytes.Length))
$codePage = switch -Wildcard ($prefix) {
    'FF-FE-00-00' { 12000; break }
    '00-00-FE-FF' { 12001; break }
    'EF-BB-BF*'   { 65001; break }
    'FF-FE*'      { 1200; break }
    'FE-FF*'      { 1201; break }
}
$carrier = [System.Text.Encoding]::GetEncoding(28591)
$preamble = [byte[]]@()
if ($codePage -eq 65001) {
    $preamble = [byte[]](0xEF, 0xBB, 0xBF)
}
elseif ($codePage) {
    $carrier = [System.Text.Encoding]::GetEncoding($codePage, [System.Text.EncoderFallback]::ExceptionFallback, [System.Text.DecoderFallback]::ExceptionFallback)
    $preamble = $carrier.GetPreamble()
}
# Single-byte and UTF-8 INF text never holds a NUL byte. One means UTF-16 or UTF-32 without a
# BOM, which would be read as Latin-1 and have single-byte lines spliced into it.
if ((-not $codePage -or $codePage -eq 65001) -and [System.Array]::IndexOf($fileBytes, [byte]0) -ge 0) {
    throw "INF file ${infFile} holds NUL bytes: it looks like UTF-16 or UTF-32 without a byte order mark. Nothing was changed."
}
try {
    $body = $carrier.GetString($fileBytes, $preamble.Length, $fileBytes.Length - $preamble.Length)
}
catch {
    throw "INF file ${infFile} is not valid $($carrier.WebName). Nothing was changed."
}

# Split into lines, keeping each line's own ending. A final empty piece with no ending is not a line.
$lines = New-Object System.Collections.ArrayList
$position = 0
foreach ($match in [regex]::Matches($body, "\r\n|\n|\r")) {
    [void]$lines.Add([PSCustomObject]@{ Text = $body.Substring($position, $match.Index - $position); Ending = $match.Value })
    $position = $match.Index + $match.Length
}
if ($position -lt $body.Length) {
    [void]$lines.Add([PSCustomObject]@{ Text = $body.Substring($position); Ending = '' })
}

# Added lines use the file's first line ending, or CRLF for a file with none.
$firstEnding = [regex]::Match($body, "\r\n|\n|\r")
$newLine = if ($firstEnding.Success) { $firstEnding.Value } else { "`r`n" }

# Patterns use [ \t], not \s: in the Latin-1 text \s would also match bytes 85 and A0, which are
# other characters in Windows-1252. Everything matched here is ASCII, so this is exact.
# A header is the name up to the first ]. Text after it, such as "; site A", does not stop the
# line being a header, as in SetDefaultCountryCode.ps1.
$headerPattern = '^[ \t]*\[([^\]]*)\]'
$sectionStart = -1
$sectionEnd = $lines.Count - 1
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i].Text -match $headerPattern) {
        if ($sectionStart -lt 0) {
            $sectionName = $matches[1].Trim([char[]]" `t")
            if ([string]::Equals($sectionName, $infSection, [StringComparison]::OrdinalIgnoreCase)) { $sectionStart = $i }
        }
        else {
            $sectionEnd = $i - 1
            break
        }
    }
}
if ($sectionStart -lt 0) {
    throw "Section [$infSection] was not found in $infFile. Nothing was changed."
}

$missing = @(foreach ($setting in $infSettings) {
    $keyPattern = '^[ \t]*' + [regex]::Escape($setting.Key) + '[ \t]*='
    $found = $false
    for ($i = $sectionStart + 1; $i -le $sectionEnd; $i++) {
        if ($lines[$i].Text -match $keyPattern) { $found = $true; break }
    }
    if ($found) { Write-Host "[$infSection] $($setting.Key) is already set, left unchanged." }
    else { $setting }
})

# --- 1. INF settings -----------------------------------------------------------------------------
# Written first, so a refused INF write leaves no property file behind.

$infUpdated = $false
if ($missing.Count -eq 0) {
    Write-Host "All $($infSettings.Count) settings are already in [$infSection] of $infFile. The INF was not written."
}
else {
    # Comment lines directly above the next section's header label that header, so new keys go
    # before them. A comment with a blank line after it stays part of this section.
    $lastLine = $sectionEnd
    if ($sectionEnd -lt $lines.Count - 1) {
        while ($lastLine -gt $sectionStart -and $lines[$lastLine].Text -match '^[ \t]*;') { $lastLine-- }
    }
    # Add after the last non-blank line, so a blank line before the next header stays put.
    $insertAt = $sectionStart + 1
    for ($i = $lastLine; $i -gt $sectionStart; $i--) {
        if ($lines[$i].Text -notmatch '^[ \t]*$') { $insertAt = $i + 1; break }
    }
    # The line before the new ones gains a line ending if it had none (the end of the file).
    if ($lines[$insertAt - 1].Ending -eq '') { $lines[$insertAt - 1].Ending = $newLine }
    $lastInsertedEnding = $newLine
    if ($newLine -eq "`r" -and $insertAt -lt $lines.Count -and
        $lines[$insertAt].Text -eq '' -and $lines[$insertAt].Ending -eq "`n") {
        # Keep the existing LF blank line from merging with the inserted CR.
        $lastInsertedEnding = "`r`n"
    }
    foreach ($setting in $missing) {
        $lines.Insert($insertAt, [PSCustomObject]@{ Text = "$($setting.Key)=$($setting.Value)"; Ending = $newLine })
        $insertAt++
    }
    $lines[$insertAt - 1].Ending = $lastInsertedEnding

    $builder = New-Object System.Text.StringBuilder
    foreach ($line in $lines) {
        [void]$builder.Append($line.Text).Append($line.Ending)
    }
    $outputBytes = [byte[]]($preamble + $carrier.GetBytes($builder.ToString()))

    $keyList = ($missing | ForEach-Object { $_.Key }) -join ', '
    if ($PSCmdlet.ShouldProcess($infFile, "Add to [$infSection]: $keyList")) {
        # Never write the live INF in place: a write that failed partway would truncate it.
        # Write-InfFileSafely stages the content next to it and swaps it in, or stops with an error
        # that says whether the INF is unchanged (DEF-323).
        # The new content is built from the first read. If another step wrote the INF since then,
        # for example while a -Confirm prompt was open, replacing it would undo that change.
        # -ExpectedBytes makes Write-InfFileSafely check the INF still holds that first read just
        # before each replace attempt, and stop without writing if it does not. Only the moment
        # between that check and the replace is unguarded; this is accepted risk (PR #66).
        Write-InfFileSafely -Path $infFile -Bytes $outputBytes -ExpectedBytes $fileBytes
        $infUpdated = $true
        Write-Host "Added to [$infSection] of ${infFile}: $keyList"
    }
    elseif (-not $WhatIfPreference) {
        # Declined at a -Confirm prompt. Each step needs the one before it, so stop here rather
        # than offer the property without its settings. -WhatIf still previews every step.
        Write-Host "The INF update was declined. Stopped before creating the property files."
        return
    }
}

# --- 2. Property definition, 3. optional property ------------------------------------------------

try {
    $xmlResult = New-FileIfMissing -Path (Join-Path $PropertiesPath "$propertyName.xml") -Bytes $xmlBytes
    if ($xmlResult -eq 'Declined' -and -not $WhatIfPreference) {
        Write-Host "Creating the property definition was declined. Stopped before creating $propertyName.txt."
        return
    }
    [void](New-FileIfMissing -Path (Join-Path $OptionalPropertiesPath "$propertyName.txt") -Bytes $txtBytes)
}
catch {
    $infState = if ($infUpdated) { "The settings were already added to [$infSection] of $infFile." } else { "This run did not change the INF." }
    throw "$(Get-ExceptionText $_) $infState Run the runbook again to finish: it adds only what is missing."
}
