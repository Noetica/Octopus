<#
.SYNOPSIS
    Registers a deployed API package as a Synthesys service: adds its line to [System Services] in
    synthesys.inf, reloads the Control Program's service list and starts the service.

.DESCRIPTION
    The registration step of the API deploy template, run by every service deployed that way. It
    adds Start<Package>.bat,<Package>,<Package>,30 to [System Services] unless a line holding that
    text is already there, asks the Control Program to reload its service list, confirms the
    Control Program now lists an entry for Start<Package>.bat, then starts the service by name.

    The INF is changed the same way as Write-OctopusVariablesToInf.ps1 changes it (DEF-323): it is
    read as bytes, the one line is inserted after the section's last non-blank line with that line's
    own ending, every other line keeps its exact bytes and its own line ending, a byte order mark is
    kept, and the file is replaced through a staged copy (Write-InfFileSafely), never written in
    place. Earlier versions read the INF as text and wrote the whole of it back as ASCII, which
    turned every non-ASCII byte anywhere in the file into a question mark.

    The step fails, and Octopus shows the reason, when:
      - [System Services] is not in the INF, or its header has text after it. The header is
        recognised on a line of its own, in any case, with spaces or tabs around it: the same rule
        as the RemoveLegacyCallLogger runbook applies before it retires a legacy service.
      - the INF cannot be written (read-only, hard-linked, or changed by another process after it
        was read). Nothing is reloaded or started.
      - the Control Program has not taken an earlier request, does not take the reload, or does not
        list the new entry after it, within -ReloadTimeoutSeconds. The INF is already updated then:
        the message says so, and what to check.
    Earlier versions printed a warning in each of those cases and went on to reload and start, so
    a deploy could finish green with no service registered.

    A line that already holds the service text, active or commented out, counts as present and is
    not added again, as before. After a rollback that commented the line out, remove that comment
    before deploying again.

.PARAMETER InfPath
    The INF to update, taken literally. Defaults to the Octopus variable Synthesys.Inf.

.PARAMETER PackageName
    The service name, used for the batch file, the service name and its description. Defaults to
    the Octopus variable Octopus.Action[Deploy latest package].Package.PackageId.

.PARAMETER ServicesManagerPath
    The registry key the Control Program lists its services in. Defaults to the live key; the tests
    point it at a key under HKCU.

.PARAMETER ControlPanelPath
    The registry key the Control Program takes requests from. Defaults to the live key.

.PARAMETER ReloadTimeoutSeconds
    How long to wait for an earlier request to clear, and then for the Control Program to list the
    new entry after the reload. Defaults to 30.

.EXAMPLE
    .\add-api-to-synthesys-inf.ps1
    As an Octopus step: the INF path and package name come from the deployment's variables.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$InfPath,

    [Parameter(Mandatory = $false)]
    [string]$PackageName,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$ServicesManagerPath = 'HKLM:\SOFTWARE\Noetica\Synthesys\Services\ServicesManager',

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$ControlPanelPath = 'HKLM:\SOFTWARE\Noetica\Synthesys\Services\ControlPanel',

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 600)]
    [int]$ReloadTimeoutSeconds = 30
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot\utils\control-service.ps1"
# control-service.ps1 keeps the Control Program's registry keys in the calling script's scope.
$script:serviceManager = $ServicesManagerPath
$script:controlPanel = $ControlPanelPath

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

function Get-ExceptionText($ErrorRecord) {
    $e = $ErrorRecord.Exception
    if ($e -is [System.Management.Automation.MethodInvocationException] -and $e.InnerException) { $e = $e.InnerException }
    return $e.Message
}

function Get-ServiceEntries([string]$Path) {
    # The Control Program keeps one registry value per service, named by the service's id, holding
    # Name,Description,Executable,Priority,Running. A description may hold commas, so the executable
    # is the third field from the end. A key that does not exist lists nothing. Read through the
    # registry provider, as control-service.ps1 reads it, so both see the same entries.
    $entries = @()
    if (-not (Test-Path -LiteralPath $Path)) { return $entries }
    $item = Get-ItemProperty -LiteralPath $Path
    foreach ($property in $item.PSObject.Properties) {
        if ($property.Name -in @('PSPath', 'PSParentPath', 'PSChildName', 'PSDrive', 'PSProvider')) { continue }
        $fields = ([string]$property.Value).Split(',')
        if ($fields.Count -lt 5) { continue }
        $entries += [PSCustomObject]@{
            Id         = $property.Name
            Name       = $fields[0].Trim()
            Executable = $fields[$fields.Count - 3].Trim()
            Status     = $fields[$fields.Count - 1].Trim()
        }
    }
    return $entries
}

function Test-RequestPending([string]$Path) {
    return ($null -ne (Get-ItemProperty -LiteralPath $Path -Name 'Request' -ErrorAction SilentlyContinue))
}

# --- Inputs ------------------------------------------------------------------------------------------

if ([string]::IsNullOrWhiteSpace($InfPath) -and $null -ne $OctopusParameters) { $InfPath = $OctopusParameters['Synthesys.Inf'] }
if ([string]::IsNullOrWhiteSpace($PackageName) -and $null -ne $OctopusParameters) { $PackageName = $OctopusParameters['Octopus.Action[Deploy latest package].Package.PackageId'] }
if ([string]::IsNullOrWhiteSpace($InfPath)) {
    throw 'The INF path is not set. Pass -InfPath or set the Octopus variable Synthesys.Inf. Nothing was changed.'
}
if ([string]::IsNullOrWhiteSpace($PackageName)) {
    throw 'The package name is not set. Pass -PackageName or deploy through a step named "Deploy latest package". Nothing was changed.'
}
# The name becomes three fields of a comma-separated INF line and a service name the Control
# Program matches by text, so it must be plain printable ASCII with no comma, space or wildcard.
if ($PackageName -match '[^\x21-\x7E]|[,*?\[\]]') {
    throw "Package name '$PackageName' holds a character the service line cannot carry (space, comma, wildcard or non-ASCII). Nothing was changed."
}

Write-Host "## Configuration file: '$InfPath'"
if (-not (Test-Path -LiteralPath $InfPath -PathType Leaf)) {
    throw "INF file not found: $InfPath. Nothing was changed."
}
$InfPath = Convert-Path -LiteralPath $InfPath

$sectionName = 'System Services'
$newExecutable = "Start$PackageName.bat"
$newServiceLine = "$newExecutable,$PackageName,$PackageName,30"

# --- Read the INF ------------------------------------------------------------------------------------

try {
    $fileBytes = [System.IO.File]::ReadAllBytes($InfPath)
}
catch {
    throw "Could not read INF file ${InfPath}: $(Get-ExceptionText $_) Nothing was changed."
}

# Hold the file as Latin-1 text, which maps each byte to one character and back unchanged, so every
# line this script does not touch keeps its exact bytes. A UTF-16 or UTF-32 file is decoded as itself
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
    throw "INF file ${InfPath} holds NUL bytes: it looks like UTF-16 or UTF-32 without a byte order mark. Nothing was changed."
}
try {
    $body = $carrier.GetString($fileBytes, $preamble.Length, $fileBytes.Length - $preamble.Length)
}
catch {
    throw "INF file ${InfPath} is not valid $($carrier.WebName). Nothing was changed."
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

# --- Find the section ---------------------------------------------------------------------------------

# Patterns use [ \t], not \s: in the Latin-1 text \s would also match bytes 85 and A0, which are
# other characters in Windows-1252. A header is the name up to the first ]; text after it, such as
# "; site A", does not stop the line being a header, but the service section itself must be on a
# line of its own (the same rule as RemoveLegacyCallLogger.ps1).
$headerPattern = '^[ \t]*\[([^\]]*)\]'
$exactHeaderPattern = '^[ \t]*\[' + [regex]::Escape($sectionName) + '\][ \t]*$'

Write-Host "## Finding [$sectionName] section..."
$start = -1
$end = $lines.Count - 1
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i].Text -match $headerPattern) {
        if ($start -lt 0) {
            if ([string]::Equals($matches[1].Trim([char[]]" `t"), $sectionName, [StringComparison]::OrdinalIgnoreCase)) { $start = $i }
        }
        else {
            $end = $i - 1
            break
        }
    }
}
if ($start -lt 0) {
    throw "Section [$sectionName] was not found in $InfPath, so $PackageName cannot be registered. Add the section, then deploy again. Nothing was changed."
}
if ($lines[$start].Text -notmatch $exactHeaderPattern) {
    throw "The [$sectionName] header in $InfPath has text after it ('$($lines[$start].Text.Trim())'), so $PackageName cannot be registered. Put the header on a line of its own, then deploy again. Nothing was changed."
}

# --- Add the line --------------------------------------------------------------------------------------

$present = $false
$presentAsComment = $false
for ($i = $start + 1; $i -le $end; $i++) {
    if ($lines[$i].Text.IndexOf($newServiceLine, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
        $present = $true
        $presentAsComment = ($lines[$i].Text -match '^[ \t]*;')
        break
    }
}

if ($presentAsComment) {
    Write-Host "[!] Entry already exists as a comment (skipped): $newServiceLine"
}
elseif ($present) {
    Write-Host "[!] Entry already exists (skipped): $newServiceLine"
}
else {
    # After the section's last non-blank line (a comment counts), or the header when it has none.
    $after = $start
    for ($i = $end; $i -gt $start; $i--) {
        if ($lines[$i].Text -notmatch '^[ \t]*$') { $after = $i; break }
    }
    # The new line takes the ending of the line before it. A last line with no ending gets one, the
    # nearest ending above it, or CRLF in a one-line file.
    $ending = $lines[$after].Ending
    if ($ending -eq '') {
        $ending = "`r`n"
        for ($i = $after - 1; $i -ge 0; $i--) {
            if ($lines[$i].Ending -ne '') { $ending = $lines[$i].Ending; break }
        }
        $lines[$after].Ending = $ending
    }
    Write-Host '## Appending new service entry...'
    Write-Host "Adding: $newServiceLine"
    $lines.Insert($after + 1, [PSCustomObject]@{ Text = $newServiceLine; Ending = $ending })

    $builder = New-Object System.Text.StringBuilder
    foreach ($line in $lines) { [void]$builder.Append($line.Text).Append($line.Ending) }
    $outputBytes = [byte[]]($preamble + $carrier.GetBytes($builder.ToString()))

    Write-Host '## Saving...'
    Write-InfFileSafely -Path $InfPath -Bytes $outputBytes -ExpectedBytes $fileBytes
    Write-Host "Saved changes to $InfPath"
}

# --- Reload the service list and start the service -------------------------------------------------------

$infState = "The INF now holds the $PackageName line."
if ($presentAsComment) {
    $infState = "The INF holds the $PackageName line only as a comment, which counts as present and is not added again: remove the ';' from that line, then reload the services and start $PackageName."
}
elseif ($present) {
    $infState = "The INF already holds the $PackageName line."
}
$deadline = (Get-Date).AddSeconds($ReloadTimeoutSeconds)

# Update-ServiceConfig writes the Request value without -Force, so an earlier request the Control
# Program has not taken yet must clear first.
while ((Test-RequestPending $ControlPanelPath) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
if (Test-RequestPending $ControlPanelPath) {
    throw "The Control Program has not taken an earlier request within $ReloadTimeoutSeconds seconds, so the service list was not reloaded. $infState Check that the Control Program is running, reload the services by hand, and start $PackageName."
}

Write-Host '## Reloading the service list...'
Update-ServiceConfig

$deadline = (Get-Date).AddSeconds($ReloadTimeoutSeconds)
$listed = @()
while ($true) {
    if (-not (Test-RequestPending $ControlPanelPath)) {
        $listed = @(Get-ServiceEntries $ServicesManagerPath | Where-Object { [string]::Equals($_.Executable, $newExecutable, [StringComparison]::OrdinalIgnoreCase) })
        if ($listed.Count -gt 0) { break }
    }
    if ((Get-Date) -ge $deadline) {
        $names = @(Get-ServiceEntries $ServicesManagerPath | ForEach-Object { $_.Name }) -join ', '
        throw "The Control Program has not taken the reload or does not list $newExecutable within $ReloadTimeoutSeconds seconds of the reload (it lists: $names). $infState Check that the Control Program is running and read the INF, reload the services by hand, and start $PackageName."
    }
    Start-Sleep -Milliseconds 500
}
Write-Host "## The Control Program lists $newExecutable ($($listed[0].Name), $($listed[0].Status))."

Write-Host "## Starting $PackageName..."
Start-Service -targets $PackageName
