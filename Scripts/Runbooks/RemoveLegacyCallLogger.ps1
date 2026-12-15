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
      - The Control Program is running on this machine: it writes the time of day to TOD under its
        ControlPanel key once a second. It is what stops the legacy CallLogger and reloads the
        service list for this runbook, and the deploy's registration script refuses to run without
        it, so without it the legacy line would be retired for nothing.
      - The INF is one the Control Program reads as the deploy's registration script
        (add-api-to-synthesys-inf.ps1) reads it: single-byte or UTF-8 text, no bare carriage return
        as a line ending, no line over 1,023 bytes (the legacy line counted with the ';' this
        runbook adds) and no Ctrl-Z before the end of [System Services]. The registration script
        refuses such a file, so retiring legacy from it would leave the tenant with no logger.
      - [CallLogger] InsertMethod is unset, blank or BulkClass. The new worker ports only BulkClass
        and refuses to start on any other value, so a tenant set to BulkFiles or InsertStatement
        keeps the legacy CallLogger: the runbook stops and names the value it found. This and
        every other value the worker reads from the INF is read with GetPrivateProfileString, the
        call PhUtil uses, so the runbook sees what the worker will see.
      - [CallLogger] BulkPacks, when set, is a whole number. Both CallLoggers int.Parse it as they
        start, so a running legacy does not show a later bad edit until it is restarted; retiring it
        on that value would leave the new worker unable to start and legacy unable to come back.
      - The other [CallLogger] values a restarted CallLogger would fail on, old or new alike: a
        parsed MaxParallelMove of 0 or below -1 (history forwarding and lock-timeout retries stop),
        a parsed HistoryTimePeriodSeconds below 1 (history forwarded once or never), a
        BulkLockTimeout that is not a whole number of -1 or more (every bulk insert fails and every
        batch goes to Bad). A value that does not parse keeps the default and is accepted.
      - [System] TenantName is set, non-blank and plain ASCII. The worker's PhUtilDotNetCore refuses
        to start otherwise (ENG-1133), which would leave the tenant with no CallLogger at all.
      - [System] Server names this machine as the primary Synthesys server: upper-cased, it starts
        with \\<this machine>\ (ServiceManager.cpp, LoadServiceList), where this machine is the
        name the Control Program uses, the registry value MachineNameToUse. The Control Program reads
        [System Services] only on the primary, so the legacy CallLogger listed there runs on the
        primary and the deploy registers the new worker there. On any other machine this runbook
        would stop nothing and edit the primary's line, so it refuses and names the primary.
      - [System] TenantName is also found by GetPrivateProfileString, the Windows call PhUtil reads
        it with. That call treats a UTF-8 byte order mark as part of the first line, so a header on
        the first line of a file saved with one is not seen and the worker finds no TenantName and
        refuses to start, although the text holds one.
      - The server path PhUtil gives the worker, and so the Spool\CallLogger folder it polls, is
        usable: on the primary (registry Server names this machine) [System] LocalServerPath, when
        set, is a non-blank absolute path (an empty value gives a relative spool under the
        worker's own folder, read by nothing else) and the registry Server value stands in when it
        is not set; on any other machine the registry Server value is a UNC path, as PhUtil
        requires. Legacy computes its path the same way, so a bad edit shows only at a restart.
        The registry Server value (32-bit view, the one PhUtil reads) ends with a backslash, since
        PhUtil appends etc\synthesys.inf to it as it is where legacy joins the parts, and the file
        so named opens for reading and holds the same bytes as the INF this runbook edits. The
        server path itself is a folder that can be opened, with a Spool\CallLogger folder under it:
        the worker creates its sub-folders there as it starts, so a file or an unavailable drive
        stops it, and a folder with no spool would start it on an empty one. Its etc\synthesys.inf
        is the INF being edited, so it is this installation and not another with a spool of its own.
      - An x64 release .NET 10 runtime (Microsoft.NETCore.App 10.x with no prerelease suffix) is
        installed where the worker's apphost will look for it: DOTNET_ROOT_X64 or DOTNET_ROOT if
        set, else the x64 install location the installer registers under HKLM\SOFTWARE\dotnet\Setup,
        else Program Files\dotnet. The PATH is not consulted: it can point at an x86 or preview
        install the x64 worker cannot use. The variables are read twice, from this process's
        environment and from the machine environment the Control Program's services inherit, and
        every host either chooses must pass: the apphost runs with the Control Program's
        environment, not this runbook's. What the running Control Program inherited cannot be
        read from here, so the runbook states the rule: after setting, changing or removing either
        variable, restart the Control Program before deploying the worker.
      - [System Services] has an active line whose executable is CallLogger.exe. If it has none, the
        legacy CallLogger is already retired: the runbook says so and changes nothing, except that a
        legacy entry the Control Program still lists is reloaded away.
      - No CallLogger process is left running once the Control Program has stopped legacy. Every
        CallLogger, legacy or new, holds the Global\CallLogger mutex for its lifetime, so a mutex
        still held after the stop means a legacy process the Control Program does not list: the
        runbook fails and says so rather than comment the line out under a running legacy. On a
        retired tenant a held mutex counts as the new worker only when it is in place in full: an
        active StartCallLogger.bat line in [System Services] and that entry reported Running.
        Running comes from the window title, which legacy shares, so without the line the runbook
        fails and names the process-path check for the operator to make.
      - The INF has a [System Services] header the Control Program reads: a line that starts with
        [System Services] at column one, in that case; text after the bracket is allowed
        (ServiceManager.cpp, LookupServiceSection). The deploy's registration script
        (add-api-to-synthesys-inf.ps1) finds the section by the same rule, so an indented or
        differently cased header is refused: the Control Program does not read it and the new
        worker could not be registered into it, which would leave the tenant with no logger.
      - No server-specific [<server> System Services] section of any server in [Servers] holds an
        active CallLogger line of either kind. Each server loads the section spelt as its ServerN
        spells it, and no other, so exactly those spellings are checked. On this machine such a
        line would start CallLogger again on the next reload; on another server it is a CallLogger
        this runbook cannot stop, which would go on reading the same spool beside the new worker.
        This machine's section is also checked for a third program under the CallLogger name, as
        [System Services] is: the reload this runbook requests would load it, and the deploy would
        then refuse the duplicate name, leaving the tenant with no logger.
        Either is refused with the server and section named.
      - The INF can be replaced: it is not read-only and has no other name (hard link). The INF
        writer refuses both, so they are checked before legacy is stopped rather than after.
      - No third program is registered under the service name CallLogger, in the INF or in the
        Control Program's list (an executable other than CallLogger.exe or StartCallLogger.bat).
        The deploy's registration script refuses that name clash, so it is refused here first,
        naming the registration to correct.
      Whatever the Control Program itself reads ([System] Server, [Servers], the server-specific
      sections) is read from the text before any Ctrl-Z byte, since its text-mode reader stops there.
      - The new worker's StartCallLogger.bat entry is not already active, in the INF or in the
        Control Program. If it is, the cutover order was not followed. The Control Program stops a
        service by its window title, which both entries share, so the runbook refuses rather than
        risk stopping the new worker: comment that line out, reload, run this runbook again, then
        deploy.

    Then, in this order:
      1. Stops the legacy CallLogger through the Control Program: a Stop request for the
         ServicesManager entry whose executable is CallLogger.exe, never by name, because the new
         worker's entry is also named CallLogger (its executable is StartCallLogger.bat). Waits until
         the entry reads Stopped. No such entry is a warning, not a stop: the Control Program is
         running (checked first) but does not manage that line, and the worker's Global\CallLogger
         mutex keeps the two from running together in any case.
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
    The dotnet host asked for its runtime list when no DOTNET_ROOT variable chooses one. By default
    the runbook resolves the x64 install the worker's apphost will use (DOTNET_ROOT_X64 or
    DOTNET_ROOT, the registered x64 install location, then Program Files\dotnet), never the PATH,
    once from this process's environment and once from the machine environment the Control
    Program's services inherit; every host so chosen is checked. Set it only to test the runbook
    against another host; the host must report x64.

.PARAMETER EnvironmentKeyPath
    The registry key holding the machine environment (DOTNET_ROOT_X64, DOTNET_ROOT). Defaults to
    the live key; the tests point it at a key under HKCU.

.PARAMETER DotnetHostName
    The host file looked for under a DOTNET_ROOT folder. Defaults to dotnet.exe; the tests pass the
    name of their fake host.

.PARAMETER WorkerInfPath
    The synthesys.inf PhUtil reads for the worker. By default it is derived as PhUtil derives it, the
    registry Server value with etc\synthesys.inf appended; the tests pass their site's file, since
    their registry value names a share that does not exist.

.PARAMETER ServerName
    This machine's name as the Control Program knows it, compared with [System] Server and with
    the [Servers] ServerN values. By default it is read as the Control Program reads it (params.cpp,
    MachineName): the registry value MachineNameToUse under -SynthesysKeyPath, which the Control
    Program requires at start-up, 32-bit view first; the computer name only when that value is not
    there. The tests pass their own.

.PARAMETER SynthesysKeyPath
    The registry key holding MachineNameToUse. Defaults to the live key; the tests point it at a
    key under HKCU.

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
    [string]$EnvironmentKeyPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment',

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$DotnetHostName = 'dotnet.exe',

    [Parameter(Mandatory = $false)]
    [string]$WorkerInfPath,

    [Parameter(Mandatory = $false)]
    [string]$ServerName,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$SynthesysKeyPath = 'HKLM:\SOFTWARE\Noetica\Synthesys',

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

# Trim($trimChars) removes what CString::Trim removes (space, tab, vertical tab, form feed, CR and
# LF) and nothing else: in the Latin-1 text .NET's own whitespace set would also take bytes 85 and
# A0, which are other characters in Windows-1252. The Control Program trims service lines and
# their fields this way (ServiceManager.cpp EnumerateServices, SynthesysService.cpp
# ParseServiceDescriptor), so a line it reads as a CallLogger.exe line is read as one here.
$trimChars = [char[]]" `t`v`f`r`n"

# --- INF helpers ---------------------------------------------------------------------------------

# PhUtil reads synthesys.inf with GetPrivateProfileStringW (LegacyInf, InfCache). Reading a value
# through the same call shows what the worker will see, which the text alone does not: that call
# takes a UTF-8 byte order mark as part of the first line, so a header there is not a header to it.
if (-not ('Noetica.Octopus.PrivateProfile' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
namespace Noetica.Octopus {
    public static class PrivateProfile {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, EntryPoint = "GetPrivateProfileStringW")]
        private static extern uint Read(string section, string key, string fallback, StringBuilder value, int size, string file);
        public static string Get(string section, string key, string fallback, string file) {
            StringBuilder value = new StringBuilder(4096);
            Read(section, key, fallback, value, value.Capacity, file);
            return value.ToString();
        }
    }
}
'@
}
function Read-ProfileValue([string]$Section, [string]$Key, [string]$Fallback, [string]$File) {
    return [Noetica.Octopus.PrivateProfile]::Get($Section, $Key, $Fallback, $File)
}

# Whether two paths name the same file: the volume serial number and file index Windows reports for
# an open handle (GetFileInformationByHandle), which a share serves from its volume, so a local path
# and its UNC alias agree while an identical copy elsewhere does not. Read-only.
if (-not ('Noetica.Octopus.FileIdentity' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace Noetica.Octopus {
    public static class FileIdentity {
        [StructLayout(LayoutKind.Sequential)]
        private struct Info {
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
        private static extern bool GetFileInformationByHandle(SafeFileHandle handle, out Info info);
        public static string Get(string path) {
            using (FileStream stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                Info info;
                if (!GetFileInformationByHandle(stream.SafeFileHandle, out info)) {
                    throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                }
                return info.VolumeSerialNumber.ToString("X8") + ":" + info.FileIndexHigh.ToString("X8") + info.FileIndexLow.ToString("X8");
            }
        }
    }
}
'@
}
function Get-FileIdentity([string]$Path) { return [Noetica.Octopus.FileIdentity]::Get($Path) }

function Get-LeafName([string]$Text) {
    # The file name of an executable field, with or without a folder, trimmed as the Control
    # Program trims the field.
    $trimmed = $Text.Trim($trimChars)
    $cut = $trimmed.LastIndexOfAny([char[]]'\/')
    if ($cut -ge 0) { return $trimmed.Substring($cut + 1) }
    return $trimmed
}

function Test-ActiveLine([string]$Text) {
    # A line that is neither blank nor a ; comment, once trimmed as the Control Program trims it.
    $trimmed = $Text.Trim($trimChars)
    return ($trimmed.Length -gt 0) -and ($trimmed[0] -ne ';')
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

function Get-ConflictingNameLines($Lines, $Section, [string]$Name, [string[]]$KnownExecutables) {
    # Indices of the active [System Services] lines whose service name (the second field, as
    # ParseServiceDescriptor reads it) is $Name but whose executable is none of $KnownExecutables:
    # a third program registered under the CallLogger name.
    $found = @()
    for ($i = $Section.Start + 1; $i -le $Section.End; $i++) {
        $text = $Lines[$i].Text
        if (-not (Test-ActiveLine $text)) { continue }
        $fields = $text.Trim($trimChars).Split(',')
        if ($fields.Count -lt 2) { continue }
        if (-not [string]::Equals($fields[1].Trim($trimChars), $Name, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $leaf = Get-LeafName $fields[0]
        $known = $false
        foreach ($executable in $KnownExecutables) {
            if ([string]::Equals($leaf, $executable, [StringComparison]::OrdinalIgnoreCase)) { $known = $true }
        }
        if (-not $known) { $found += $i }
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

function Get-ControlProgramProp($Lines, [string]$Section, [string]$Key) {
    # A value as the Control Program reads it (ServiceManager.cpp, LookupSectionProp): the section
    # found by the LookupServiceSection rule (Find-ServicesSection), then the first line before the
    # next section whose text up to '=' trims to the key, in that case; the rest, trimmed. A line
    # starting with an apostrophe is skipped, as there. $null when there is none.
    $found = Find-ServicesSection $Lines $Section
    if ($null -eq $found) { return $null }
    for ($i = $found.Start + 1; $i -le $found.End; $i++) {
        $text = $Lines[$i].Text
        if ($text.Length -eq 0 -or $text[0] -eq "'") { continue }
        $cut = $text.IndexOf('=')
        if ($cut -le 0) { continue }
        if ([string]::Equals($text.Substring(0, $cut).Trim($trimChars), $Key, [StringComparison]::Ordinal)) {
            return $text.Substring($cut + 1).Trim($trimChars)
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

function Get-ConflictingNameEntries([string]$Path, [string]$Name, [string[]]$KnownExecutables) {
    # Control Program entries named $Name whose executable is none of $KnownExecutables.
    return @(Get-ServiceEntries $Path | Where-Object {
        $entry = $_
        if (-not [string]::Equals($entry.Name, $Name, [StringComparison]::OrdinalIgnoreCase)) { return $false }
        $leaf = Get-LeafName $entry.Executable
        foreach ($executable in $KnownExecutables) {
            if ([string]::Equals($leaf, $executable, [StringComparison]::OrdinalIgnoreCase)) { return $false }
        }
        return $true
    })
}

function Get-ControlProgramValue([string]$Path, [string]$Name) {
    # One value under the ControlPanel key, or $null when the key or the value does not exist.
    if ($Path -like 'HKLM:\*') {
        $key = Open-ControlProgramKey $Path
        if ($null -eq $key) { return $null }
        try { return $key.GetValue($Name) }
        finally { $key.Dispose() }
    }
    $item = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $item) { return $null }
    return $item.$Name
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

# --- This machine's name, as the Control Program knows it -------------------------------------------

# The Control Program's MachineName() (params.cpp) is the registry value MachineNameToUse under
# SOFTWARE\Noetica\Synthesys, which it requires at start-up (check_machine_name_to_use), not the
# computer name. It reads the key without KEY_WOW64_64KEY, so a 32-bit build sees the 32-bit view:
# that view is read first, then the 64-bit one. The computer name is the fallback when neither
# holds the value.
function Get-SynthesysValue([string]$Path, [string]$Name, [switch]$Registry32Only) {
    # A string value under the Synthesys key, 32-bit view first, then the 64-bit one unless
    # -Registry32Only (PhUtil's SynthesysRegistry reads the 32-bit view alone); $null when it is
    # not there.
    if ($Path -like 'HKLM:\*') {
        $views = @([Microsoft.Win32.RegistryView]::Registry32)
        if (-not $Registry32Only) { $views += [Microsoft.Win32.RegistryView]::Registry64 }
        foreach ($view in $views) {
            $hive = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
            try {
                $key = $hive.OpenSubKey($Path.Substring('HKLM:\'.Length))
                if ($null -eq $key) { continue }
                try {
                    $value = [string]$key.GetValue($Name)
                    if (-not [string]::IsNullOrEmpty($value)) { return $value }
                }
                finally { $key.Dispose() }
            }
            finally { $hive.Dispose() }
        }
        return $null
    }
    $item = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $item -or [string]::IsNullOrEmpty([string]$item.$Name)) { return $null }
    return [string]$item.$Name
}
function Get-MachineNameToUse([string]$Path) { return Get-SynthesysValue $Path 'MachineNameToUse' }

if ([string]::IsNullOrEmpty($ServerName)) {
    $ServerName = Get-MachineNameToUse $SynthesysKeyPath
    if ([string]::IsNullOrEmpty($ServerName)) {
        $ServerName = $env:COMPUTERNAME
        Write-Host "MachineNameToUse is not set under ${SynthesysKeyPath}: this machine is taken to be $ServerName, its computer name."
    }
    else {
        Write-Host "This machine is $ServerName to the Control Program (MachineNameToUse)."
    }
}

# --- The Control Program ----------------------------------------------------------------------------

# The Control Program writes the time of day to TOD under its ControlPanel key once a second. It is
# what stops the legacy CallLogger and reloads the service list below, and the deploy's registration
# script refuses to run without it, so without it the legacy line would be retired for nothing. Stop
# here, before anything is read or changed.
if ($null -eq (Get-ControlProgramValue $ControlPanelPath 'TOD')) {
    throw "The Control Program writes no TOD value under $ControlPanelPath, so it is not running on this machine (or is a build that does not write one). It stops the legacy CallLogger and reloads the service list for this runbook, and the deploy's registration script refuses to run without it. Start the Control Program, then run this runbook again. Nothing was changed."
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

# Write-InfFileSafely refuses a read-only INF and one with more than one name (hard link). Found
# only at the write, after the Stop, they would leave legacy Stopped for nothing, so both are
# checked here first. The writer keeps its own checks for a change made during the run.
if ((New-Object System.IO.FileInfo($infFile)).IsReadOnly) {
    throw "INF file ${infFile} is read-only, so its legacy line could not be commented out. Clear the read-only attribute, then run this runbook again. Nothing was changed."
}
$infNames = @(& fsutil hardlink list $infFile | ForEach-Object { "$_" } | Where-Object { $_.Trim().Length -gt 0 })
if ($LASTEXITCODE -ne 0) {
    throw "Could not check whether INF file ${infFile} has other names (hard links): fsutil exited with code $LASTEXITCODE. Nothing was changed."
}
if ($infNames.Count -gt 1) {
    throw "INF file ${infFile} has $($infNames.Count) names (hard links): $($infNames -join ', '). Replacing it would leave the other names with the old settings, so the INF writer refuses it. Remove the other names, then run this runbook again. Nothing was changed."
}

# The Control Program (ServiceManager::LoadInfFile) skips a BOM and then reads the file with a
# narrow fgets, so a UTF-16 or UTF-32 INF is not one it can read a section from, and the deploy's
# registration script refuses it for that reason. Retiring legacy from one would leave the tenant
# with no logger, so it is refused here first. Check four-byte BOMs before UTF-16 (DEF-323).
$prefix = [BitConverter]::ToString($fileBytes, 0, [Math]::Min(4, $fileBytes.Length))
$codePage = switch -Wildcard ($prefix) {
    'FF-FE-00-00' { 12000; break }
    '00-00-FE-FF' { 12001; break }
    'EF-BB-BF*'   { 65001; break }
    'FF-FE*'      { 1200; break }
    'FE-FF*'      { 1201; break }
}
if ($codePage -and $codePage -ne 65001) {
    throw "INF file ${infFile} is UTF-16 or UTF-32 (byte order mark $prefix). The Control Program reads synthesys.inf as single-byte text and cannot read a service section from it, so the deploy's registration script refuses the file and the new worker could not be registered. Save the file as ANSI or UTF-8, then run this runbook again. Nothing was changed."
}
# Hold the file as Latin-1 text, which maps each byte to one character and back unchanged, so every
# line this script does not touch keeps its exact bytes. A UTF-8 BOM is kept aside.
$carrier = [System.Text.Encoding]::GetEncoding(28591)
$preamble = [byte[]]@()
if ($codePage -eq 65001) {
    $preamble = [byte[]](0xEF, 0xBB, 0xBF)
}
# Single-byte and UTF-8 INF text never holds a NUL byte. One means UTF-16 or UTF-32 without a
# BOM, which the Control Program cannot read either.
if ([System.Array]::IndexOf($fileBytes, [byte]0) -ge 0) {
    throw "INF file ${infFile} holds NUL bytes: it looks like UTF-16 or UTF-32 without a byte order mark, which the Control Program cannot read. Nothing was changed."
}
$body = $carrier.GetString($fileBytes, $preamble.Length, $fileBytes.Length - $preamble.Length)

# Split into lines, keeping each line's own ending. A final empty piece with no ending is not a line.
function Split-InfLines([string]$Text) {
    $result = New-Object System.Collections.ArrayList
    $position = 0
    foreach ($match in [regex]::Matches($Text, "\r\n|\n|\r")) {
        [void]$result.Add([PSCustomObject]@{ Text = $Text.Substring($position, $match.Index - $position); Ending = $match.Value })
        $position = $match.Index + $match.Length
    }
    if ($position -lt $Text.Length) {
        [void]$result.Add([PSCustomObject]@{ Text = $Text.Substring($position); Ending = '' })
    }
    return ,$result
}
$lines = Split-InfLines $body

# The Control Program opens the INF in text mode (fopen "rt"), so the first Ctrl-Z (0x1A) ends the
# file for it. Everything read here as the Control Program reads it ([System] Server, [Servers], the
# server-specific sections) is read from the text before that byte only, as it would be.
$ctrlZ = $body.IndexOf([char]0x1A)
$cpLines = $lines
if ($ctrlZ -ge 0) { $cpLines = Split-InfLines ($body.Substring(0, $ctrlZ)) }

# The deploy's registration script refuses an INF the Control Program would not read line for line
# as the scripts do: fgets ends a line at LF only, so a bare CR is part of the line before it and a
# header after one is not at column one; and fgets reads at most 1,023 bytes of a line at a time
# (ServiceManager::LoadInfFile), so a longer line reaches the Control Program as several lines.
# Retiring legacy from such a file would leave the tenant with no logger, so it is refused here too.
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i].Ending -eq "`r") {
        throw "INF file ${infFile} holds a bare carriage return as a line ending (line $($i + 1)). The Control Program reads lines up to a line feed only, so the deploy's registration script refuses the file and the new worker could not be registered. Convert the file's line endings to CRLF, then run this runbook again. Nothing was changed."
    }
    if ($lines[$i].Text.Length -gt 1023) {
        throw "Line $($i + 1) of INF file ${infFile} is $($lines[$i].Text.Length) bytes long. The Control Program reads at most 1,023 bytes of a line at a time, so the deploy's registration script refuses the file and the new worker could not be registered. Shorten that line, then run this runbook again. Nothing was changed."
    }
}

# --- Checks: nothing is changed if one fails ----------------------------------------------------------

# Every value the worker reads from the INF is read here through GetPrivateProfileString, the call
# PhUtil reads it with (Read-ProfileValue), not through this runbook's own parser: the two can
# differ (a UTF-8 byte order mark hides a first-line header from the Windows call, a repeated
# section is read from the first one it recognises), and what the worker will see is what counts.
# The parser serves the Control Program's values and the edit itself. A missing key returns the
# fallback, so a key is read twice with two different fallbacks and is missing only when it returns
# both: a literal value equal to one of them is then still a value. An empty value comes back
# empty, as it does to the worker.
function Read-WorkerValue([string]$Section, [string]$Key) {
    # The value as the worker reads it, or $null when the key is not there.
    $first = Read-ProfileValue $Section $Key '<<not set>>' $infFile
    if ($first -cne '<<not set>>') { return $first }
    $second = Read-ProfileValue $Section $Key '<<not set either>>' $infFile
    if ($second -cne '<<not set either>>') { return $second }
    return $null
}
function Get-CallLoggerValue([string]$Key) { return Read-WorkerValue 'CallLogger' $Key }

# 1. Only a BulkClass tenant is cut over. Legacy treats an unset or blank value as BulkClass.
$insertMethod = Get-CallLoggerValue 'InsertMethod'
if (-not [string]::IsNullOrEmpty($insertMethod) -and -not [string]::Equals($insertMethod, 'BulkClass', [StringComparison]::OrdinalIgnoreCase)) {
    throw "[CallLogger] InsertMethod is '$insertMethod' in $infFile. The new statistics worker ports only BulkClass and refuses to start on any other value, so this tenant keeps the legacy CallLogger. Nothing was changed."
}
if ([string]::IsNullOrEmpty($insertMethod)) { Write-Host '[CallLogger] InsertMethod is unset: BulkClass, the default.' }
else { Write-Host "[CallLogger] InsertMethod is $insertMethod." }

# 1b. [CallLogger] BulkPacks is the one setting both CallLoggers parse strictly at start-up
#     (int.Parse in CallLoggerSettings and in legacy): a value that is not a whole number stops
#     either one as it starts. The running legacy read its value when it started, so a later edit
#     only shows once it is restarted; retiring it here would then leave the new worker unable to
#     start and legacy unable to come back until the INF is repaired. A missing key is the default
#     (1); an empty value is not (GetPrivateProfileString returns it as empty, which does not parse).
#     Read as the worker reads it (quotes and surrounding blanks removed) and judged as int.Parse
#     judges it: optional sign, digits, surrounding whitespace, within Int32.
function Test-WholeNumber([string]$Text, [ref]$Value) {
    # Whether int.Parse / int.TryParse accept $Text (NumberStyles.Integer: surrounding whitespace,
    # an optional sign, digits, within Int32), with the number in $Value when they do.
    if ($Text -notmatch '^[\t\n\v\f\r ]*[+-]?[0-9]+[\t\n\v\f\r ]*$') { return $false }
    $parsed = 0
    if (-not [int]::TryParse($Text.Trim([char[]]"`t`n`v`f`r "), [ref]$parsed)) { return $false }
    $Value.Value = $parsed
    return $true
}
$bulkPacks = Get-CallLoggerValue 'BulkPacks'
if ($null -ne $bulkPacks) {
    $parsed = 0
    if (-not (Test-WholeNumber $bulkPacks ([ref]$parsed))) {
        throw "[CallLogger] BulkPacks is '$bulkPacks' in $infFile, which is not a whole number. The new statistics worker and the legacy CallLogger both refuse to start on it (int.Parse), so retiring legacy now would leave this tenant with no CallLogger that can start. Correct the value (or remove the line for the default of 1), then run this runbook again. Nothing was changed."
    }
    Write-Host "[CallLogger] BulkPacks is $parsed."
}

# 1c. The other [CallLogger] values a restarted CallLogger would fail on, old or new alike, since the
#     port keeps legacy's handling. A value that does not parse keeps the default and is fine; one
#     that parses but is out of range is not:
#     - MaxParallelMove of 0 or below -1 (int.TryParse, then ParallelOptions.MaxDegreeOfParallelism,
#       which takes -1 or a positive number): the history-forwarding step throws on every tick from
#       then on, so .history files are never forwarded and the LockTimeoutExceeded folder is never
#       retried, while the worker reads Running.
#     - HistoryTimePeriodSeconds below 1 (int.TryParse, then an equality test against a counter that
#       starts at 0 and resets to 1): history is forwarded once (0) or never (negative).
#     - BulkLockTimeout that is not a whole number of -1 or more: it goes into "set lock_timeout {0}"
#       as text, so every bulk insert fails and every batch goes to Bad, statistics lost while the
#       worker reads Running. A missing key is the default (60000); an empty value is not.
#     FilesToHandle is clamped, the [DB] timeouts floored, and a negative LockedCheckEverySeconds or
#     MinimumLockedRetryMinutes only retries sooner, so those need no check here.
$maxParallelMove = Get-CallLoggerValue 'MaxParallelMove'
if ($null -ne $maxParallelMove) {
    $parsed = 0
    if ((Test-WholeNumber $maxParallelMove ([ref]$parsed)) -and ($parsed -eq 0 -or $parsed -lt -1)) {
        throw "[CallLogger] MaxParallelMove is $parsed in $infFile. A CallLogger started on it, legacy or new, fails its history-forwarding step on every tick (MaxDegreeOfParallelism takes -1 or a positive number), so .history files would never be forwarded and LockTimeoutExceeded never retried while the worker reads Running. Set it to -1 or a positive number (or remove the line for the default of 1), then run this runbook again. Nothing was changed."
    }
}
$historyPeriod = Get-CallLoggerValue 'HistoryTimePeriodSeconds'
if ($null -ne $historyPeriod) {
    $parsed = 0
    if ((Test-WholeNumber $historyPeriod ([ref]$parsed)) -and $parsed -lt 1) {
        throw "[CallLogger] HistoryTimePeriodSeconds is $parsed in $infFile. A CallLogger started on it, legacy or new, forwards .history files once (0) or never (below 0), since the period is matched against a counter that starts at 0 and resets to 1. Set it to a positive number of seconds (or remove the line for the default of 10), then run this runbook again. Nothing was changed."
    }
}
$bulkLockTimeout = Get-CallLoggerValue 'BulkLockTimeout'
if ($null -ne $bulkLockTimeout) {
    $parsed = 0
    if ($bulkLockTimeout -notmatch '^-?[0-9]+$' -or -not (Test-WholeNumber $bulkLockTimeout ([ref]$parsed)) -or $parsed -lt -1) {
        throw "[CallLogger] BulkLockTimeout is '$bulkLockTimeout' in $infFile, which is not a whole number of milliseconds (-1 or more). Both CallLoggers put it into SET LOCK_TIMEOUT as text, so every bulk insert would fail and every batch would go to Bad, with statistics lost while the worker reads Running. Correct the value (or remove the line for the default of 60000), then run this runbook again. Nothing was changed."
    }
}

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
# The worker reads it with GetPrivateProfileString, which must find it too: a UTF-8 byte order mark
# before a [System] header on the first line hides that section from it, and the worker then refuses
# to start on a file whose text holds a TenantName.
$tenantSeen = Read-ProfileValue 'System' 'TenantName' '' $infFile
if ([string]::IsNullOrWhiteSpace($tenantSeen)) {
    throw "[System] TenantName is in the text of $infFile, but GetPrivateProfileString, the Windows call the new statistics worker reads it with (PhUtil), returns none: a UTF-8 byte order mark before a [System] header on the first line hides that section from it. The worker would refuse to start (ENG-1133), leaving this tenant with no CallLogger. Save the file without the byte order mark, or put a blank line before the header, then run this runbook again. Nothing was changed."
}
if ($tenantSeen -match '[^\x20-\x7E]') {
    throw "[System] TenantName as the new statistics worker reads it from $infFile is not plain ASCII. The worker refuses to start on it (ENG-1133). Correct it, then run this runbook again. Nothing was changed."
}
Write-Host "[System] TenantName is $tenantName."

# 2b. This machine is the primary Synthesys server. The Control Program reads [System Services] only
#     when [System] Server, upper-cased, starts with \\<this machine>\ (ServiceManager.cpp,
#     LoadServiceList); on any other machine it reads only [<server> System Services]. The legacy
#     CallLogger listed in [System Services] runs on the primary and the deploy registers the new
#     worker there, so on a secondary this runbook would stop nothing and edit the primary's line.
#     The value is read as the Control Program reads it: from a [System] header at column one.
$serverValue = Get-ControlProgramProp $cpLines 'System' 'Server'
if ([string]::IsNullOrEmpty($serverValue)) {
    throw "[System] Server is not set in $infFile (read from a [System] header at column one, as the Control Program reads it), so the Control Program on this machine reads no [$servicesSection] and the deploy could not register the new worker there. Set it to the share the Control Program reads the INF from (\\$ServerName\Synthesys\), then run this runbook again. Nothing was changed."
}
$serverUpper = $serverValue.ToUpperInvariant()
if (-not $serverUpper.StartsWith("\\$($ServerName.ToUpperInvariant())\", [StringComparison]::Ordinal)) {
    $primary = $serverUpper.TrimStart([char]'\')
    $cut = $primary.IndexOf([char]'\')
    if ($cut -ge 0) { $primary = $primary.Substring(0, $cut) }
    throw "[System] Server in $infFile is $serverValue, so the primary Synthesys server is $primary, not this machine ($ServerName). The Control Program reads [$servicesSection] only on the primary, so the legacy CallLogger listed there runs on $primary, and this runbook would stop nothing here and edit the primary's line. Run this runbook on $primary. Nothing was changed."
}
Write-Host "[System] Server is ${serverValue}: this machine is the primary server."

# 2c. The server path PhUtil gives the worker (ServerPath), under which it polls Spool\CallLogger.
#     Legacy computes it the same way, so a bad edit made while legacy runs shows only at a restart.
#     PhUtil: registry Server (SOFTWARE\Noetica\Synthesys, 32-bit view) names the server; when its
#     host is this machine's name (MachineNameToUse, compared case-sensitively), the path is
#     [System] LocalServerPath with the registry value as the default for a missing key; an empty
#     value is returned empty, which makes the spool a relative folder under the worker's own
#     directory, read by no producer. On any other machine the registry value is the path and must
#     be UNC, or PhUtil throws. LocalServerPath is read with the worker's call (see TenantName).
$registryServer = Get-SynthesysValue $SynthesysKeyPath 'Server' -Registry32Only
if ([string]::IsNullOrWhiteSpace($registryServer)) {
    throw "The registry value Server under $SynthesysKeyPath (32-bit view, the one PhUtil reads) is not set. PhUtil takes the new statistics worker's server path from it (and the legacy CallLogger's), so the worker could not find its spool. Set it to the Synthesys share (\\$ServerName\Synthesys\), then run this runbook again. Nothing was changed."
}
# The worker's INF is that value with etc\synthesys.inf appended by plain concatenation (PhUtil,
# LegacyInf.Path); legacy joins the two with Path.Combine, which forgives a missing separator, so a
# value without one runs legacy today and leaves the worker with no INF to read. The file it names
# must open for reading, as PhUtil opens it, and be the file this runbook is about to edit (the
# same bytes: the runbook's path is usually the local one, the worker's the share).
if (-not $registryServer.EndsWith('\', [StringComparison]::Ordinal)) {
    throw "The registry value Server under $SynthesysKeyPath is '$registryServer', without a trailing backslash. PhUtil appends etc\synthesys.inf to it as it is, so the new statistics worker would look for '${registryServer}etc\synthesys.inf', find no INF and refuse to start, while the legacy CallLogger joins the two parts and runs. Add the trailing backslash, then run this runbook again. Nothing was changed."
}
$workerInf = if ([string]::IsNullOrWhiteSpace($WorkerInfPath)) { "${registryServer}etc\synthesys.inf" } else { $WorkerInfPath }
try {
    $workerStream = New-Object System.IO.FileStream($workerInf, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
    try {
        $workerBytes = New-Object byte[] $workerStream.Length
        $read = 0
        while ($read -lt $workerBytes.Length) {
            $n = $workerStream.Read($workerBytes, $read, $workerBytes.Length - $read)
            if ($n -le 0) { break }
            $read += $n
        }
    }
    finally { $workerStream.Dispose() }
}
catch {
    throw "The INF the new statistics worker will read, $workerInf (the registry value Server with etc\synthesys.inf appended, as PhUtil derives it), could not be opened from here: $(Get-ExceptionText $_) The worker refuses to start without it. Check that the share is reachable and the file is there (this runbook is editing $infFile), then run this runbook again. Nothing was changed."
}
if ($read -ne $fileBytes.Length -or ([Convert]::ToBase64String($workerBytes) -cne [Convert]::ToBase64String($fileBytes))) {
    throw "The INF the new statistics worker will read, $workerInf (the registry value Server with etc\synthesys.inf appended, as PhUtil derives it), is not the file this runbook is editing, ${infFile}: their contents differ. Retiring legacy in one file while the worker reads another would leave the tenant with a logger reading the wrong configuration or none. Point the runbook at the worker's file (-InfPath or Noetica.Inf), or correct the registry value, then run this runbook again. Nothing was changed."
}
try { $sameFile = ((Get-FileIdentity $workerInf) -ceq (Get-FileIdentity $infFile)) }
catch { throw "Could not compare the INF the new statistics worker will read, $workerInf, with the one being edited, ${infFile}: $(Get-ExceptionText $_) Nothing was changed." }
if (-not $sameFile) {
    throw "The INF the new statistics worker will read, $workerInf (the registry value Server with etc\synthesys.inf appended, as PhUtil derives it), holds the same bytes as the INF this runbook is editing, ${infFile}, but is not the same file (Windows reports a different volume or file index): it is a copy. Retiring legacy in one file while the worker reads another would leave the tenant with a logger reading the wrong configuration. Point the runbook at the worker's file (-InfPath or Noetica.Inf), or correct the registry value, then run this runbook again. Nothing was changed."
}
Write-Host "The worker's INF, $workerInf, is the file being edited."
$registryParts = $registryServer.Split([char[]]'\', 4)
$registryHost = if ($registryParts.Count -gt 2) { $registryParts[2] } else { '' }
if ($registryHost -ceq $ServerName) {
    $localServerPath = Read-WorkerValue 'System' 'LocalServerPath'
    if ($null -eq $localServerPath) {
        $workerServerPath = $registryServer
        Write-Host "[System] LocalServerPath is not set: the worker's server path is the registry Server value, $workerServerPath."
    }
    else {
        if ([string]::IsNullOrWhiteSpace($localServerPath)) {
            throw "[System] LocalServerPath in $infFile is set but empty. PhUtil hands the new statistics worker an empty server path (an empty value is not the default), so it would poll Spool\CallLogger under its own folder, where nothing writes, and read Running while statistics and history pile up in the real spool. The legacy CallLogger would do the same at its next start. Set the path (or comment the line out for the registry Server value, $registryServer), then run this runbook again. Nothing was changed."
        }
        if ($localServerPath -notmatch '^([A-Za-z]:\\|\\\\[^\\])') {
            throw "[System] LocalServerPath in $infFile is '$localServerPath', not an absolute path (a drive or a UNC share). PhUtil hands it to the new statistics worker as it is, so the worker would poll Spool\CallLogger relative to its own folder, where nothing writes, and read Running while statistics and history pile up in the real spool. Set the full path (or comment the line out for the registry Server value, $registryServer), then run this runbook again. Nothing was changed."
        }
        $workerServerPath = $localServerPath
        Write-Host "[System] LocalServerPath is ${workerServerPath}: the worker's server path."
    }
}
else {
    if (-not $registryServer.StartsWith('\\', [StringComparison]::Ordinal)) {
        throw "The registry value Server under $SynthesysKeyPath is '$registryServer' and its server name does not match this machine's name ($ServerName) exactly, so PhUtil takes it as the new statistics worker's server path and requires a UNC path there (\\server\share\); it would throw and the worker would not start. Set Server to the share, or make MachineNameToUse match its server name, then run this runbook again. Nothing was changed."
    }
    $workerServerPath = $registryServer
    Write-Host "Registry Server ($registryServer) does not name this machine ($ServerName) exactly: the worker's server path is that UNC path."
}
# The server path must be a folder the worker can open, with the spool legacy has been reading under
# it. The worker creates its sub-folders under <server path>\Spool\CallLogger as it starts
# (StatisticsWorker), so a path naming a file or an unavailable drive or share stops it there, and a
# folder with no spool under it would start it on a fresh, empty spool while the real one fills. When
# the path is the registry Server value, it is the folder the worker's INF was just read from.
$workerRoot = if ($workerServerPath -ceq $registryServer) { Split-Path -Parent (Split-Path -Parent $workerInf) } else { $workerServerPath }
if (-not (Test-Path -LiteralPath $workerRoot -PathType Container)) {
    throw "The new statistics worker's server path, $workerServerPath, is not a folder that can be opened from here (a file, or a drive or share that is not available). The worker creates Spool\CallLogger sub-folders under it as it starts, so it would fail to start, and the legacy CallLogger would do the same at its next start. Correct [System] LocalServerPath in $infFile (or comment it out for the registry Server value, $registryServer), then run this runbook again. Nothing was changed."
}
$workerSpool = Join-Path $workerRoot 'Spool\CallLogger'
if (-not (Test-Path -LiteralPath $workerSpool -PathType Container)) {
    throw "The new statistics worker's server path, $workerServerPath, has no Spool\CallLogger folder under it, so it is not where the legacy CallLogger has been reading. The worker would create a fresh, empty spool there and read Running while statistics and history pile up in the real one. Correct [System] LocalServerPath in $infFile (or comment it out for the registry Server value, $registryServer), then run this runbook again. Nothing was changed."
}
# And it must be this installation, not another one with a spool of its own: its etc\synthesys.inf
# must be the INF being edited, the same file by volume and file index, not only the same bytes,
# so a copied installation is told apart from a local path and its share alias.
$rootInf = Join-Path $workerRoot 'etc\synthesys.inf'
try { $rootInfBytes = [System.IO.File]::ReadAllBytes($rootInf) }
catch {
    throw "The new statistics worker's server path, $workerServerPath, has a Spool\CallLogger folder but no readable etc\synthesys.inf ($rootInf): it is not this installation, so the worker would run on another spool while statistics and history pile up in the real one. Correct [System] LocalServerPath in $infFile (or comment it out for the registry Server value, $registryServer), then run this runbook again. Nothing was changed."
}
if ([Convert]::ToBase64String($rootInfBytes) -cne [Convert]::ToBase64String($fileBytes)) {
    throw "The new statistics worker's server path, $workerServerPath, is another installation: its etc\synthesys.inf differs from the INF this runbook is editing ($infFile). The worker would run on that installation's spool while statistics and history pile up in this one. Correct [System] LocalServerPath in $infFile (or comment it out for the registry Server value, $registryServer), then run this runbook again. Nothing was changed."
}
try { $sameInstallation = ((Get-FileIdentity $rootInf) -ceq (Get-FileIdentity $infFile)) }
catch { throw "Could not compare $rootInf with the INF being edited, ${infFile}: $(Get-ExceptionText $_) Nothing was changed." }
if (-not $sameInstallation) {
    throw "The new statistics worker's server path, $workerServerPath, is a copy of this installation: its etc\synthesys.inf holds the same bytes as the INF this runbook is editing ($infFile) but is not the same file (Windows reports a different volume or file index). The worker would run on that copy's spool while statistics and history pile up in this one. Correct [System] LocalServerPath in $infFile (or comment it out for the registry Server value, $registryServer), then run this runbook again. Nothing was changed."
}
Write-Host "The worker's spool will be $workerSpool."

# 3. An x64 release .NET 10 runtime where the worker's apphost will look: DOTNET_ROOT_X64 or
#    DOTNET_ROOT, the x64 install location the installer registers, then Program Files\dotnet. The
#    PATH is not consulted: it can point at an x86 or preview install the x64 worker cannot use.
#    The apphost runs with the Control Program's environment, not this runbook's, so the variables
#    are read twice, from this process and from the machine environment (what a service, and the
#    Control Program started at logon, inherits), and every host either chooses is checked. A
#    variable set for the Control Program's account alone is the one case this cannot see. The
#    InstallDotNet10 runbook installs the runtime; this only confirms it is there.
function Get-RegisteredDotnetHost([string]$Explicit) {
    # The host when no DOTNET_ROOT variable applies: -DotnetPath, else the registered x64 install,
    # else Program Files\dotnet.
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) { return $Explicit }
    try {
        $hive = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry32)
        try {
            $key = $hive.OpenSubKey('SOFTWARE\dotnet\Setup\InstalledVersions\x64')
            if ($null -ne $key) {
                try {
                    $location = [string]$key.GetValue('InstallLocation')
                    if (-not [string]::IsNullOrWhiteSpace($location)) { return (Join-Path $location $DotnetHostName) }
                }
                finally { $key.Close() }
            }
        }
        finally { $hive.Close() }
    }
    catch { }
    $programFiles = [Environment]::GetEnvironmentVariable('ProgramW6432')
    if ([string]::IsNullOrWhiteSpace($programFiles)) { $programFiles = $env:ProgramFiles }
    return (Join-Path $programFiles "dotnet\$DotnetHostName")
}
function Get-EnvironmentDotnetRoot([string]$Scope) {
    # The first of DOTNET_ROOT_X64, DOTNET_ROOT in the scope that names an existing folder, as the
    # apphost takes it; $null when neither does.
    foreach ($name in @('DOTNET_ROOT_X64', 'DOTNET_ROOT')) {
        $root = $null
        if ($Scope -eq 'process') { $root = [Environment]::GetEnvironmentVariable($name) }
        else {
            $item = Get-ItemProperty -LiteralPath $EnvironmentKeyPath -Name $name -ErrorAction SilentlyContinue
            if ($null -ne $item) { $root = [string]$item.$name }
        }
        if ($root -and (Test-Path -LiteralPath $root -PathType Container)) { return [PSCustomObject]@{ Name = $name; Root = $root } }
    }
    return $null
}
function Test-DotnetHost([string]$DotnetHost, [string]$ChosenBy) {
    if (-not (Test-Path -LiteralPath $DotnetHost -PathType Leaf)) {
        throw "dotnet was not found at $DotnetHost ($ChosenBy), so the .NET 10 runtime the new statistics worker needs is not where its apphost would look. Run the InstallDotNet10 runbook first. Nothing was changed."
    }
    $hostInfo = @(& $DotnetHost --info) -join "`n"
    if ($hostInfo -notmatch '(?m)^Host:\s*\n[ \t]+Version:[^\n]*\n[ \t]+Architecture:[ \t]+x64[ \t\r]*$') {
        throw "dotnet at $DotnetHost ($ChosenBy) did not report an x64 host. Install the x64 .NET 10 runtime (InstallDotNet10 runbook), then run this runbook again. Nothing was changed."
    }
    $runtimes = @(& $DotnetHost --list-runtimes | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) {
        throw "dotnet --list-runtimes failed (exit code $LASTEXITCODE) at $DotnetHost ($ChosenBy): $($runtimes -join ' ') Nothing was changed."
    }
    # A release runtime, 10.<minor>.<patch> with no prerelease suffix: a release build of the worker
    # does not roll forward onto a preview runtime by default.
    $netCore10 = @($runtimes | Where-Object { $_ -match '^Microsoft\.NETCore\.App 10\.\d+\.\d+ ' })
    if ($netCore10.Count -eq 0) {
        throw "No x64 release .NET 10 runtime (Microsoft.NETCore.App 10.x) is installed at $DotnetHost ($ChosenBy); it lists: $($runtimes -join '; '). Run the InstallDotNet10 runbook first. Nothing was changed."
    }
    Write-Host "Found $($netCore10[0]) at $DotnetHost ($ChosenBy)."
}

$registeredHost = Get-RegisteredDotnetHost $DotnetPath
$dotnetCandidates = @()
foreach ($scope in @(@{ Key = 'process'; Label = "this process's environment" }, @{ Key = 'machine'; Label = "the machine environment, which the Control Program's services inherit" })) {
    $envRoot = Get-EnvironmentDotnetRoot $scope.Key
    if ($null -ne $envRoot) {
        $dotnetCandidates += [PSCustomObject]@{ Path = (Join-Path $envRoot.Root $DotnetHostName); ChosenBy = "chosen by $($envRoot.Name) in $($scope.Label)" }
    }
    else {
        $dotnetCandidates += [PSCustomObject]@{ Path = $registeredHost; ChosenBy = "no DOTNET_ROOT variable in $($scope.Label), so the registered x64 install or Program Files" }
    }
}
$dotnetChecked = @{}
foreach ($candidate in $dotnetCandidates) {
    $candidateKey = $candidate.Path.ToLowerInvariant()
    if ($dotnetChecked.ContainsKey($candidateKey)) { continue }
    $dotnetChecked[$candidateKey] = $true
    Test-DotnetHost $candidate.Path $candidate.ChosenBy
}
# What the running Control Program inherited cannot be read from here, so the rule is stated: a
# DOTNET_ROOT variable set or changed since it started reaches the worker only after a restart.
$restartNote = "Prerequisite: the worker's apphost runs with the environment the Control Program had when it started. If DOTNET_ROOT_X64 or DOTNET_ROOT was set, changed or removed since, restart the Control Program (Synthesys Core Services) before deploying the new worker."
if (@($dotnetCandidates | Where-Object { $_.ChosenBy -like 'chosen by *' }).Count -gt 0) { Write-Warning $restartNote } else { Write-Host $restartNote }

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

# A line at or after the first Ctrl-Z is never read by the Control Program, and the deploy's
# registration script refuses a Ctrl-Z before the end of [System Services], so it is refused here too.
if ($ctrlZ -ge 0) {
    $sectionEnd = 0
    for ($i = 0; $i -le $services.End; $i++) { $sectionEnd += $lines[$i].Text.Length + $lines[$i].Ending.Length }
    if ($ctrlZ -lt $sectionEnd) {
        throw "INF file ${infFile} holds a Ctrl-Z byte (0x1A) before the end of [$servicesSection]. The Control Program reads the file in text mode and stops at that byte, so the deploy's registration script refuses the file and the new worker could not be registered. Remove the byte, then run this runbook again. Nothing was changed."
    }
}

$legacyLines = @(Get-ServiceLines $lines $services $legacyExecutable)
$newExecutable = 'StartCallLogger.bat'
$newLines = @(Get-ServiceLines $lines $services $newExecutable)
$newEntries = @(Get-EntriesByExecutable $ServicesManagerPath $newExecutable)

# A third program registered under the service name CallLogger (neither CallLogger.exe nor
# StartCallLogger.bat) is a name clash the deploy's registration script refuses, so retiring legacy
# beside it would leave the tenant with no logger, and on a retired tenant it means the cutover is
# not what it looks like. Refused before anything is stopped, naming the registration to correct.
$serviceName = 'CallLogger'
$knownExecutables = @($legacyExecutable, $newExecutable)
$conflictLines = @(Get-ConflictingNameLines $lines $services $serviceName $knownExecutables)
$conflictEntries = @(Get-ConflictingNameEntries $ServicesManagerPath $serviceName $knownExecutables)
if ($conflictLines.Count -gt 0 -or $conflictEntries.Count -gt 0) {
    $what = @()
    foreach ($i in $conflictLines) { $what += "line $($i + 1) of the INF: $($lines[$i].Text.Trim($trimChars))" }
    foreach ($entry in $conflictEntries) { $what += "Control Program entry $($entry.Id): $($entry.Executable) ($($entry.Status))" }
    throw "Another program is registered under the service name $serviceName in ${infFile}: $($what -join '; '). The deploy's registration script refuses a second service of that name, so the new worker could not be registered. Comment that line out or rename the service by hand, reload the services, then run this runbook again. Nothing was changed."
}

# The ';' this runbook adds makes the legacy line one byte longer. Past 1,023 bytes the Control
# Program would read it as two lines and the deploy's registration script would refuse the file.
foreach ($i in $legacyLines) {
    if ($lines[$i].Text.Length + 1 -gt 1023) {
        throw "Line $($i + 1) of INF file ${infFile}, the legacy $legacyExecutable line, is $($lines[$i].Text.Length) bytes long. With the ';' this runbook adds it would pass the 1,023 bytes the Control Program reads of a line at a time, and the deploy's registration script would refuse the file. Shorten that line, then run this runbook again. Nothing was changed."
    }
}

# Each server in [Servers] (ServerN, NoServers read as atoi reads it) loads [<ServerN> System
# Services] on itself, with the header spelt as ServerN spells it (ServiceManager.cpp,
# LoadServiceList), and no other such section. This runbook edits only [System Services], so an
# active CallLogger line of either kind in any of those sections is refused by name: on this machine
# it would start CallLogger again on the next reload; on another server it is a CallLogger the
# runbook cannot stop from here, which would go on reading the same spool beside the new worker.
# Each is looked up by the Control Program's rule (LookupServiceSection), from the text before any
# Ctrl-Z, so a section no Control Program reads is not refused.
$serverSpellings = New-Object System.Collections.Generic.List[string]
$serverCount = 0
$noServers = Get-ControlProgramProp $cpLines 'Servers' 'NoServers'
if ($null -ne $noServers -and $noServers -match '^[ \t]*([+-]?\d+)') { $serverCount = [int]$matches[1] }
for ($n = 1; $n -le $serverCount; $n++) {
    $spelling = Get-ControlProgramProp $cpLines 'Servers' "Server$n"
    if ([string]::IsNullOrEmpty($spelling)) { continue }
    if (-not $serverSpellings.Contains($spelling)) { $serverSpellings.Add($spelling) }
}
foreach ($spelling in $serverSpellings) {
    $serverSection = Find-ServicesSection $cpLines "$spelling $servicesSection"
    if ($null -eq $serverSection) { continue }
    $thisMachine = [string]::Equals($spelling, $ServerName, [StringComparison]::OrdinalIgnoreCase)
    foreach ($executable in @($legacyExecutable, $newExecutable)) {
        if (@(Get-ServiceLines $cpLines $serverSection $executable).Count -eq 0) { continue }
        if ($thisMachine) {
            throw "[$spelling $servicesSection] in $infFile has an active $executable line. This runbook edits only [$servicesSection], and a server-specific entry would start CallLogger again on the next reload. Comment that line out or move it to [$servicesSection] by hand, reload the services, then run this runbook again. Nothing was changed."
        }
        throw "[$spelling $servicesSection] in $infFile has an active $executable line: the Control Program on $spelling runs a CallLogger of its own, which this runbook cannot stop from here and which would go on reading the same spool beside the new worker. Comment that line out and reload the services on $spelling by hand, then run this runbook again. Nothing was changed."
    }
    # A third program under the CallLogger name in this machine's own section is the same name
    # clash as in [System Services]: the Control Program here loads it on the reload this runbook
    # requests, and the deploy's registration script then refuses the duplicate name in the service
    # list, so legacy would be retired with no new worker to follow. It is not yet in the list when
    # the section was edited after the last reload, which is why the list check above cannot catch
    # it. Another server's section loads on that server only, so a clash there does not reach the
    # list the deploy reads on this machine.
    if (-not $thisMachine) { continue }
    $sectionConflicts = @(Get-ConflictingNameLines $cpLines $serverSection $serviceName $knownExecutables)
    if ($sectionConflicts.Count -gt 0) {
        $what = @($sectionConflicts | ForEach-Object { "line $($_ + 1) of the INF: $($cpLines[$_].Text.Trim($trimChars))" })
        throw "Another program is registered under the service name $serviceName in [$spelling $servicesSection] of ${infFile}: $($what -join '; '). The Control Program on this machine loads that section on the reload this runbook requests, and the deploy's registration script refuses a second service of that name, so the new worker could not be registered. Comment that line out or rename the service by hand, reload the services, then run this runbook again. Nothing was changed."
    }
}

if ($legacyLines.Count -eq 0) {
    Write-Host "No active $legacyExecutable line in [$servicesSection] of ${infFile}: the legacy CallLogger is already retired."
    $stale = @(Get-LegacyEntries $ServicesManagerPath)
    if ($stale.Count -eq 0) {
        if (Test-CallLoggerRunning) {
            # The cutover is only taken as complete when the new worker is in place in full: an
            # active StartCallLogger.bat line in [System Services], so the Control Program can start
            # it after a restart, and that entry reported Running. Running alone comes from the
            # window title, which legacy shares, and the mutex is held by whichever CallLogger runs,
            # so without the line neither proves the holder is the new worker: after a partial
            # deployment, or a legacy started by hand, legacy can hold the mutex instead. Who holds
            # it is then for the operator to check by process path. Exactly one line and one
            # Running entry: the deploy registers one and refuses a second, so more than one is a
            # hand edit to correct before the state can be called complete.
            $runningNew = @($newEntries | Where-Object { [string]::Equals($_.Status, 'Running', [StringComparison]::OrdinalIgnoreCase) })
            if ($newLines.Count -ne 1 -or $newEntries.Count -ne 1 -or $runningNew.Count -ne 1) {
                throw "A CallLogger process holds the $MutexName mutex, but the Control Program lists no legacy CallLogger and the new worker is not in place as exactly one service ($($newLines.Count) active $newExecutable line(s) in [$servicesSection], $($newEntries.Count) Control Program entry/entries, $($runningNew.Count) Running; one of each is expected): a legacy CallLogger is running outside the Control Program, the holder cannot be told apart, or the worker is registered twice. Check with Get-Process CallLogger | Select-Object Path: stop a legacy one (under the Synthesys server folder) by hand, deploy or start the new worker through the Control Program, or remove a duplicate $newExecutable line and reload, then run this runbook again. Nothing was changed."
            }
            Write-Host "The new worker's one $newExecutable line is active, its entry is Running and it holds the mutex: the cutover is complete. Nothing to do."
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
    Write-Warning "No service with executable $legacyExecutable is listed under ${ServicesManagerPath}: the Control Program is running but does not manage that line (its service list may predate it). Continuing: the new worker's Global\CallLogger mutex keeps the two from running together, and the reload below re-reads the INF."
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
