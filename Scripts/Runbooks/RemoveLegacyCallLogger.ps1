<#
.SYNOPSIS
    Retires the legacy CallLogger.exe on a Synthesys server, before the first deploy of the .NET 10
    CallLogger statistics worker (nub_svc_calllogger, ENG-1212).

.DESCRIPTION
    On each tenant the order is: the InstallDotNet10 runbook, then this runbook, then the first
    deploy of nub_svc_calllogger. The deploy adds its own [System Services] line,
    StartCallLogger.bat,CallLogger,CallLogger,30, and starts it at once. Both lines are named
    CallLogger, and the Control Program and the deploy scripts tell services apart by name, so the
    legacy line has to be gone before that first deploy.

    Checks first. If any fails, nothing is changed:
      - [CallLogger] InsertMethod is unset, blank or BulkClass. The new worker ports only BulkClass
        and refuses to start on any other value, so a tenant set to BulkFiles or InsertStatement
        keeps the legacy CallLogger: the runbook stops and names the value it found.
      - [System] TenantName is set, non-blank and plain ASCII. The worker's PhUtilDotNetCore refuses
        to start otherwise (ENG-1133), which would leave the tenant with no CallLogger at all.
      - An x64 release .NET 10 runtime (Microsoft.NETCore.App 10.x with no prerelease suffix) is
        installed where the worker's apphost will look for it: DOTNET_ROOT if set, else the x64
        install location the installer registers under HKLM\SOFTWARE\dotnet\Setup, else
        Program Files\dotnet. The PATH is not consulted: it can point at an x86 or preview install
        the x64 worker cannot use.
      - [System Services] has an active line whose executable is CallLogger.exe. If it has none, the
        legacy CallLogger is already retired: the runbook says so and changes nothing, except that a
        legacy entry the Control Program still lists is reloaded away.
      - No CallLogger process is left running once the Control Program has stopped legacy. Every
        CallLogger, legacy or new, holds the Global\CallLogger mutex for its lifetime, so a mutex
        still held after the stop, or on a retired tenant whose new worker is not active, means a
        legacy process the Control Program does not list: the runbook fails and says so rather than
        comment the line out under a running legacy.
      - The INF has a [System Services] header the Control Program reads: a line that starts with
        [System Services] at column one, in that case; text after the bracket is allowed
        (ServiceManager.cpp, LookupServiceSection). The deploy's registration script
        (add-api-to-synthesys-inf.ps1) finds the section by the same rule, so an indented or
        differently cased header is refused: the Control Program does not read it and the new
        worker could not be registered into it, which would leave the tenant with no logger.
      - No server-specific [<server> System Services] section of the INF, which the Control Program
        also loads on the machine it names, holds an active CallLogger line of either kind. This
        runbook edits only [System Services], so such a line is refused with the section named.
      - The new worker's StartCallLogger.bat entry is not already active, in the INF or in the
        Control Program. If it is, the cutover order was not followed. The Control Program stops a
        service by its window title, which both entries share, so the runbook refuses rather than
        risk stopping the new worker: comment that line out, reload, run this runbook again, then
        deploy.

    Then, in this order:
      1. Stops the legacy CallLogger through the Control Program: a Stop request for the
         ServicesManager entry whose executable is CallLogger.exe, never by name, because the new
         worker's entry is also named CallLogger (its executable is StartCallLogger.bat). Waits until
         the entry reads Stopped. No such entry is a warning, not a stop: the Control Program may not
         be running, and the worker's Global\CallLogger mutex keeps the two from running together in
         any case.
      2. Comments the legacy line out with ';'. The INF is changed the same way as
         Write-OctopusVariablesToInf.ps1 changes it (DEF-323): every other line keeps its exact bytes
         and its own line ending, a byte order mark is kept, and the file is replaced through a staged
         copy (Write-InfFileSafely), never written in place. If the INF changed on disk after it was
         read, the runbook stops and keeps that change.
      3. Asks the Control Program to reload its service list (ReloadServices) and waits until it
         no longer lists the legacy entry. If that does not happen in time the runbook fails, with
         the INF already updated: reload the services by hand and run it again.

    Declining a step at a -Confirm prompt fails the run, so a caller that acts on the result cannot
    take a declined cutover for a finished one; -WhatIf still previews every step and succeeds.
    Running it again on a retired tenant changes nothing. Rollback (stop the new worker, comment its
    line out, uncomment the legacy line, reload, start) is documented in the nub_svc_calllogger
    README.

.PARAMETER InfPath
    The INF to update, taken literally, so [ and ] in the path are not wildcards. Defaults to the
    Octopus variable Noetica.Inf, which may be a wildcard matching exactly one file, as in
    AddTalkdeskBranding.ps1; or to C:\Synthesys\Etc\synthesys.inf when that is not set.

.PARAMETER ServicesManagerPath
    The registry key the Control Program lists its services in. Defaults to the live key; the tests
    point it at a key under HKCU.

.PARAMETER ControlPanelPath
    The registry key the Control Program takes requests from. Defaults to the live key.

.PARAMETER DotnetPath
    The dotnet host asked for its runtime list. By default the runbook resolves the x64 install the
    worker's apphost will use (DOTNET_ROOT, the registered x64 install location, then
    Program Files\dotnet), never the PATH. Set it only to test the runbook against another host; the
    host must report x64.

.PARAMETER ServerName
    The machine whose [<server> System Services] section the Control Program also loads. Defaults
    to this computer's name; the tests pass their own.

.PARAMETER MutexName
    The named mutex every CallLogger holds while it runs. Defaults to Global\CallLogger; the tests
    pass a Local\ name they hold themselves.

.PARAMETER StopTimeoutSeconds
    How long to wait for the Control Program to take the Stop request and report the legacy
    CallLogger as Stopped, and again for it to take the reload request. Defaults to 90.

.EXAMPLE
    .\RemoveLegacyCallLogger.ps1

.EXAMPLE
    .\RemoveLegacyCallLogger.ps1 -WhatIf
    Runs every check and shows what would be stopped, commented out and reloaded, without changing
    anything.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory = $false)]
    [string]$InfPath,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$ServicesManagerPath = 'HKLM:\SOFTWARE\Noetica\Synthesys\Services\ServicesManager',

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$ControlPanelPath = 'HKLM:\SOFTWARE\Noetica\Synthesys\Services\ControlPanel',

    [Parameter(Mandatory = $false)]
    [string]$DotnetPath,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$ServerName = $env:COMPUTERNAME,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$MutexName = 'Global\CallLogger',

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 3600)]
    [int]$StopTimeoutSeconds = 90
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

$legacyExecutable = 'CallLogger.exe'
$servicesSection = 'System Services'

# Patterns use [ \t], not \s: in the Latin-1 text \s would also match bytes 85 and A0, which are
# other characters in Windows-1252. Everything matched here is ASCII, so this is exact.
# A header is the name up to the first ]. Text after it, such as "; site A", does not stop the
# line being a header, as in AddTalkdeskBranding.ps1.
$headerPattern = '^[ \t]*\[([^\]]*)\]'

# --- INF helpers ---------------------------------------------------------------------------------

function Get-LeafName([string]$Text) {
    # The file name of an executable field, with or without a folder, trimmed.
    $trimmed = $Text.Trim([char[]]" `t")
    $cut = $trimmed.LastIndexOfAny([char[]]'\/')
    if ($cut -ge 0) { return $trimmed.Substring($cut + 1) }
    return $trimmed
}

function Test-ActiveLine([string]$Text) {
    # A line that is neither blank nor a ; comment.
    return ($Text -notmatch '^[ \t]*$') -and ($Text -notmatch '^[ \t]*;')
}

function Find-Section($Lines, [string]$Name) {
    # The first section with that name: its header index and the index of its last line, or $null.
    $start = -1
    $end = $Lines.Count - 1
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i].Text -match $headerPattern) {
            if ($start -lt 0) {
                $sectionName = $matches[1].Trim([char[]]" `t")
                if ([string]::Equals($sectionName, $Name, [StringComparison]::OrdinalIgnoreCase)) { $start = $i }
            }
            else {
                $end = $i - 1
                break
            }
        }
    }
    if ($start -lt 0) { return $null }
    return [PSCustomObject]@{ Start = $start; End = $end }
}

function Find-ServicesSection($Lines, [string]$Name) {
    # A services section found as the Control Program finds it, and as add-api-to-synthesys-inf.ps1
    # does: the first line that starts with [<Name>] at column one, in that case, text after the
    # bracket allowed (ServiceManager.cpp, LookupServiceSection). It ends at the next line that,
    # trimmed as CString::Trim trims (space, tab, vertical tab, form feed, CR, LF), starts with [
    # and holds ] (IsSection). Its header index and the index of its last line, or $null.
    $header = "[$Name]"
    $trimChars = [char[]]" `t`v`f`r`n"
    $start = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i].Text.StartsWith($header, [StringComparison]::Ordinal)) { $start = $i; break }
    }
    if ($start -lt 0) { return $null }
    $end = $Lines.Count - 1
    for ($i = $start + 1; $i -lt $Lines.Count; $i++) {
        $trimmed = $Lines[$i].Text.Trim($trimChars)
        if ($trimmed.Length -gt 0 -and $trimmed[0] -eq '[' -and $trimmed.IndexOf(']') -gt 0) { $end = $i - 1; break }
    }
    return [PSCustomObject]@{ Start = $start; End = $end }
}

function Get-ServiceLines($Lines, $Section, [string]$Executable) {
    # Indices of the active [System Services] lines whose executable (the first field) is $Executable.
    $found = @()
    for ($i = $Section.Start + 1; $i -le $Section.End; $i++) {
        $text = $Lines[$i].Text
        if (-not (Test-ActiveLine $text)) { continue }
        if ([string]::Equals((Get-LeafName ($text.Split(',')[0])), $Executable, [StringComparison]::OrdinalIgnoreCase)) { $found += $i }
    }
    return $found
}

function Get-SectionValue($Lines, $Section, [string]$Key) {
    # The value of the first active Key= line in the section, trimmed; $null when there is none.
    $keyPattern = '^[ \t]*' + [regex]::Escape($Key) + '[ \t]*=(.*)$'
    for ($i = $Section.Start + 1; $i -le $Section.End; $i++) {
        if ((Test-ActiveLine $Lines[$i].Text) -and $Lines[$i].Text -match $keyPattern) {
            $value = $matches[1].Trim([char[]]" `t")
            # Windows GetPrivateProfileString removes one matching pair of enclosing quotes.
            if ($value.Length -ge 2 -and $value[0] -in '"', "'" -and $value[0] -eq $value[-1]) {
                return $value.Substring(1, $value.Length - 2)
            }
            return $value
        }
    }
    return $null
}

# --- Control Program helpers ----------------------------------------------------------------------

function Open-ControlProgramKey([string]$Path, [bool]$Writable = $false) {
    # The Control Program opens its HKLM keys with KEY_WOW64_64KEY even when the caller is 32-bit.
    $hive = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try { return $hive.OpenSubKey($Path.Substring('HKLM:\'.Length), $Writable) }
    finally { $hive.Dispose() }
}

function Get-ServiceEntries([string]$Path) {
    # The Control Program keeps one registry value per service, named by the service's id, holding
    # Name,Description,Executable,Priority,Running. A description may hold commas, so the executable
    # is the third field from the end. A key that does not exist lists nothing.
    $entries = @()
    $values = [ordered]@{}
    if ($Path -like 'HKLM:\*') {
        $key = Open-ControlProgramKey $Path
        if ($null -eq $key) { return $entries }
        try {
            foreach ($name in $key.GetValueNames()) { $values[$name] = $key.GetValue($name) }
        }
        finally { $key.Dispose() }
    }
    else {
        if (-not (Test-Path -LiteralPath $Path)) { return $entries }
        $item = Get-ItemProperty -LiteralPath $Path
        foreach ($property in $item.PSObject.Properties) {
            if ($property.Name -notin @('PSPath', 'PSParentPath', 'PSChildName', 'PSDrive', 'PSProvider')) {
                $values[$property.Name] = $property.Value
            }
        }
    }
    foreach ($property in $values.GetEnumerator()) {
        $value = [string]$property.Value
        $fields = $value.Split(',')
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
    # Callers wrap the result in @(): Windows PowerShell unrolls a one-element array on return, and a
    # lone object has no Count there.
    return @(Get-ServiceEntries $Path | Where-Object { [string]::Equals((Get-LeafName $_.Executable), $Executable, [StringComparison]::OrdinalIgnoreCase) })
}

function Get-LegacyEntries([string]$Path) {
    return Get-EntriesByExecutable $Path $legacyExecutable
}

function Test-RequestPending([string]$Path) {
    if ($Path -like 'HKLM:\*') {
        $key = Open-ControlProgramKey $Path
        if ($null -eq $key) { return $false }
        try { return ($null -ne $key.GetValue('Request')) }
        finally { $key.Dispose() }
    }
    return ($null -ne (Get-ItemProperty -LiteralPath $Path -Name 'Request' -ErrorAction SilentlyContinue))
}

function Send-ControlRequest([string]$Path, [string]$Request, [datetime]$Deadline) {
    # Writes a request for the Control Program once any earlier one has been taken, then waits until
    # the Control Program deletes it, which is how it signals that it took the request. $true when it
    # was taken before the deadline.
    while ((Test-RequestPending $Path) -and (Get-Date) -lt $Deadline) { Start-Sleep -Milliseconds 500 }
    if (Test-RequestPending $Path) { return $false }
    if ($Path -like 'HKLM:\*') {
        $key = Open-ControlProgramKey $Path $true
        if ($null -eq $key) { throw "Control Program registry key '$Path' does not exist." }
        try { $key.SetValue('Request', $Request, [Microsoft.Win32.RegistryValueKind]::String) }
        finally { $key.Dispose() }
    }
    else {
        # -Confirm:$false: the step was already confirmed through ShouldProcess; under -Confirm this
        # cmdlet would otherwise prompt again and read the operator's next answer as its own.
        New-ItemProperty -LiteralPath $Path -Name 'Request' -Value $Request -PropertyType String -Force -Confirm:$false | Out-Null
    }
    Write-Host "Request sent to the Control Program: $Request"
    while ((Get-Date) -lt $Deadline) {
        if (-not (Test-RequestPending $Path)) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Wait-ForStopped([string]$Path, [string]$Id, [datetime]$Deadline) {
    # $true once the entry reads Stopped, or has gone, before the deadline.
    while ($true) {
        $entry = Get-ServiceEntries $Path | Where-Object { $_.Id -eq $Id } | Select-Object -First 1
        if ($null -eq $entry -or [string]::Equals($entry.Status, 'Stopped', [StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ((Get-Date) -ge $Deadline) { return $false }
        Start-Sleep -Milliseconds 500
    }
}

function Invoke-ServiceReload([datetime]$Deadline, [string]$InfState) {
    # Asks the Control Program to reload its service list and waits until it no longer lists the
    # legacy CallLogger. Throws, naming the INF's state, when the request is not taken or the entry
    # is still there at the deadline: a legacy entry the Control Program still manages can be
    # started again.
    if (-not (Send-ControlRequest $ControlPanelPath 'ReloadServices' $Deadline)) {
        throw "The Control Program did not take the ReloadServices request within $StopTimeoutSeconds seconds. $InfState Reload the services by hand, check that the Control Program no longer lists $legacyExecutable, and run this runbook again."
    }
    while ($true) {
        $remaining = @(Get-LegacyEntries $ServicesManagerPath)
        if ($remaining.Count -eq 0) { return }
        if ((Get-Date) -ge $Deadline) {
            throw "The Control Program still lists $legacyExecutable after the reload ($($remaining.Count) entry/entries). $InfState Reload the services by hand, check that the entry is gone, and run this runbook again."
        }
        Start-Sleep -Milliseconds 500
    }
}

function Test-CallLoggerRunning {
    # Every CallLogger, legacy or new, creates the named mutex at start-up and holds it until it
    # exits, so the mutex can be opened exactly while one runs. A mutex that exists but cannot be
    # opened (another account owns it) still means a running CallLogger.
    $mutex = $null
    try {
        if ([System.Threading.Mutex]::TryOpenExisting($MutexName, [ref]$mutex)) {
            $mutex.Dispose()
            return $true
        }
        return $false
    }
    catch [System.UnauthorizedAccessException] {
        return $true
    }
}

function Wait-ForCallLoggerExit([datetime]$Deadline) {
    # $true once no CallLogger holds the mutex, before the deadline.
    while (Test-CallLoggerRunning) {
        if ((Get-Date) -ge $Deadline) { return $false }
        Start-Sleep -Milliseconds 500
    }
    return $true
}

# --- Read the INF -----------------------------------------------------------------------------------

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

# --- Checks: nothing is changed if one fails ----------------------------------------------------------

# 1. Only a BulkClass tenant is cut over. Legacy treats an unset or blank value as BulkClass.
$insertMethod = $null
$callLoggerSection = Find-Section $lines 'CallLogger'
if ($null -ne $callLoggerSection) { $insertMethod = Get-SectionValue $lines $callLoggerSection 'InsertMethod' }
if (-not [string]::IsNullOrEmpty($insertMethod) -and -not [string]::Equals($insertMethod, 'BulkClass', [StringComparison]::OrdinalIgnoreCase)) {
    throw "[CallLogger] InsertMethod is '$insertMethod' in $infFile. The new statistics worker ports only BulkClass and refuses to start on any other value, so this tenant keeps the legacy CallLogger. Nothing was changed."
}
if ([string]::IsNullOrEmpty($insertMethod)) { Write-Host '[CallLogger] InsertMethod is unset: BulkClass, the default.' }
else { Write-Host "[CallLogger] InsertMethod is $insertMethod." }

# 2. The new worker's PhUtilDotNetCore refuses to start without a plain-ASCII TenantName (ENG-1133).
$tenantName = $null
$systemSection = Find-Section $lines 'System'
if ($null -ne $systemSection) { $tenantName = Get-SectionValue $lines $systemSection 'TenantName' }
if ([string]::IsNullOrWhiteSpace($tenantName)) {
    throw "[System] TenantName is not set in $infFile. The new statistics worker refuses to start without it (ENG-1133), so this tenant would be left with no CallLogger. Set it (the WriteTenantName runbook), then run this runbook again. Nothing was changed."
}
if ($tenantName -match '[^\x20-\x7E]') {
    throw "[System] TenantName in $infFile is not plain ASCII. The new statistics worker refuses to start on it (ENG-1133). Correct it, then run this runbook again. Nothing was changed."
}
Write-Host "[System] TenantName is $tenantName."

# 3. An x64 release .NET 10 runtime where the worker's apphost will look: DOTNET_ROOT, the x64
#    install location the installer registers, then Program Files\dotnet. The PATH is not consulted:
#    it can point at an x86 or preview install the x64 worker cannot use. The InstallDotNet10
#    runbook installs the runtime; this only confirms it is there.
function Resolve-DotnetHost([string]$Explicit) {
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) { return $Explicit }
    foreach ($name in @('DOTNET_ROOT_X64', 'DOTNET_ROOT')) {
        $root = [Environment]::GetEnvironmentVariable($name)
        if ($root -and (Test-Path -LiteralPath $root -PathType Container)) { return (Join-Path $root 'dotnet.exe') }
    }
    try {
        $hive = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry32)
        try {
            $key = $hive.OpenSubKey('SOFTWARE\dotnet\Setup\InstalledVersions\x64')
            if ($null -ne $key) {
                try {
                    $location = [string]$key.GetValue('InstallLocation')
                    if (-not [string]::IsNullOrWhiteSpace($location)) { return (Join-Path $location 'dotnet.exe') }
                }
                finally { $key.Close() }
            }
        }
        finally { $hive.Close() }
    }
    catch { }
    $programFiles = [Environment]::GetEnvironmentVariable('ProgramW6432')
    if ([string]::IsNullOrWhiteSpace($programFiles)) { $programFiles = $env:ProgramFiles }
    return (Join-Path $programFiles 'dotnet\dotnet.exe')
}

$dotnetHost = Resolve-DotnetHost $DotnetPath
if ($null -eq $dotnetHost) {
    throw "dotnet was not found: no x64 host under DOTNET_ROOT, the registered x64 install location or Program Files\dotnet, so the .NET 10 runtime the new statistics worker needs is not installed. Run the InstallDotNet10 runbook first. Nothing was changed."
}
if (-not (Test-Path -LiteralPath $dotnetHost -PathType Leaf)) {
    throw "dotnet was not found at $dotnetHost. Nothing was changed."
}
$hostInfo = @(& $dotnetHost --info) -join "`n"
if ($hostInfo -notmatch '(?m)^Host:\s*\n[ \t]+Version:[^\n]*\n[ \t]+Architecture:[ \t]+x64[ \t\r]*$') {
    throw "dotnet at $dotnetHost did not report an x64 host. Install the x64 .NET 10 runtime (InstallDotNet10 runbook), then run this runbook again. Nothing was changed."
}
$runtimes = @(& $dotnetHost --list-runtimes | ForEach-Object { "$_" })
if ($LASTEXITCODE -ne 0) {
    throw "dotnet --list-runtimes failed (exit code $LASTEXITCODE) at ${dotnetHost}: $($runtimes -join ' ') Nothing was changed."
}
# A release runtime, 10.<minor>.<patch> with no prerelease suffix: a release build of the worker
# does not roll forward onto a preview runtime by default.
$netCore10 = @($runtimes | Where-Object { $_ -match '^Microsoft\.NETCore\.App 10\.\d+\.\d+ ' })
if ($netCore10.Count -eq 0) {
    throw "No x64 release .NET 10 runtime (Microsoft.NETCore.App 10.x) is installed at ${dotnetHost}; it lists: $($runtimes -join '; '). Run the InstallDotNet10 runbook first. Nothing was changed."
}
Write-Host "Found $($netCore10[0]) at $dotnetHost"

# 4. The legacy line. Its executable is CallLogger.exe; the new worker's line starts StartCallLogger.bat.
# The section is found as the Control Program and the deploy's registration script find it. An
# indented or differently cased header is one neither reads: retiring legacy on such an INF would
# leave the new worker unregistrable and the tenant with no logger, so it is refused before
# anything is stopped.
$services = Find-ServicesSection $lines $servicesSection
if ($null -eq $services) {
    $lenient = Find-Section $lines $servicesSection
    if ($null -ne $lenient) {
        throw "The [$servicesSection] header in $infFile is not at column one in that case (line $($lenient.Start + 1): '$($lines[$lenient.Start].Text.Trim())'). The Control Program reads the section only from a line that starts with [$servicesSection], and the deploy's registration script finds it the same way, so the new worker could not be registered after retirement. Correct the header, then run this runbook again. Nothing was changed."
    }
    throw "Section [$servicesSection] was not found in $infFile. Nothing was changed."
}
$legacyLines = @(Get-ServiceLines $lines $services $legacyExecutable)
$newExecutable = 'StartCallLogger.bat'
$newLines = @(Get-ServiceLines $lines $services $newExecutable)
$newEntries = @(Get-EntriesByExecutable $ServicesManagerPath $newExecutable)

# The Control Program also loads [<server> System Services] on the machine it names. This runbook
# edits only [System Services], so a CallLogger line of either kind there is refused by name. The
# section is looked up by the same rule (LookupServiceSection), so one the Control Program does not
# read is not refused.
$serverSection = Find-ServicesSection $lines "$ServerName $servicesSection"
if ($null -ne $serverSection) {
    foreach ($executable in @($legacyExecutable, $newExecutable)) {
        if (@(Get-ServiceLines $lines $serverSection $executable).Count -gt 0) {
            throw "[$ServerName $servicesSection] in $infFile has an active $executable line. This runbook edits only [$servicesSection], and a server-specific entry would start CallLogger again on the next reload. Comment that line out or move it to [$servicesSection] by hand, reload the services, then run this runbook again. Nothing was changed."
        }
    }
}

if ($legacyLines.Count -eq 0) {
    Write-Host "No active $legacyExecutable line in [$servicesSection] of ${infFile}: the legacy CallLogger is already retired."
    $stale = @(Get-LegacyEntries $ServicesManagerPath)
    if ($stale.Count -eq 0) {
        if (Test-CallLoggerRunning) {
            # Only a new-worker entry the Control Program reports Running proves the holder is the
            # new worker. An INF line alone, or a Stopped entry, does not: after a partial deployment
            # legacy can still hold the mutex while the replacement exits at start-up.
            $runningNew = @($newEntries | Where-Object { [string]::Equals($_.Status, 'Running', [StringComparison]::OrdinalIgnoreCase) })
            if ($runningNew.Count -eq 0) {
                throw "A CallLogger process holds the $MutexName mutex, but the Control Program lists no legacy CallLogger and no Running $newExecutable entry ($($newLines.Count) INF line(s), $($newEntries.Count) entry/entries, none Running): a legacy CallLogger is running outside the Control Program, or the holder cannot be told apart. Check with Get-Process CallLogger | Select-Object Path: stop a legacy one (under the Synthesys server folder) by hand, or start the new worker through the Control Program, then run this runbook again. Nothing was changed."
            }
            Write-Host 'The new worker is Running and holds the mutex: the cutover is complete. Nothing to do.'
            return
        }
        Write-Host 'The Control Program does not list it either, and no CallLogger is running. Nothing to do.'
        return
    }
}
foreach ($i in $legacyLines) { Write-Host "Legacy line in [$servicesSection]: $($lines[$i].Text)" }

# 5. The new worker must not be active yet. The Control Program stops a service by its window title,
#    which both entries share, so a Stop for legacy could close the new worker instead.
if ($newLines.Count -gt 0 -or $newEntries.Count -gt 0) {
    throw "The new worker's $newExecutable entry is already active on this server ($($newLines.Count) line(s) in [$servicesSection], $($newEntries.Count) Control Program entry/entries) while the legacy $legacyExecutable entry still needs retiring: the cutover order was not followed. The Control Program stops services by their window title, which both entries share, so this runbook will not stop anything here. Comment the $newExecutable line out in [$servicesSection], reload the services, run this runbook again, then deploy. Nothing was changed."
}

if ($legacyLines.Count -eq 0) {
    # The line is commented out but the Control Program has not re-read the INF, for example after
    # an earlier run whose reload was not completed. A reload is all that is needed.
    Write-Host "The Control Program still lists it ($($stale.Count) entry/entries), so its service list is reloaded."
    if ($PSCmdlet.ShouldProcess('Control Program', 'ReloadServices')) {
        $deadline = (Get-Date).AddSeconds($StopTimeoutSeconds)
        Invoke-ServiceReload -Deadline $deadline -InfState 'The INF is unchanged by this run.'
        # The Control Program stops the entry it drops; the process itself must have let go too.
        if (-not (Wait-ForCallLoggerExit $deadline)) {
            throw "The Control Program no longer lists $legacyExecutable, but a CallLogger process still holds the $MutexName mutex and the new worker's $newExecutable entry is not active: the legacy CallLogger is still running. Stop that process by hand, then run this runbook again. The INF is unchanged by this run."
        }
        Write-Host "The Control Program no longer lists $legacyExecutable and no CallLogger is running. Nothing else to do."
    }
    elseif (-not $WhatIfPreference) {
        throw "ReloadServices was declined. The INF still has no active legacy line, but the Control Program still lists $legacyExecutable. Run this runbook again before deployment."
    }
    return
}

# --- 1. Stop the legacy CallLogger ----------------------------------------------------------------------

$legacyEntries = @(Get-LegacyEntries $ServicesManagerPath)
if ($legacyEntries.Count -eq 0) {
    Write-Warning "No service with executable $legacyExecutable is listed under $ServicesManagerPath. The Control Program may not be running. Continuing: the new worker's Global\CallLogger mutex keeps the two from running together."
}
$stopPreviewed = $false
foreach ($entry in $legacyEntries) {
    $label = "$($entry.Name) ($($entry.Executable), id $($entry.Id))"
    if ([string]::Equals($entry.Status, 'Stopped', [StringComparison]::OrdinalIgnoreCase)) {
        Write-Host "$label is already Stopped."
        continue
    }
    if ($WhatIfPreference) { $stopPreviewed = $true }
    if ($PSCmdlet.ShouldProcess($label, 'Stop through the Control Program')) {
        $deadline = (Get-Date).AddSeconds($StopTimeoutSeconds)
        try {
            $taken = Send-ControlRequest $ControlPanelPath "Stop:$($entry.Id)" $deadline
        }
        catch {
            throw "Could not send the Stop request for $label through ${ControlPanelPath}: $(Get-ExceptionText $_) The INF is unchanged."
        }
        if (-not $taken) {
            throw "The Control Program did not take the Stop request for $label within $StopTimeoutSeconds seconds. The INF is unchanged."
        }
        if (-not (Wait-ForStopped $ServicesManagerPath $entry.Id $deadline)) {
            throw "$label did not report Stopped within $StopTimeoutSeconds seconds. The INF is unchanged."
        }
        Write-Host "$label is Stopped."
    }
    elseif (-not $WhatIfPreference) {
        # Declined at a -Confirm prompt. Commenting the line out while legacy still runs would leave
        # the Control Program unable to stop or restart it, so fail here.
        throw 'Stopping the legacy CallLogger was declined. The INF is unchanged and nothing was retired.'
    }
}

# The Control Program's Stopped state covers the entries it manages; the mutex covers a legacy
# process it does not list, or one still shutting down. Under -WhatIf the stop was only previewed,
# so legacy is expected to be running and the wait is skipped.
if ($WhatIfPreference) {
    if (Test-CallLoggerRunning) {
        if ($stopPreviewed) {
            Write-Host "WhatIf: a CallLogger process holds the $MutexName mutex (the legacy CallLogger is running); the stop above would end it."
        }
        else {
            # The real run fails here, so the preview ends here too rather than go on to preview
            # the INF edit and reload and then report every check as passed.
            Write-Warning "WhatIf: a CallLogger process holds the $MutexName mutex, and the Control Program lists no entry to stop. The real run would fail at this point until that legacy process is stopped by hand. Preview stopped at this outstanding prerequisite; nothing was changed."
            return
        }
    }
}
elseif (-not (Wait-ForCallLoggerExit ((Get-Date).AddSeconds($StopTimeoutSeconds)))) {
    throw "A CallLogger process still holds the $MutexName mutex after the stop, and the new worker's $newExecutable entry is not active, so the legacy CallLogger is still running (the Control Program may not list it). Stop that process by hand, then run this runbook again. The INF is unchanged."
}

# --- 2. Comment the legacy line out ---------------------------------------------------------------------

foreach ($i in $legacyLines) { $lines[$i].Text = ';' + $lines[$i].Text }
$builder = New-Object System.Text.StringBuilder
foreach ($line in $lines) {
    [void]$builder.Append($line.Text).Append($line.Ending)
}
$outputBytes = [byte[]]($preamble + $carrier.GetBytes($builder.ToString()))

if ($PSCmdlet.ShouldProcess($infFile, "Comment out the $legacyExecutable line in [$servicesSection]")) {
    # Never write the live INF in place: a write that failed partway would truncate it.
    # Write-InfFileSafely stages the content next to it and swaps it in, or stops with an error
    # that says whether the INF is unchanged (DEF-323). -ExpectedBytes makes it check, just before
    # each replace attempt, that the INF still holds the bytes read above, so a change another step
    # made in between is kept rather than undone.
    Write-InfFileSafely -Path $infFile -Bytes $outputBytes -ExpectedBytes $fileBytes
    Write-Host "Commented out in ${infFile}: $($legacyLines.Count) $legacyExecutable line(s) in [$servicesSection]."
}
elseif (-not $WhatIfPreference) {
    throw 'The INF update was declined. The legacy CallLogger is stopped but its line is still active, so the Control Program starts it again on its next reload or restart. Nothing was retired.'
}

# --- 3. Reload the service list -------------------------------------------------------------------------

if ($PSCmdlet.ShouldProcess('Control Program', 'ReloadServices')) {
    Invoke-ServiceReload -Deadline ((Get-Date).AddSeconds($StopTimeoutSeconds)) -InfState 'The INF is updated: the legacy line is commented out.'
    Write-Host "The Control Program reloaded its service list and no longer lists $legacyExecutable."
}
elseif (-not $WhatIfPreference) {
    throw "ReloadServices was declined. The INF is updated. Run this runbook again to verify retirement before deployment."
}

if ($WhatIfPreference) {
    Write-Host 'WhatIf: every check passed; the steps above would run. Nothing was changed.'
}
else {
    Write-Host 'The legacy CallLogger is retired on this server. Deploy nub_svc_calllogger next.'
}
