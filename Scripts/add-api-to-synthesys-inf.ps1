<#
.SYNOPSIS
    Registers a deployed API package as a Synthesys service: adds its line to [System Services] in
    synthesys.inf, has the Control Program reload its service list and starts the service.

.DESCRIPTION
    The registration step of the API deploy template, run by every service deployed that way. It
    adds Start<Package>.bat,<Package>,<Package>,30 to [System Services] unless an active line for
    Start<Package>.bat is already there, asks the Control Program to reload its service list, waits
    until the reload has finished and the Control Program lists exactly one entry for
    Start<Package>.bat, then starts that entry by its id and waits until it reads Running and stays so.

    The INF is changed the same way as Write-OctopusVariablesToInf.ps1 changes it (DEF-323): it is
    read as bytes, the one line is inserted after the section's last non-blank line with that line's
    own ending, every other line keeps its exact bytes and its own line ending, a byte order mark is
    kept, and the file is replaced through a staged copy (Write-InfFileSafely), never written in
    place. Earlier versions read the INF as text and wrote the whole of it back as ASCII, which
    turned every non-ASCII byte anywhere in the file into a question mark.

    The section is found the way the Control Program finds it (ServiceManager.cpp,
    LookupServiceSection): the first line that starts with [System Services] at column one, in that
    case; text after the closing bracket is allowed, an indented or differently cased header is not
    that section. It ends at the next line that, trimmed, starts with [ and holds ]. Service lines
    are read as the Control Program reads them: trimmed, blank and ; lines skipped, fields split on
    commas and trimmed, the first field the executable.

    The Control Program takes a request by deleting the Request value and then acting on it, and
    writes the time of day to the TOD value after every request check. So after the reload request
    is taken, this script waits until TOD changes before it trusts the service list, which means the
    refresh has finished and a stale entry from before the reload is gone.

    The step fails, and Octopus shows the reason, when:
      - the Control Program writes no TOD heartbeat (see above): without it a finished reload cannot
        be told from a stale list, so nothing is changed.
      - the INF is UTF-16 or UTF-32, holds a bare carriage return as a line ending, holds a line
        longer than 1,023 bytes, or holds a Ctrl-Z byte before the end of [System Services]: the
        Control Program reads the file as single-byte text in text mode, line by line up to each line
        feed, at most 1,023 bytes at a time, and no further than the first Ctrl-Z, so it would not
        read the file as this script does. Nothing is changed.
      - the INF has no [System Services] header the Control Program would read.
      - the service line is in the INF only as a comment (the state after a rollback). Remove the
        ';' first; the line is not added again beside it and nothing is reloaded or started.
      - the INF cannot be written (read-only, hard-linked, or changed by another process after it
        was read). Nothing is reloaded or started.
      - the Control Program has not taken an earlier request or the reload within
        -ReloadTimeoutSeconds, or after the reload lists no entry, or more than one, for
        Start<Package>.bat, or lists another entry with the same service name (it reports Running
        by window title, so a legacy entry of the same name would stand in for the new one). The INF
        is already updated then: the message says so, and what to check.
      - the entry still reads Starting or Stopping after -StartTimeoutSeconds, or does not read
        Running within -StartTimeoutSeconds of the start request. An entry that reads Starting is
        left to finish and never started over, because the Control Program stops a service before
        it starts it; the start request goes only to an entry that reads Stopped.
      - the entry stops reading Running within -SettleSeconds of first reading it, whoever started it,
        or the Control Program writes no new TOD to confirm it is still running (ENG-1268).
    Earlier versions printed a warning in most of those cases and went on to reload and start, so a
    deploy could finish green with no service registered, and started by name through a resolver
    that matched the name anywhere in any entry.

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
    How long to wait for an earlier request to clear and the reload to be taken, and then again for
    the reload to finish and the new entry to be listed. Defaults to 30.

.PARAMETER StartTimeoutSeconds
    How long to wait for the start request to be taken and the entry to read Running. Defaults to
    120; the Control Program reports Starting for up to 180 seconds after a start.

.PARAMETER SettleSeconds
    How long the entry must keep reading Running before the step succeeds. Defaults
    to 10. Allow another 6 seconds for the last status refresh. The interval starts again if the
    Control Program stops writing TOD for more than 3 seconds. 0 takes a single reading.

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
    [int]$ReloadTimeoutSeconds = 30,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 900)]
    [int]$StartTimeoutSeconds = 120,

    [Parameter(Mandatory = $false)]
    [ValidateRange(0, 300)]
    [int]$SettleSeconds = 10
)

$ErrorActionPreference = 'Stop'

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

# --- Control Program helpers (as in RemoveLegacyCallLogger.ps1) ------------------------------------------

function Open-ControlProgramKey([string]$Path, [bool]$Writable = $false) {
    # The Control Program opens its HKLM keys with KEY_WOW64_64KEY even when the caller is 32-bit.
    $hive = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try { return $hive.OpenSubKey($Path.Substring('HKLM:\'.Length), $Writable) }
    finally { $hive.Dispose() }
}

function Get-ControlProgramValues([string]$Path) {
    # Every value of a Control Program key, by name. A key that does not exist has none.
    $values = [ordered]@{}
    if ($Path -like 'HKLM:\*') {
        $key = Open-ControlProgramKey $Path
        if ($null -eq $key) { return $values }
        try {
            foreach ($name in $key.GetValueNames()) { $values[$name] = $key.GetValue($name) }
        }
        finally { $key.Dispose() }
    }
    else {
        if (-not (Test-Path -LiteralPath $Path)) { return $values }
        $item = Get-ItemProperty -LiteralPath $Path
        foreach ($property in $item.PSObject.Properties) {
            if ($property.Name -notin @('PSPath', 'PSParentPath', 'PSChildName', 'PSDrive', 'PSProvider')) {
                $values[$property.Name] = $property.Value
            }
        }
    }
    return $values
}

function Get-ServiceEntries([string]$Path) {
    # The Control Program keeps one registry value per service, named by the service's id, holding
    # Name,Description,Executable,Priority,Running. A description may hold commas, so the executable
    # is the third field from the end.
    $entries = @()
    foreach ($property in (Get-ControlProgramValues $Path).GetEnumerator()) {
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

function Get-EntriesByExecutable([string]$Path, [string]$Executable) {
    return @(Get-ServiceEntries $Path | Where-Object { [string]::Equals($_.Executable, $Executable, [StringComparison]::OrdinalIgnoreCase) })
}

function Get-ControlProgramValue([string]$Path, [string]$Name) {
    $values = Get-ControlProgramValues $Path
    if ($values.Contains($Name)) { return [string]$values[$Name] }
    return $null
}

function Test-RequestPending([string]$Path) {
    return ($null -ne (Get-ControlProgramValue $Path 'Request'))
}

function Send-ControlRequest([string]$Path, [string]$Request, [int]$TimeoutSeconds) {
    # Writes a request for the Control Program once any earlier one has been taken, then waits until
    # the Control Program deletes it, which is how it signals that it took the request. Each wait
    # gets the full timeout: an earlier request that takes most of it must not leave the new one
    # with the remainder. $true when it was taken in time.
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Test-RequestPending $Path) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
    if (Test-RequestPending $Path) { return $false }
    if ($Path -like 'HKLM:\*') {
        $key = Open-ControlProgramKey $Path $true
        if ($null -eq $key) { throw "Control Program registry key '$Path' does not exist." }
        try { $key.SetValue('Request', $Request, [Microsoft.Win32.RegistryValueKind]::String) }
        finally { $key.Dispose() }
    }
    else {
        New-ItemProperty -LiteralPath $Path -Name 'Request' -Value $Request -PropertyType String -Force | Out-Null
    }
    Write-Host "Request sent to the Control Program: $Request"
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-RequestPending $Path)) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Send-ControlRequestIfIdle([string]$Path, [string]$Request) {
    # Writes a request only if no request is waiting at that moment, and does not wait for it to be
    # taken. $false when one was waiting: the caller then lets it through and decides again, since
    # that request may change the very state the decision was made on.
    if ($Path -like 'HKLM:\*') {
        $key = Open-ControlProgramKey $Path $true
        if ($null -eq $key) { throw "Control Program registry key '$Path' does not exist." }
        try {
            if ($null -ne $key.GetValue('Request')) { return $false }
            $key.SetValue('Request', $Request, [Microsoft.Win32.RegistryValueKind]::String)
        }
        finally { $key.Dispose() }
    }
    else {
        if (Test-RequestPending $Path) { return $false }
        New-ItemProperty -LiteralPath $Path -Name 'Request' -Value $Request -PropertyType String -Force | Out-Null
    }
    Write-Host "Request sent to the Control Program: $Request"
    return $true
}

$script:HeartbeatClock = [System.Diagnostics.Stopwatch]::StartNew()

function Wait-ForNextHeartbeat([string]$Path, [double]$Seconds) {
    # The Control Program writes TOD (the time of day, to the second) after each request check, and
    # it checks once a second, so TOD changing after a request was taken means the work the request
    # started has finished. $true when it changed within $Seconds. The caller has checked that
    # TOD is written at all. $script:Heartbeat holds when the read that saw the change began (ReadAt) and
    # ended (SeenBy), and when the read before it began (NotBefore: TOD had not changed yet), in seconds on
    # $script:HeartbeatClock.
    $notBefore = $script:HeartbeatClock.Elapsed.TotalSeconds
    $before = Get-ControlProgramValue $Path 'TOD'
    if ($null -eq $before) { return $false }
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($timer.Elapsed.TotalSeconds -lt $Seconds) {
        Start-Sleep -Milliseconds 250
        $readAt = $script:HeartbeatClock.Elapsed.TotalSeconds
        $now = Get-ControlProgramValue $Path 'TOD'
        $seenBy = $script:HeartbeatClock.Elapsed.TotalSeconds
        if ($now -ne $before) {
            $script:Heartbeat = @{ NotBefore = $notBefore; ReadAt = $readAt; SeenBy = $seenBy }
            return $true
        }
        $notBefore = $readAt
    }
    return $false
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
# The name becomes three fields of a comma-separated INF line and the window title the Control
# Program finds the service by, so it must be plain printable ASCII with no comma, space or wildcard.
if ($PackageName -match '[^\x21-\x7E]|[,*?\[\]]') {
    throw "Package name '$PackageName' holds a character the service line cannot carry (space, comma, wildcard or non-ASCII). Nothing was changed."
}

Write-Host "## Configuration file: '$InfPath'"
if (-not (Test-Path -LiteralPath $InfPath -PathType Leaf)) {
    throw "INF file not found: $InfPath. Nothing was changed."
}
$InfPath = Convert-Path -LiteralPath $InfPath

# The reload can only be waited for through the Control Program's TOD heartbeat. Without it there
# is no way to tell a finished refresh from a stale list, so stop before anything is changed.
if ($null -eq (Get-ControlProgramValue $ControlPanelPath 'TOD')) {
    throw "The Control Program writes no TOD value under $ControlPanelPath, so this script cannot tell when a reload has finished and will not register $PackageName blind. Check that the Control Program is running (it writes TOD once a second); if it is a build that does not, register the service by hand. Nothing was changed."
}

$sectionHeader = '[System Services]'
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
# The Control Program (ServiceManager::LoadInfFile) skips a BOM and then reads the file with a
# narrow fgets, so a UTF-16 or UTF-32 INF is not one it can read the section from. Registering
# into one would change the file and reload for nothing.
if ($codePage -and $codePage -ne 65001) {
    throw "INF file ${InfPath} is UTF-16 or UTF-32 (byte order mark $prefix). The Control Program reads synthesys.inf as single-byte text and cannot read a service section from it, so $PackageName cannot be registered. Save the file as ANSI or UTF-8, then deploy again. Nothing was changed."
}
$carrier = [System.Text.Encoding]::GetEncoding(28591)
$preamble = [byte[]]@()
if ($codePage -eq 65001) {
    $preamble = [byte[]](0xEF, 0xBB, 0xBF)
}
# Single-byte and UTF-8 INF text never holds a NUL byte. One means UTF-16 or UTF-32 without a
# BOM, which the Control Program cannot read either.
if ([System.Array]::IndexOf($fileBytes, [byte]0) -ge 0) {
    throw "INF file ${InfPath} holds NUL bytes: it looks like UTF-16 or UTF-32 without a byte order mark, which the Control Program cannot read. Nothing was changed."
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
# fgets ends a line at LF only, so to the Control Program a bare CR is part of the line before it:
# a header after one is not at column one and is not read. Refuse rather than register into it.
# fgets also reads at most 1,023 characters at a time (ServiceManager::LoadInfFile), so a longer
# line reaches the Control Program as several lines, and a header or service line could be read
# where this script sees none. Refuse that too, before anything is written.
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i].Ending -eq "`r") {
        throw "INF file ${InfPath} holds a bare carriage return as a line ending. The Control Program reads lines up to a line feed only, so a header after it is not read, and $PackageName cannot be registered safely. Convert the file's line endings to CRLF, then deploy again. Nothing was changed."
    }
    if ($lines[$i].Text.Length -gt 1023) {
        throw "Line $($i + 1) of INF file ${InfPath} is $($lines[$i].Text.Length) bytes long. The Control Program reads at most 1,023 bytes of a line at a time and treats each part as a line of its own, so it would not read the file as this script does, and $PackageName cannot be registered safely. Shorten that line, then deploy again. Nothing was changed."
    }
}

# --- Find the section, as the Control Program finds it ---------------------------------------------------

# Trim() here removes what CString::Trim removes (space, tab, vertical tab, form feed, CR and LF)
# and nothing else: in the Latin-1 text .NET's own whitespace set would also take bytes 85 and A0,
# which are other characters in Windows-1252.
$trimChars = [char[]]" `t`v`f`r`n"

Write-Host "## Finding $sectionHeader section..."
$start = -1
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i].Text.StartsWith($sectionHeader, [StringComparison]::Ordinal)) { $start = $i; break }
}
if ($start -lt 0) {
    throw "No line of $InfPath starts with $sectionHeader at column one, in that case, which is the only way the Control Program reads the section, so $PackageName cannot be registered. Add the section, then deploy again. Nothing was changed."
}
$end = $lines.Count - 1
for ($i = $start + 1; $i -lt $lines.Count; $i++) {
    $trimmed = $lines[$i].Text.Trim($trimChars)
    if ($trimmed.Length -gt 0 -and $trimmed[0] -eq '[' -and $trimmed.IndexOf(']') -gt 0) { $end = $i - 1; break }
}
# The Control Program opens the INF in text mode (fopen "rt"), so the first Ctrl-Z (0x1A) ends the
# file for it. A line at or after one is never read, so the section must end before any Ctrl-Z.
$ctrlZ = $body.IndexOf([char]0x1A)
if ($ctrlZ -ge 0) {
    $sectionEnd = 0
    for ($i = 0; $i -le $end; $i++) { $sectionEnd += $lines[$i].Text.Length + $lines[$i].Ending.Length }
    if ($ctrlZ -lt $sectionEnd) {
        throw "INF file ${InfPath} holds a Ctrl-Z byte (0x1A) before the end of $sectionHeader. The Control Program reads the file in text mode and stops at that byte, so a service line after it is never read, and $PackageName cannot be registered. Remove the byte, then deploy again. Nothing was changed."
    }
}

# --- Add the line --------------------------------------------------------------------------------------

# A line whose first field is the executable is this service, whatever its other fields. Behind a
# ';' it is the state after a rollback: adding the line beside it would leave two lines to keep
# straight, so the operator removes the ';' first. Both are judged by the same rule.
function Test-ServiceLine([string]$Line) {
    return [string]::Equals($Line.Split(',')[0].Trim($trimChars), $newExecutable, [StringComparison]::OrdinalIgnoreCase)
}
$present = $false
$presentAsComment = $false
for ($i = $start + 1; $i -le $end; $i++) {
    $trimmed = $lines[$i].Text.Trim($trimChars)
    if ($trimmed.Length -eq 0) { continue }
    if ($trimmed[0] -eq ';') {
        if (Test-ServiceLine ($trimmed.TrimStart([char[]]';').Trim($trimChars))) { $presentAsComment = $true }
        continue
    }
    if (Test-ServiceLine $trimmed) { $present = $true; break }
}

if ($present) {
    Write-Host "[!] Entry already exists (skipped): $newServiceLine"
}
elseif ($presentAsComment) {
    throw "$InfPath holds the $PackageName line in $sectionHeader only as a comment, so the Control Program does not read it and it is not added again beside the comment. Remove the ';' from that line (the state after a rollback), then deploy again. Nothing was changed."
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

# --- Reload the service list -------------------------------------------------------------------------------

$infState = "The INF holds the $PackageName line."
$byHand = "Check that the Control Program is running, reload the services by hand, and start $PackageName."

Write-Host '## Reloading the service list...'
if (-not (Send-ControlRequest $ControlPanelPath 'ReloadServices' $ReloadTimeoutSeconds)) {
    throw "The Control Program did not take the reload request within $ReloadTimeoutSeconds seconds (an earlier request may still be waiting). $infState $byHand"
}
# The request is deleted before the refresh runs, so an entry listed now may be about to go.
$deadline = (Get-Date).AddSeconds($ReloadTimeoutSeconds)
if (-not (Wait-ForNextHeartbeat $ControlPanelPath $ReloadTimeoutSeconds)) {
    throw "The Control Program took the reload request but wrote no further TOD heartbeat within $ReloadTimeoutSeconds seconds, so whether the reload finished is unknown. $infState $byHand"
}
$listed = @()
while ($true) {
    $listed = @(Get-EntriesByExecutable $ServicesManagerPath $newExecutable)
    if ($listed.Count -gt 0 -or (Get-Date) -ge $deadline) { break }
    Start-Sleep -Milliseconds 500
}
if ($listed.Count -eq 0) {
    $names = @(Get-ServiceEntries $ServicesManagerPath | ForEach-Object { $_.Name }) -join ', '
    throw "The Control Program does not list $newExecutable after the reload (it lists: $names). $infState Check that this machine is the primary server named in [System] Server, that the Control Program could parse the line, reload the services by hand, and start $PackageName."
}
if ($listed.Count -gt 1) {
    throw "The Control Program lists $($listed.Count) entries for $newExecutable ($(@($listed | ForEach-Object { "$($_.Id): $($_.Name), $($_.Status)" }) -join '; ')), so there is no single service to start. $infState Remove the duplicate from the INF or the service list, reload the services by hand, and start $PackageName."
}
$entry = $listed[0]
# The Control Program reports Running by finding a window with the service's name as its title
# (SynthesysService::IsRunning), so two entries with the same name cannot be told apart: a legacy
# CallLogger.exe still registered as CallLogger would make the new StartCallLogger.bat entry read
# Running before it ever started. Refuse until the other entry is retired.
$sameName = @(Get-ServiceEntries $ServicesManagerPath | Where-Object { $_.Id -ne $entry.Id -and [string]::Equals($_.Name, $entry.Name, [StringComparison]::OrdinalIgnoreCase) })
if ($sameName.Count -gt 0) {
    $others = @($sameName | ForEach-Object { "$($_.Executable) ($($_.Id), $($_.Status))" }) -join '; '
    throw "The Control Program lists another entry named '$($entry.Name)' besides $newExecutable`: $others. It reports Running by window title, so the two cannot be told apart and $PackageName would read Running while the other one runs. $infState Retire the other entry (for CallLogger.exe, the RemoveLegacyCallLogger runbook), reload the services, then deploy again."
}
Write-Host "## The Control Program lists $newExecutable as $($entry.Name) ($($entry.Id)), $($entry.Status)."

# --- Start the service by its id ---------------------------------------------------------------------------

function Get-EntryStatus([string]$Id) {
    $current = @(Get-ServiceEntries $ServicesManagerPath | Where-Object { $_.Id -eq $Id })
    if ($current.Count -eq 0) { return $null }
    return $current[0].Status
}

function Confirm-StaysRunning {
    # Every reading needs a new TOD first: if the Control Program hangs, the last status stays listed
    # but proves nothing.
    Write-Host "## $PackageName is Running. Checking it stays up for $SettleSeconds seconds..."
    # The status is refreshed every 3 seconds on its own timer, so after a hang TOD can move on before the
    # status does. A gap of more than 3 seconds between heartbeats therefore starts the check again, and
    # the 6 extra seconds cover one refresh plus a gap just short of that. A registry read can be slow, so
    # the gap runs from just before one heartbeat was read to just after the next, and the check only passes
    # on a heartbeat that was not there yet when an earlier read began after the time was up.
    $confirmationSeconds = if ($SettleSeconds -gt 0) { $SettleSeconds + 6 } else { 0 }
    $runningSince = $script:HeartbeatClock.Elapsed.TotalSeconds
    $lastBeatReadAt = $runningSince
    $giveUpAt = $runningSince + $confirmationSeconds + $StartTimeoutSeconds
    while ($true) {
        if (-not (Wait-ForNextHeartbeat $ControlPanelPath ($giveUpAt - $script:HeartbeatClock.Elapsed.TotalSeconds))) {
            throw "$PackageName read Running, but the Control Program's TOD heartbeat then stopped or kept stalling, so whether it stayed running is unknown. $infState Check that the Control Program and $PackageName are running."
        }
        $current = Get-EntryStatus $entry.Id
        if (-not [string]::Equals($current, 'Running', [StringComparison]::OrdinalIgnoreCase)) {
            throw "$PackageName started but did not stay running: it now reads '$current'. $infState Check the service's own log, then start it by hand in the Control Program."
        }
        if ($script:Heartbeat.SeenBy - $lastBeatReadAt -gt 3) { $runningSince = $script:Heartbeat.SeenBy }
        $lastBeatReadAt = $script:Heartbeat.ReadAt
        if ($script:Heartbeat.NotBefore - $runningSince -ge $confirmationSeconds) { break }
    }
    Write-Host "## $PackageName is Running."
}

# The Control Program's Start stops the process first (SynthesysService::Start calls Stop), so a
# start sent to an entry that reads Starting would kill a worker that is coming up normally, and one
# sent while it reads Stopping would race the stop. Wait for either to settle, and start only from
# Stopped. The start request is written only while no other request is waiting; if one is (a start
# of this very entry, say), it is let through first, and once it is taken and the next heartbeat
# shows it was acted on, the status is read again. So the decision to start is always made on the
# state after every request seen, and a queued start is never doubled.
$deadline = (Get-Date).AddSeconds($StartTimeoutSeconds)
$status = $entry.Status
while ($true) {
    while ($status -match '^(Starting|Stopping)$' -and (Get-Date) -lt $deadline) {
        Write-Host "## $PackageName reads $status. Waiting for it to settle..."
        Start-Sleep -Milliseconds 1000
        $status = Get-EntryStatus $entry.Id
        if ($null -eq $status) {
            throw "The Control Program no longer lists $PackageName ($($entry.Id)). $infState Reload the services by hand and start $PackageName."
        }
    }
    if ([string]::Equals($status, 'Running', [StringComparison]::OrdinalIgnoreCase)) {
        Write-Host "## $PackageName is already Running. Nothing to start."
        Confirm-StaysRunning
        return
    }
    if (-not [string]::Equals($status, 'Stopped', [StringComparison]::OrdinalIgnoreCase)) {
        throw "$PackageName still reads '$status' after $StartTimeoutSeconds seconds. It was not started again, because the Control Program stops a service before it starts it. Check the service's own log, then start it by hand in the Control Program if it has stopped."
    }
    Write-Host "## Starting $PackageName ($($entry.Id))..."
    if (Send-ControlRequestIfIdle $ControlPanelPath "Start:$($entry.Id)") { break }
    Write-Host '## Another request is waiting for the Control Program. Letting it through first...'
    while ((Test-RequestPending $ControlPanelPath) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
    if (Test-RequestPending $ControlPanelPath) {
        throw "The Control Program did not take an earlier request within $StartTimeoutSeconds seconds, so $PackageName was not started. $infState Check that the Control Program is running, then start $PackageName by hand."
    }
    if (-not (Wait-ForNextHeartbeat $ControlPanelPath ($deadline - (Get-Date)).TotalSeconds)) {
        throw "The Control Program took an earlier request but wrote no further TOD heartbeat within $StartTimeoutSeconds seconds, so $PackageName was not started. $infState Check that the Control Program is running, then start $PackageName by hand."
    }
    $status = Get-EntryStatus $entry.Id
    if ($null -eq $status) {
        throw "The Control Program no longer lists $PackageName ($($entry.Id)). $infState Reload the services by hand and start $PackageName."
    }
}

$deadline = (Get-Date).AddSeconds($StartTimeoutSeconds)
while ((Test-RequestPending $ControlPanelPath) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
if (Test-RequestPending $ControlPanelPath) {
    throw "The Control Program did not take the start request for $PackageName within $StartTimeoutSeconds seconds. $infState Start $PackageName by hand in the Control Program."
}
$lastStatus = $status
while ($true) {
    $lastStatus = Get-EntryStatus $entry.Id
    if ($null -eq $lastStatus) {
        throw "The Control Program no longer lists $PackageName ($($entry.Id)) after the start request. $infState Reload the services by hand and start $PackageName."
    }
    if ([string]::Equals($lastStatus, 'Running', [StringComparison]::OrdinalIgnoreCase)) { break }
    if ((Get-Date) -ge $deadline) {
        throw "$PackageName reads '$lastStatus' $StartTimeoutSeconds seconds after the start request, not Running. $infState Check the service's own log, then start it by hand in the Control Program."
    }
    Start-Sleep -Milliseconds 1000
}
Confirm-StaysRunning
