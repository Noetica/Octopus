<#
.SYNOPSIS
    Tests for Scripts\Runbooks\RemoveLegacyCallLogger.ps1.

.DESCRIPTION
    Every case runs the runbook against a fresh temp folder holding its own synthesys.inf and a fake
    dotnet, and against its own registry keys under HKCU, never the live C:\Synthesys or the HKLM
    keys. A background job stands in for the Control Program: it takes requests from the ControlPanel
    key, marks a stopped service Stopped in the ServicesManager key, drops the legacy entry on a
    reload, holds the CallLogger mutex (a Local\ name per site) while legacy "runs", writes TOD
    after every check as the real one does, and logs each request it took. The fixture's
    ControlPanel key carries a TOD value from the start (a Control Program leaves its last one
    behind), except where a test removes it. The identical copy of Write-InfFileSafely is checked by
    Tests\Write-InfFileSafely.Tests.ps1.

        powershell -NoProfile -File .\Tests\RemoveLegacyCallLogger.Tests.ps1
        pwsh       -NoProfile -File .\Tests\RemoveLegacyCallLogger.Tests.ps1

    Windows only (registry). Exits 0 when every case passes, 1 otherwise. Pure ASCII.
#>

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $root 'Scripts\Runbooks\RemoveLegacyCallLogger.ps1'
. (Join-Path $PSScriptRoot 'InfTestHelpers.ps1')

function Pass([string]$Name) { $script:passes++; Write-Host "PASS  $Name" -ForegroundColor Green }
function Fail([string]$Name, [string]$Detail) { $script:failures++; Write-Host "FAIL  $Name" -ForegroundColor Red; if ($Detail) { Write-Host "      $Detail" } }
function Check([string]$Name, [bool]$Condition, [string]$Detail) { if ($Condition) { Pass $Name } else { Fail $Name $Detail } }

function Test-SameBytes([byte[]]$A, [byte[]]$B) {
    return ([Convert]::ToBase64String($A) -ceq [Convert]::ToBase64String($B))
}

$registryRoot = 'HKCU:\Software\NoeticaTests\RemoveLegacyCallLogger'

# The runtime check reads DOTNET_ROOT_X64 / DOTNET_ROOT from this process: cleared for the run so a
# developer's own setting does not reach the cases, and put back at the end.
$savedDotnetRoots = @{}
foreach ($name in @('DOTNET_ROOT_X64', 'DOTNET_ROOT')) {
    $savedDotnetRoots[$name] = [Environment]::GetEnvironmentVariable($name)
    [Environment]::SetEnvironmentVariable($name, $null)
}

# ServicesManager values are Name,Description,Executable,Priority,Running, one per service id.
$legacyId = '6f1c2b3a-1111-4111-8111-000000000001'
$newId = '6f1c2b3a-2222-4222-8222-000000000002'
$otherId = '6f1c2b3a-3333-4333-8333-000000000003'
$legacyValue = 'CallLogger,Populates the Phoenix_Statistics table with all calls and CTI actions,CallLogger.exe,40,Running'
$newValue = 'CallLogger,CallLogger,StartCallLogger.bat,30,Running'
$otherValue = 'HistoryLogger,Writes CRM history, with a comma,HistoryLogger.exe,40,Running'

$runtime10 = 'Microsoft.NETCore.App 10.0.1 [C:\Program Files\dotnet\shared\Microsoft.NETCore.App]'
$runtime10Preview = 'Microsoft.NETCore.App 10.0.0-rc.2.25502.107 [C:\Program Files\dotnet\shared\Microsoft.NETCore.App]'
$runtime8 = 'Microsoft.NETCore.App 8.0.22 [C:\Program Files\dotnet\shared\Microsoft.NETCore.App]'

function New-FakeDotnet([string]$Folder, [string[]]$Runtimes, [string]$Architecture = 'x64') {
    # A dotnet.cmd in $Folder that lists $Runtimes and reports an $Architecture host.
    $dotnet = Join-Path $Folder 'dotnet.cmd'
    $cmd = @('@echo off', 'if "%1"=="--info" goto info') + @($Runtimes | ForEach-Object { "echo $_" })
    $cmd += @('exit /b 0', ':info', 'echo Host:', 'echo   Version: 10.0.1', "echo   Architecture: $Architecture")
    [System.IO.File]::WriteAllLines($dotnet, [string[]]$cmd, [System.Text.Encoding]::ASCII)
    return $dotnet
}

function New-Site {
    # A temp folder with synthesys.inf holding $InfBytes and a fake dotnet that lists $Runtimes, plus
    # registry keys under HKCU holding $Services (id -> value) and a ControlPanel key holding a TOD
    # value (none with -NoTod: a Control Program that never ran there).
    param([byte[]]$InfBytes, [hashtable]$Services, [string[]]$Runtimes, [switch]$NoServicesKey, [string]$DotnetFolder = '', [string]$Architecture = 'x64', [switch]$NoTod)
    if ($null -eq $Services) { $Services = @{ $legacyId = $legacyValue; $otherId = $otherValue } }
    if ($null -eq $Runtimes) { $Runtimes = @($runtime8, $runtime10) }
    $id = [guid]::NewGuid().ToString('N')
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) "calllogger-$id"
    New-Item -ItemType Directory -Path $dir | Out-Null
    # The site stands in for the server folder: etc\synthesys.inf and Spool\CallLogger under it, as
    # on a tenant, so the worker's server path resolves to the site.
    New-Item -ItemType Directory -Path (Join-Path $dir 'etc') | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dir 'Spool\CallLogger') | Out-Null
    $inf = Join-Path $dir 'etc\synthesys.inf'
    [System.IO.File]::WriteAllBytes($inf, $InfBytes)
    $dotnetDir = $dir
    if ($DotnetFolder) {
        $dotnetDir = Join-Path $dir $DotnetFolder
        New-Item -ItemType Directory -Path $dotnetDir -Force | Out-Null
    }
    $dotnet = New-FakeDotnet $dotnetDir $Runtimes $Architecture
    $key = "$registryRoot\$id"
    $control = "$key\ControlPanel"
    $servicesKey = "$key\ServicesManager"
    New-Item -Path $control -Force | Out-Null
    # PhUtil takes the worker's server path from the registry Server value (the typical INF names
    # the same server in [System] Server).
    New-ItemProperty -LiteralPath $key -Name 'Server' -Value '\\TESTSRV\Synthesys\' -PropertyType String | Out-Null
    if (-not $NoTod) { New-ItemProperty -LiteralPath $control -Name 'TOD' -Value '09:00:00' -PropertyType String | Out-Null }
    if (-not $NoServicesKey) {
        New-Item -Path $servicesKey -Force | Out-Null
        foreach ($entry in $Services.GetEnumerator()) {
            New-ItemProperty -LiteralPath $servicesKey -Name $entry.Key -Value $entry.Value -PropertyType String | Out-Null
        }
    }
    return [PSCustomObject]@{
        Dir      = $dir
        Inf      = $inf
        Dotnet   = $dotnet
        Key      = $key
        Control  = $control
        Services = $servicesKey
        Log      = Join-Path $dir 'requests.log'
        Mutex    = "Local\NoeticaTest-CallLogger-$id"
    }
}

function Remove-Site($Site) {
    Remove-Item -LiteralPath $Site.Dir -Recurse -Force
    Remove-Item -Path $Site.Key -Recurse -Force
}

function Get-ServiceValue($Site, [string]$Id) {
    $item = Get-ItemProperty -LiteralPath $Site.Services -Name $Id -ErrorAction SilentlyContinue
    if ($null -eq $item) { return $null }
    return [string]$item.$Id
}

function Get-Requests($Site) {
    # The requests the fake Control Program took, in order.
    Start-Sleep -Milliseconds 300
    if (-not (Test-Path -LiteralPath $Site.Log)) { return @() }
    return @(Get-Content -LiteralPath $Site.Log)
}

function Get-OtherFiles($Site) {
    # Names in the site folder other than the fixtures (staging or backup files left behind).
    return @(Get-ChildItem -LiteralPath (Split-Path -Parent $Site.Inf) -Force -File | Where-Object { $_.Name -ne 'synthesys.inf' } | ForEach-Object Name)
}

function Start-FakeControlProgram {
    # Behaviour: Normal takes every request, marks a stopped service Stopped and drops the legacy
    # entry on a reload, as the real Control Program does when it re-reads the INF. IgnoreStop never
    # takes a Stop request. TakeButNoStop takes it without changing the status. NoReload never takes
    # ReloadServices. ReloadKeepsLegacy takes the reload but keeps the legacy entry listed.
    # Mutex: UntilStop holds the site's CallLogger mutex, as a running legacy does, and lets go when
    # it takes a Stop or drops the legacy entry on a reload; Forever never lets go; None never holds it.
    param($Site, [string]$Behaviour = 'Normal', [string]$Mutex = 'UntilStop')
    return Start-Job -ArgumentList $Site.Services, $Site.Control, $Site.Log, $Behaviour, 60, $Site.Mutex, $Mutex -ScriptBlock {
        param($services, $control, $log, $behaviour, $seconds, $mutexName, $mutexMode)
        $held = $null
        if ($mutexMode -ne 'None') { $held = New-Object System.Threading.Mutex($false, $mutexName) }
        $end = (Get-Date).AddSeconds($seconds)
        $tick = 0
        while ((Get-Date) -lt $end) {
            $item = Get-ItemProperty -LiteralPath $control -Name 'Request' -ErrorAction SilentlyContinue
            if ($null -ne $item) {
                $request = [string]$item.Request
                $take = $true
                if ($request -like 'Stop:*') {
                    if ($behaviour -eq 'IgnoreStop') { $take = $false }
                    elseif ($behaviour -ne 'TakeButNoStop') {
                        $id = $request.Substring(5)
                        $entry = Get-ItemProperty -LiteralPath $services -Name $id -ErrorAction SilentlyContinue
                        if ($null -ne $entry) {
                            $value = [string]$entry.$id
                            $cut = $value.LastIndexOf(',')
                            Set-ItemProperty -LiteralPath $services -Name $id -Value ($value.Substring(0, $cut + 1) + 'Stopped')
                        }
                        if ($mutexMode -eq 'UntilStop' -and $null -ne $held) { $held.Dispose(); $held = $null }
                    }
                }
                elseif ($request -eq 'ReloadServices') {
                    if ($behaviour -eq 'NoReload') { $take = $false }
                    elseif ($behaviour -ne 'ReloadKeepsLegacy' -and (Test-Path -LiteralPath $services)) {
                        $all = Get-ItemProperty -LiteralPath $services
                        foreach ($property in $all.PSObject.Properties) {
                            if ($property.Name -like 'PS*') { continue }
                            $fields = ([string]$property.Value).Split(',')
                            if ($fields.Count -ge 5 -and $fields[$fields.Count - 3].Trim() -ieq 'CallLogger.exe') {
                                Remove-ItemProperty -LiteralPath $services -Name $property.Name
                                if ($mutexMode -eq 'UntilStop' -and $null -ne $held) { $held.Dispose(); $held = $null }
                            }
                        }
                    }
                }
                if ($take) {
                    Add-Content -LiteralPath $log -Value $request -Encoding Ascii
                    Remove-ItemProperty -LiteralPath $control -Name 'Request'
                }
            }
            $tick++
            Set-ItemProperty -LiteralPath $control -Name 'TOD' -Value ((Get-Date).ToString('HH:mm:ss') + ".$tick")
            Start-Sleep -Milliseconds 100
        }
        if ($null -ne $held) { $held.Dispose() }
    }
}

function Invoke-Runbook {
    # Runs the runbook on $Site with a fake Control Program (unless -NoControlProgram). Returns the
    # error, or $null on success, and the warnings.
    # -ResolveServerName leaves -ServerName out, so the runbook reads MachineNameToUse from the
    # site's key (-SynthesysKeyPath) as it reads the live one.
    param($Site, [string]$Behaviour = 'Normal', [string]$Mutex = 'UntilStop', [switch]$WhatIf, [switch]$UseOctopusVariable, [int]$Timeout = 20, [string]$DotnetPath, [switch]$NoControlProgram, [switch]$ResolveServerName, [hashtable]$Extra = @{})
    if (-not $DotnetPath) { $DotnetPath = $Site.Dotnet }
    $job = $null
    if (-not $NoControlProgram) { $job = Start-FakeControlProgram $Site $Behaviour $Mutex }
    # The runbook reads the Synthesys key for MachineNameToUse (with -ResolveServerName) and for
    # Server; the site's key stands in for the live one.
    # -WorkerInfPath: the site's registry Server names a share that does not exist, so the file
    # PhUtil would derive from it is given outright.
    $server = @{ ServerName = 'TESTSRV'; SynthesysKeyPath = $Site.Key; WorkerInfPath = $Site.Inf }
    if ($ResolveServerName) { $server = @{ SynthesysKeyPath = $Site.Key; WorkerInfPath = $Site.Inf } }
    foreach ($name in $Extra.Keys) { $server[$name] = $Extra[$name] }
    $err = $null
    $warnings = @()
    try {
        if ($UseOctopusVariable) {
            $OctopusParameters = @{ 'Noetica.Inf' = $Site.Inf }
            & $scriptPath -ServicesManagerPath $Site.Services -ControlPanelPath $Site.Control -DotnetPath $DotnetPath -MutexName $Site.Mutex @server -StopTimeoutSeconds $Timeout -WarningVariable warnings -WarningAction SilentlyContinue 6>$null | Out-Null
        }
        else {
            & $scriptPath -InfPath $Site.Inf -ServicesManagerPath $Site.Services -ControlPanelPath $Site.Control -DotnetPath $DotnetPath -MutexName $Site.Mutex @server -StopTimeoutSeconds $Timeout -WhatIf:$WhatIf -WarningVariable warnings -WarningAction SilentlyContinue 6>$null | Out-Null
        }
    }
    catch { $err = $_ }
    finally {
        if ($null -ne $job) { Stop-Job -Job $job; Remove-Job -Job $job -Force }
    }
    return [PSCustomObject]@{ Error = $err; Warnings = @($warnings | ForEach-Object { "$_" }) }
}

function New-Inf {
    # An INF in the tenant shape: [System], [CallLogger] and [System Services] with the given lines.
    param([string[]]$System, [string[]]$CallLogger, [string[]]$Services, [string]$Ending = "`r`n")
    $parts = @()
    if ($null -ne $System) { $parts += '[System]', $Ending; foreach ($l in $System) { $parts += $l, $Ending }; $parts += $Ending }
    if ($null -ne $CallLogger) { $parts += '[CallLogger]', $Ending; foreach ($l in $CallLogger) { $parts += $l, $Ending }; $parts += $Ending }
    if ($null -ne $Services) { $parts += '[System Services]', $Ending; foreach ($l in $Services) { $parts += $l, $Ending } }
    return ConvertTo-Bytes $parts
}

$legacyLine = 'CallLogger.exe,CallLogger,Populates the Phoenix_Statistics table with all calls and CTI actions,40'
$newLine = 'StartCallLogger.bat,CallLogger,CallLogger,30'
$telephonyLine = 'Telephony.exe,Telephony,Telephony engine,10'
$historyLine = 'HistoryLogger.exe,HistoryLogger,Writes CRM history,40'
# [System] Server names the primary server's share; the Control Program reads [System Services]
# only on the machine it names, and the tests run as TESTSRV.
$serverLine = 'Server=\\TESTSRV\Synthesys\'
$systemLines = @('TenantName=Contoso', $serverLine, 'HybridDialler=no')
$callLoggerLines = @(';InsertMethod=BulkFiles', 'BulkLockTimeout=30000')

$typical = New-Inf $systemLines $callLoggerLines @($telephonyLine, $legacyLine, $historyLine)
$typicalAfter = New-Inf $systemLines $callLoggerLines @($telephonyLine, ";$legacyLine", $historyLine)

Write-Host "RemoveLegacyCallLogger tests under PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

# 1. A typical tenant: the legacy service is stopped, its line commented out, the services reloaded
#    and the Control Program no longer lists the legacy entry.
$site = New-Site $typical
$r = Invoke-Runbook $site
Check 'Typical: runs without error' ($null -eq $r.Error) "$($r.Error)"
Assert-Bytes 'Typical: only the legacy line is commented out, every other byte kept' $typicalAfter ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $null })
$requests = Get-Requests $site
Check 'Typical: Stop for the legacy id, then ReloadServices' (($requests -join '|') -eq "Stop:$legacyId|ReloadServices") "$($requests -join ', ')"
Check 'Typical: the legacy entry is gone after the reload, the other is untouched' ($null -eq (Get-ServiceValue $site $legacyId) -and (Get-ServiceValue $site $otherId) -eq $otherValue)
Check 'Typical: no staging or backup file left' ((Get-OtherFiles $site).Count -eq 0) "$((Get-OtherFiles $site) -join ', ')"
Check 'Typical: no warnings' ($r.Warnings.Count -eq 0) "$($r.Warnings -join ' | ')"
Remove-Site $site

# 2. A retired tenant: nothing happens, nothing is requested. If the Control Program still lists the
#    legacy entry (an earlier reload did not complete), only a reload is requested.
$site = New-Site $typicalAfter -Services @{ $otherId = $otherValue }
$infTime = (Get-Item -LiteralPath $site.Inf).LastWriteTimeUtc
$r = Invoke-Runbook $site -Mutex None
Check 'Retired: runs without error' ($null -eq $r.Error) "$($r.Error)"
Check 'Retired: INF not rewritten' ((Get-Item -LiteralPath $site.Inf).LastWriteTimeUtc -eq $infTime -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter))
Check 'Retired: no request sent' ((Get-Requests $site).Count -eq 0) "$((Get-Requests $site) -join ', ')"
Remove-Site $site
$site = New-Site $typicalAfter
$r = Invoke-Runbook $site
Check 'Retired, stale entry: runs without error' ($null -eq $r.Error) "$($r.Error)"
Check 'Retired, stale entry: only a reload is requested and the entry is gone' (((Get-Requests $site) -join '|') -eq 'ReloadServices' -and $null -eq (Get-ServiceValue $site $legacyId) -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter)) "$((Get-Requests $site) -join ', ')"
Remove-Site $site
$site = New-Site $typicalAfter
$r = Invoke-Runbook $site -WhatIf
Check 'Retired, stale entry, WhatIf: nothing requested, entry kept' ($null -eq $r.Error -and (Get-Requests $site).Count -eq 0 -and (Get-ServiceValue $site $legacyId) -eq $legacyValue) "$($r.Error)"
Remove-Site $site
# After cutover the new worker holds the mutex: a no-op, but only when it is in place in full (its
# StartCallLogger.bat line active in the INF and its entry Running). A Running entry without the
# INF line proves nothing (Running is the window title, which legacy shares) and the Control Program
# could not restart the worker: refused with the process-path check. A held mutex with no new entry
# is an unregistered legacy process: refused.
$cutOver = New-Inf $systemLines $callLoggerLines @($telephonyLine, ";$legacyLine", $newLine, $historyLine)
$site = New-Site $cutOver -Services @{ $newId = $newValue; $otherId = $otherValue }
$heldByTest = New-Object System.Threading.Mutex($false, $site.Mutex)
$r = Invoke-Runbook $site -Mutex None -NoControlProgram
$heldByTest.Dispose()
Check 'Retired, new worker in place and running: no-op' ($null -eq $r.Error -and (Get-Requests $site).Count -eq 0 -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $cutOver)) "$($r.Error)"
Remove-Site $site
$site = New-Site $typicalAfter -Services @{ $newId = $newValue; $otherId = $otherValue }
$heldByTest = New-Object System.Threading.Mutex($false, $site.Mutex)
$r = Invoke-Runbook $site -Mutex None -NoControlProgram
$heldByTest.Dispose()
Check 'Retired, new entry Running but no INF line, mutex held: fails naming the process check' ($null -ne $r.Error -and "$($r.Error)" -like '*not in place as exactly one service*0 active StartCallLogger.bat line(s)*' -and "$($r.Error)" -like '*Get-Process CallLogger*') "$($r.Error)"
Check 'Retired, new entry Running but no INF line: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
# Two active new lines and two Running entries: registered twice (a hand edit; the deploy refuses a
# second line), so not a completed cutover either.
$twice = New-Inf $systemLines $callLoggerLines @($telephonyLine, ";$legacyLine", $newLine, $newLine, $historyLine)
$secondNewId = '6f1c2b3a-4444-4444-8444-000000000004'
$stoppedNewForMixed = $newValue.Substring(0, $newValue.LastIndexOf(',') + 1) + 'Stopped'
$site = New-Site $twice -Services @{ $newId = $newValue; $secondNewId = $newValue; $otherId = $otherValue }
$heldByTest = New-Object System.Threading.Mutex($false, $site.Mutex)
$r = Invoke-Runbook $site -Mutex None -NoControlProgram
$heldByTest.Dispose()
Check 'Retired, new worker registered twice: fails naming the duplicate' ($null -ne $r.Error -and "$($r.Error)" -like '*2 active StartCallLogger.bat line(s)*2 Running*' -and "$($r.Error)" -like '*remove a duplicate*') "$($r.Error)"
Check 'Retired, new worker registered twice: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $twice) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
# One INF line but two Control Program entries, one Running and one Stopped: the service list is
# ambiguous (the deploy refuses it too), so not complete either.
$site = New-Site $cutOver -Services @{ $newId = $newValue; $secondNewId = $stoppedNewForMixed; $otherId = $otherValue }
$heldByTest = New-Object System.Threading.Mutex($false, $site.Mutex)
$r = Invoke-Runbook $site -Mutex None -NoControlProgram
$heldByTest.Dispose()
Check 'Retired, one Running and one Stopped new entry: fails naming the counts' ($null -ne $r.Error -and "$($r.Error)" -like '*1 active StartCallLogger.bat line(s)*2 Control Program entry/entries, 1 Running*') "$($r.Error)"
Check 'Retired, one Running and one Stopped new entry: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $cutOver) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site

# 2b. A third program registered under the service name CallLogger (neither executable): the deploy
#     refuses that name clash, so the runbook refuses it first, before the stop on a live tenant and
#     on a retried one, naming the registration.
$otherNamedLine = 'Other.bat,CallLogger,Alternate,30'
$otherNamedId = '6f1c2b3a-5555-4555-8555-000000000005'
$otherNamedValue = 'CallLogger,Alternate,Other.bat,30,Running'
$in = New-Inf $systemLines $callLoggerLines @($telephonyLine, $legacyLine, $otherNamedLine, $historyLine)
$site = New-Site $in -Services @{ $legacyId = $legacyValue; $otherNamedId = $otherNamedValue; $otherId = $otherValue }
$r = Invoke-Runbook $site
Check 'Third CallLogger-named service, live tenant: refused naming it' ($null -ne $r.Error -and "$($r.Error)" -like '*Another program is registered under the service name CallLogger*Other.bat,CallLogger,Alternate,30*' -and "$($r.Error)" -like "*$otherNamedId*" -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check 'Third CallLogger-named service, live tenant: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$in = New-Inf $systemLines $callLoggerLines @($telephonyLine, ";$legacyLine", $newLine, $otherNamedLine, $historyLine)
$site = New-Site $in -Services @{ $newId = $newValue; $otherNamedId = $otherNamedValue; $otherId = $otherValue }
$heldByTest = New-Object System.Threading.Mutex($false, $site.Mutex)
$r = Invoke-Runbook $site -Mutex None -NoControlProgram
$heldByTest.Dispose()
Check 'Third CallLogger-named service, retired tenant: refused, not a completed cutover' ($null -ne $r.Error -and "$($r.Error)" -like '*Another program is registered under the service name CallLogger*') "$($r.Error)"
Check 'Third CallLogger-named service, retired tenant: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$site = New-Site $typicalAfter -Services @{ $otherId = $otherValue }
$heldByTest = New-Object System.Threading.Mutex($false, $site.Mutex)
$r = Invoke-Runbook $site -Mutex None -NoControlProgram
$heldByTest.Dispose()
Check 'Retired, unregistered legacy running: fails' ($null -ne $r.Error -and "$($r.Error)" -like '*running outside the Control Program*') "$($r.Error)"
Remove-Site $site
$site = New-Site $typicalAfter
$r = Invoke-Runbook $site -Behaviour Normal -Mutex Forever -Timeout 3
Check 'Retired, stale entry, process never exits: fails' ($null -ne $r.Error -and "$($r.Error)" -like '*still holds*') "$($r.Error)"
Remove-Site $site
# A configured but not Running replacement does not prove who holds the mutex: an INF line alone,
# or a Stopped entry, is refused.
$stoppedNew = $newValue.Substring(0, $newValue.LastIndexOf(',') + 1) + 'Stopped'
$site = New-Site $typicalAfter -Services @{ $newId = $stoppedNew; $otherId = $otherValue }
$heldByTest = New-Object System.Threading.Mutex($false, $site.Mutex)
$r = Invoke-Runbook $site -Mutex None -NoControlProgram
$heldByTest.Dispose()
Check 'Retired, new entry Stopped but mutex held: fails' ($null -ne $r.Error -and "$($r.Error)" -like '*not in place as exactly one service*0 Running*') "$($r.Error)"
Remove-Site $site
$in = New-Inf $systemLines $callLoggerLines @($telephonyLine, $newLine, ";$legacyLine", $historyLine)
$site = New-Site $in -Services @{ $otherId = $otherValue }
$heldByTest = New-Object System.Threading.Mutex($false, $site.Mutex)
$r = Invoke-Runbook $site -Mutex None -NoControlProgram
$heldByTest.Dispose()
Check 'Retired, new INF line only but mutex held: fails' ($null -ne $r.Error -and "$($r.Error)" -like '*not in place as exactly one service*0 Running*') "$($r.Error)"
Remove-Site $site

# 3. InsertMethod: only an unset, blank or BulkClass tenant is cut over. Quotes are stripped as
#    GetPrivateProfileString strips them.
foreach ($case in @('InsertMethod=BulkFiles', 'insertmethod = InsertStatement', 'InsertMethod=Foo', 'InsertMethod="BulkFiles"')) {
    $in = New-Inf $systemLines @($case, 'BulkLockTimeout=30000') @($legacyLine)
    $site = New-Site $in
    $r = Invoke-Runbook $site
    Check "InsertMethod refused ($case): fails naming the value" ($null -ne $r.Error -and "$($r.Error)" -like '*InsertMethod is*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
    Check "InsertMethod refused ($case): INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
    Remove-Site $site
}
foreach ($case in @(@('InsertMethod=bulkclass'), @('InsertMethod='), @('InsertMethod="BulkClass"'), @(';InsertMethod=InsertStatement'), $null)) {
    $label = if ($null -eq $case) { 'no [CallLogger] section' } else { $case[0] }
    $in = New-Inf $systemLines $case @($legacyLine)
    $expected = New-Inf $systemLines $case @(";$legacyLine")
    $site = New-Site $in
    $r = Invoke-Runbook $site
    Check "InsertMethod accepted ($label): line commented out" ($null -eq $r.Error -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $expected)) "$($r.Error)"
    Remove-Site $site
}
# The value is read as the worker reads it: a first [CallLogger] hidden behind a UTF-8 BOM is not the
# one GetPrivateProfileString returns, so a later [CallLogger] with BulkFiles is what counts.
$bom = [byte[]](0xEF, 0xBB, 0xBF)
$in = ConvertTo-Bytes (@($bom) + @('[CallLogger]', $CRLF, 'InsertMethod=BulkClass', $CRLF, $CRLF, '[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, $CRLF, '[CallLogger]', $CRLF, 'InsertMethod=BulkFiles', $CRLF, $CRLF, '[System Services]', $CRLF, $legacyLine, $CRLF))
$site = New-Site $in
$r = Invoke-Runbook $site
Check 'InsertMethod read as the worker reads it (BOM-hidden first section, BulkFiles in the second): refused' ($null -ne $r.Error -and "$($r.Error)" -like "*InsertMethod is 'BulkFiles'*" -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check 'InsertMethod read as the worker reads it: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
# A literal value equal to the runbook's own missing-key fallback is still a value, not a missing key.
foreach ($case in @(@{ Line = 'InsertMethod=<<not set>>'; Text = "*InsertMethod is '<<not set>>'*" }, @{ Line = 'BulkPacks=<<not set>>'; Text = '*BulkPacks is*not a whole number*' }, @{ Line = 'BulkLockTimeout=<<not set either>>'; Text = "*BulkLockTimeout is '<<not set either>>'*" })) {
    $in = New-Inf $systemLines @($case.Line) @($legacyLine)
    $site = New-Site $in
    $r = Invoke-Runbook $site
    Check "Literal fallback text ($($case.Line)): refused as a value" ($null -ne $r.Error -and "$($r.Error)" -like $case.Text -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
    Check "Literal fallback text ($($case.Line)): INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
    Remove-Site $site
}
$in = New-Inf @('TenantName=Contoso', $serverLine, 'LocalServerPath=<<not set>>') $callLoggerLines @($legacyLine)
$site = New-Site $in
$r = Invoke-Runbook $site
Check 'Literal fallback text (LocalServerPath=<<not set>>): refused as a relative path' ($null -ne $r.Error -and "$($r.Error)" -like '*not an absolute path*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Remove-Site $site

# 3b. BulkPacks: both CallLoggers int.Parse it at start-up, so a value that is not a whole number
#     (an empty one included: GetPrivateProfileString returns it empty, not as the default) is
#     refused before the stop, naming the value. A missing key, surrounding blanks, a sign, zero and
#     a quoted value are accepted as int.Parse accepts them.
foreach ($case in @('BulkPacks=many', 'BulkPacks=', 'BulkPacks=1.5', 'BulkPacks=1,000', 'BulkPacks=4294967296', 'bulkpacks = 2x')) {
    $in = New-Inf $systemLines @('BulkLockTimeout=30000', $case) @($legacyLine)
    $site = New-Site $in
    $r = Invoke-Runbook $site
    Check "BulkPacks refused ($case): fails naming the value" ($null -ne $r.Error -and "$($r.Error)" -like '*BulkPacks is*not a whole number*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
    Check "BulkPacks refused ($case): INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
    Remove-Site $site
}
foreach ($case in @('BulkPacks=4', 'BulkPacks =  12 ', 'BulkPacks=+2', 'BulkPacks=0', 'BulkPacks="3"', ';BulkPacks=many')) {
    $in = New-Inf $systemLines @('BulkLockTimeout=30000', $case) @($legacyLine)
    $expected = New-Inf $systemLines @('BulkLockTimeout=30000', $case) @(";$legacyLine")
    $site = New-Site $in
    $r = Invoke-Runbook $site
    Check "BulkPacks accepted ($case): line commented out" ($null -eq $r.Error -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $expected)) "$($r.Error)"
    Remove-Site $site
}

# 3c. The other [CallLogger] values a restarted CallLogger fails on: a parsed MaxParallelMove of 0 or
#     below -1, a parsed HistoryTimePeriodSeconds below 1, a BulkLockTimeout that is not a whole
#     number of -1 or more (empty included). A value that does not parse keeps the default and is
#     accepted, as are the edges the worker takes (-1 for both, 0 for the lock timeout, quotes).
foreach ($case in @(@{ Line = 'MaxParallelMove=0'; Text = '*MaxParallelMove is 0*' }, @{ Line = 'MaxParallelMove=-2'; Text = '*MaxParallelMove is -2*' },
        @{ Line = 'HistoryTimePeriodSeconds=0'; Text = '*HistoryTimePeriodSeconds is 0*' }, @{ Line = 'HistoryTimePeriodSeconds = -5'; Text = '*HistoryTimePeriodSeconds is -5*' },
        @{ Line = 'BulkLockTimeout='; Text = "*BulkLockTimeout is ''*" }, @{ Line = 'BulkLockTimeout=abc'; Text = "*BulkLockTimeout is 'abc'*" },
        @{ Line = 'BulkLockTimeout=-2'; Text = "*BulkLockTimeout is '-2'*" }, @{ Line = 'BulkLockTimeout=1.5'; Text = "*BulkLockTimeout is '1.5'*" })) {
    $in = New-Inf $systemLines @($case.Line) @($legacyLine)
    $site = New-Site $in
    $r = Invoke-Runbook $site
    Check "Setting refused ($($case.Line)): fails naming the value" ($null -ne $r.Error -and "$($r.Error)" -like $case.Text -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
    Check "Setting refused ($($case.Line)): INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
    Remove-Site $site
}
foreach ($case in @('MaxParallelMove=-1', 'MaxParallelMove=4', 'MaxParallelMove=many', 'HistoryTimePeriodSeconds=1', 'HistoryTimePeriodSeconds=x', 'BulkLockTimeout=-1', 'BulkLockTimeout=0', 'BulkLockTimeout="500"')) {
    $in = New-Inf $systemLines @($case) @($legacyLine)
    $expected = New-Inf $systemLines @($case) @(";$legacyLine")
    $site = New-Site $in
    $r = Invoke-Runbook $site
    Check "Setting accepted ($case): line commented out" ($null -eq $r.Error -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $expected)) "$($r.Error)"
    Remove-Site $site
}

# 3d. The worker's server path, computed as PhUtil computes it. On the primary (registry Server
#     names this machine, exact case) [System] LocalServerPath, when set, must be a non-blank
#     absolute path; a missing key falls back to the registry value. Registry Server itself must be
#     set, and when its server name is not this machine's exactly it must be UNC, as PhUtil requires.
foreach ($case in @(@{ Line = 'LocalServerPath='; Text = '*LocalServerPath*set but empty*' }, @{ Line = 'LocalServerPath=Spool'; Text = "*LocalServerPath*'Spool', not an absolute path*" }, @{ Line = 'LocalServerPath=\Synthesys\'; Text = '*not an absolute path*' })) {
    $in = New-Inf @('TenantName=Contoso', $serverLine, $case.Line) $callLoggerLines @($legacyLine)
    $site = New-Site $in
    $r = Invoke-Runbook $site
    Check "Server path refused ($($case.Line)): fails naming it" ($null -ne $r.Error -and "$($r.Error)" -like $case.Text -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
    Check "Server path refused ($($case.Line)): INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
    Remove-Site $site
}
# An absolute path must also be a folder that opens, with Spool\CallLogger under it (the site's own
# folder is one); a file, an unavailable drive, an unreachable share or a folder with no spool is
# refused. The INF is written after the site exists, since the path names the site.
foreach ($case in @(@{ Path = { param($s) $s.Inf }; Text = '*not a folder that can be opened*' }, @{ Path = { param($s) 'Q:\NoSuchDrive\' }; Text = '*not a folder that can be opened*' }, @{ Path = { param($s) (Join-Path $s.Dir 'etc\') }; Text = '*no Spool\CallLogger folder under it*' })) {
    $site = New-Site $typical
    $path = & $case.Path $site
    $in = New-Inf @('TenantName=Contoso', $serverLine, "LocalServerPath=$path") $callLoggerLines @($legacyLine)
    [System.IO.File]::WriteAllBytes($site.Inf, $in)
    $r = Invoke-Runbook $site
    Check "Server path refused ($path): fails naming it" ($null -ne $r.Error -and "$($r.Error)" -like $case.Text -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
    Check "Server path refused ($path): INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
    Remove-Site $site
}
$site = New-Site $typical
Remove-Item -LiteralPath (Join-Path $site.Dir 'Spool\CallLogger') -Recurse -Force
$r = Invoke-Runbook $site
Check 'Registry Server folder without Spool\CallLogger: refused' ($null -ne $r.Error -and "$($r.Error)" -like '*no Spool\CallLogger folder under it*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Remove-Site $site
# Another installation with a spool of its own: no etc\synthesys.inf under it, or one that differs
# from the INF being edited. Both refused; the site's own folder is accepted.
foreach ($case in @(@{ Label = 'no INF'; Inf = $null; Text = '*no readable etc\synthesys.inf*' }, @{ Label = 'different INF'; Inf = $typicalAfter; Text = '*is another installation*' }, @{ Label = 'identical copy of the INF'; Inf = $typical; Text = '*is a copy of this installation*' })) {
    $site = New-Site $typical
    $other = Join-Path $site.Dir 'other'
    New-Item -ItemType Directory -Path (Join-Path $other 'Spool\CallLogger') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $other 'etc') -Force | Out-Null
    $in = New-Inf @('TenantName=Contoso', $serverLine, "LocalServerPath=$other\") $callLoggerLines @($legacyLine)
    [System.IO.File]::WriteAllBytes($site.Inf, $in)
    # The identical copy is a copy of the INF as edited (the same bytes), so only the file identity differs.
    if ($case.Label -eq 'identical copy of the INF') { [System.IO.File]::WriteAllBytes((Join-Path $other 'etc\synthesys.inf'), $in) }
    elseif ($null -ne $case.Inf) { [System.IO.File]::WriteAllBytes((Join-Path $other 'etc\synthesys.inf'), $case.Inf) }
    $r = Invoke-Runbook $site
    Check "Server path is another installation ($($case.Label)): refused" ($null -ne $r.Error -and "$($r.Error)" -like $case.Text -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
    Check "Server path is another installation ($($case.Label)): INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
    Remove-Site $site
}
foreach ($case in @({ param($s) "LocalServerPath=$($s.Dir)\" }, { param($s) ';LocalServerPath=' })) {
    $site = New-Site $typical
    $line = & $case $site
    $in = New-Inf @('TenantName=Contoso', $serverLine, $line) $callLoggerLines @($legacyLine)
    $expected = New-Inf @('TenantName=Contoso', $serverLine, $line) $callLoggerLines @(";$legacyLine")
    [System.IO.File]::WriteAllBytes($site.Inf, $in)
    $case = $line
    $r = Invoke-Runbook $site
    Check "Server path accepted ($case): line commented out" ($null -eq $r.Error -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $expected)) "$($r.Error)"
    Remove-Site $site
}
$site = New-Site $typical
Remove-ItemProperty -LiteralPath $site.Key -Name 'Server'
$r = Invoke-Runbook $site
Check 'Registry Server missing: refused' ($null -ne $r.Error -and "$($r.Error)" -like '*registry value Server*is not set*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check 'Registry Server missing: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
# MachineNameToUse in another case than registry Server's host: PhUtil takes the other branch and
# needs a UNC path there (it has one: accepted); a local path there is refused.
$site = New-Site $typical
New-ItemProperty -LiteralPath $site.Key -Name 'MachineNameToUse' -Value 'testsrv' -PropertyType String | Out-Null
Set-ItemProperty -LiteralPath $site.Key -Name 'Server' -Value 'C:\Synthesys\'
$r = Invoke-Runbook $site -ResolveServerName
Check 'Registry Server not UNC and MachineNameToUse in another case: refused' ($null -ne $r.Error -and "$($r.Error)" -like '*requires a UNC path*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Remove-Site $site
# The worker's INF is registry Server + etc\synthesys.inf by plain concatenation (legacy joins the
# parts), so a value without a trailing backslash is refused; the file so named must open and be
# the one the runbook edits.
$site = New-Site $typical
Set-ItemProperty -LiteralPath $site.Key -Name 'Server' -Value '\TESTSRV\Synthesys'
$r = Invoke-Runbook $site
Check 'Registry Server without a trailing backslash: refused' ($null -ne $r.Error -and "$($r.Error)" -like '*without a trailing backslash*Synthesysetc\synthesys.inf*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check 'Registry Server without a trailing backslash: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$site = New-Site $typical
$r = Invoke-Runbook $site -Extra @{ WorkerInfPath = (Join-Path $site.Dir 'etc\missing.inf') }
Check "Worker's INF missing: refused" ($null -ne $r.Error -and "$($r.Error)" -like '*could not be opened from here*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check "Worker's INF missing: INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$site = New-Site $typical
$otherInf = Join-Path $site.Dir 'other.inf'
[System.IO.File]::WriteAllBytes($otherInf, $typicalAfter)
$r = Invoke-Runbook $site -Extra @{ WorkerInfPath = $otherInf }
Check "Worker's INF is another file: refused" ($null -ne $r.Error -and "$($r.Error)" -like '*is not the file this runbook is editing*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check "Worker's INF is another file: INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site

# 4. TenantName: the new worker refuses to start without a plain-ASCII value, so the runbook refuses first.
$tenantCases = @(
    @{ Label = 'missing key'; Inf = (New-Inf @('HybridDialler=no') $callLoggerLines @($legacyLine)) },
    @{ Label = 'blank'; Inf = (New-Inf @('TenantName=   ') $callLoggerLines @($legacyLine)) },
    @{ Label = 'commented out'; Inf = (New-Inf @(';TenantName=Contoso') $callLoggerLines @($legacyLine)) },
    @{ Label = 'non-ASCII (Windows-1252)'; Inf = (ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF, $CRLF, '[System Services]', $CRLF, $legacyLine, $CRLF)) },
    @{ Label = 'non-ASCII (UTF-8)'; Inf = (ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcuteUtf8, $CRLF, $CRLF, '[System Services]', $CRLF, $legacyLine, $CRLF)) },
    @{ Label = 'control character'; Inf = (ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Con', 0x09, 'toso', $CRLF, $CRLF, '[System Services]', $CRLF, $legacyLine, $CRLF)) },
    @{ Label = 'no [System] section'; Inf = (New-Inf $null $callLoggerLines @($legacyLine)) }
)
foreach ($case in $tenantCases) {
    $in = $case.Inf
    $site = New-Site $in
    $r = Invoke-Runbook $site
    Check "TenantName ($($case.Label)): fails" ($null -ne $r.Error -and "$($r.Error)" -like '*TenantName*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
    Check "TenantName ($($case.Label)): INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
    Remove-Site $site
}

# 5. The runtime: an x64 release .NET 10 must be listed by the host the worker will use.
$site = New-Site $typical -Runtimes @($runtime8)
$r = Invoke-Runbook $site
Check 'Runtime missing: fails naming the runtime' ($null -ne $r.Error -and "$($r.Error)" -like '*.NET 10 runtime*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check 'Runtime missing: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$site = New-Site $typical -Runtimes @($runtime8, $runtime10Preview)
$r = Invoke-Runbook $site
Check 'Preview runtime only: fails' ($null -ne $r.Error -and "$($r.Error)" -like '*release .NET 10 runtime*') "$($r.Error)"
Check 'Preview runtime only: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$site = New-Site $typical -DotnetFolder 'custom-dotnet' -Architecture 'x86'
$r = Invoke-Runbook $site
Check '32-bit host: fails' ($null -ne $r.Error -and "$($r.Error)" -like '*x64 host*') "$($r.Error)"
Check '32-bit host: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$site = New-Site $typical
$r = Invoke-Runbook $site -DotnetPath (Join-Path $site.Dir 'no-such-dotnet.cmd')
Check 'dotnet missing: fails' ($null -ne $r.Error -and "$($r.Error)" -like '*dotnet was not found*') "$($r.Error)"
Check 'dotnet missing: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site

# 5b. The apphost runs with the Control Program's environment, so DOTNET_ROOT_X64 / DOTNET_ROOT are
#     read from this process and from the machine environment (the site's Environment key stands in
#     for the live one) and every host either chooses must pass. A variable naming a folder that
#     does not exist is skipped, as the apphost skips it.
function New-EnvironmentDotnet($Site, [string]$Folder, [string[]]$Runtimes) {
    $dir = Join-Path $Site.Dir $Folder
    New-Item -ItemType Directory -Path $dir | Out-Null
    New-FakeDotnet $dir $Runtimes | Out-Null
    return $dir
}
$site = New-Site $typical
$extra = @{ EnvironmentKeyPath = "$($site.Key)\Environment"; DotnetHostName = 'dotnet.cmd' }
New-Item -Path $extra.EnvironmentKeyPath -Force | Out-Null
$env:DOTNET_ROOT_X64 = New-EnvironmentDotnet $site 'process-root' @($runtime8)
$r = Invoke-Runbook $site -Extra $extra
$env:DOTNET_ROOT_X64 = $null
Check 'DOTNET_ROOT_X64 in this process without .NET 10: fails naming the variable' ($null -ne $r.Error -and "$($r.Error)" -like "*chosen by DOTNET_ROOT_X64 in this process's environment*" -and "$($r.Error)" -like '*.NET 10 runtime*') "$($r.Error)"
Check 'DOTNET_ROOT_X64 in this process without .NET 10: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$site = New-Site $typical
$extra = @{ EnvironmentKeyPath = "$($site.Key)\Environment"; DotnetHostName = 'dotnet.cmd' }
New-Item -Path $extra.EnvironmentKeyPath -Force | Out-Null
New-ItemProperty -LiteralPath $extra.EnvironmentKeyPath -Name 'DOTNET_ROOT' -Value (New-EnvironmentDotnet $site 'machine-root' @($runtime8, $runtime10Preview)) -PropertyType String | Out-Null
$r = Invoke-Runbook $site -Extra $extra
Check 'DOTNET_ROOT in the machine environment without .NET 10: fails naming the variable' ($null -ne $r.Error -and "$($r.Error)" -like '*chosen by DOTNET_ROOT in the machine environment*' -and "$($r.Error)" -like '*release .NET 10 runtime*') "$($r.Error)"
Check 'DOTNET_ROOT in the machine environment without .NET 10: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$site = New-Site $typical -Runtimes @($runtime8)
$extra = @{ EnvironmentKeyPath = "$($site.Key)\Environment"; DotnetHostName = 'dotnet.cmd' }
New-Item -Path $extra.EnvironmentKeyPath -Force | Out-Null
New-ItemProperty -LiteralPath $extra.EnvironmentKeyPath -Name 'DOTNET_ROOT_X64' -Value (New-EnvironmentDotnet $site 'machine-root' @($runtime10)) -PropertyType String | Out-Null
$env:DOTNET_ROOT = New-EnvironmentDotnet $site 'process-root' @($runtime10)
$r = Invoke-Runbook $site -Extra $extra
$env:DOTNET_ROOT = $null
Assert-Bytes 'Both environments choose a host with .NET 10 (the default host without it is not consulted): legacy retired' $typicalAfter ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $r.Error })
Remove-Site $site
$site = New-Site $typical -Runtimes @($runtime8)
$extra = @{ EnvironmentKeyPath = "$($site.Key)\Environment"; DotnetHostName = 'dotnet.cmd' }
New-Item -Path $extra.EnvironmentKeyPath -Force | Out-Null
$env:DOTNET_ROOT = New-EnvironmentDotnet $site 'process-root' @($runtime10)
$r = Invoke-Runbook $site -Extra $extra
$env:DOTNET_ROOT = $null
Check 'DOTNET_ROOT in this process only: the machine environment falls back to the default host, which fails' ($null -ne $r.Error -and "$($r.Error)" -like '*no DOTNET_ROOT variable in the machine environment*' -and "$($r.Error)" -like '*.NET 10 runtime*') "$($r.Error)"
Remove-Site $site
$site = New-Site $typical
$extra = @{ EnvironmentKeyPath = "$($site.Key)\Environment"; DotnetHostName = 'dotnet.cmd' }
New-Item -Path $extra.EnvironmentKeyPath -Force | Out-Null
$env:DOTNET_ROOT_X64 = Join-Path $site.Dir 'no-such-folder'
$r = Invoke-Runbook $site -Extra $extra
$env:DOTNET_ROOT_X64 = $null
Assert-Bytes 'DOTNET_ROOT_X64 naming a missing folder: skipped as the apphost skips it, legacy retired' $typicalAfter ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $r.Error })
Remove-Site $site

# 6. The new worker already active beside legacy: the Control Program stops by window title, which
#    both share, so the runbook refuses rather than risk stopping the new worker. Both the INF and the
#    Control Program are checked.
$in = New-Inf $systemLines $callLoggerLines @($telephonyLine, $newLine, $legacyLine, $historyLine)
$site = New-Site $in -Services @{ $newId = $newValue; $legacyId = $legacyValue; $otherId = $otherValue }
$r = Invoke-Runbook $site
Check 'Both entries: fails naming the order' ($null -ne $r.Error -and "$($r.Error)" -like '*cutover order was not followed*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check 'Both entries: INF unchanged, nothing requested, both entries kept' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0 -and (Get-ServiceValue $site $newId) -eq $newValue -and (Get-ServiceValue $site $legacyId) -eq $legacyValue)
Remove-Site $site
$site = New-Site $typical -Services @{ $newId = $newValue; $legacyId = $legacyValue }
$r = Invoke-Runbook $site
Check 'New entry in the Control Program only: fails' ($null -ne $r.Error -and "$($r.Error)" -like '*cutover order was not followed*') "$($r.Error)"
Check 'New entry in the Control Program only: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$site = New-Site $in
$r = Invoke-Runbook $site
Check 'New line in the INF only: fails' ($null -ne $r.Error -and "$($r.Error)" -like '*cutover order was not followed*') "$($r.Error)"
Check 'New line in the INF only: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
# A commented-out new line, as rollback leaves it, is not active.
$in = New-Inf $systemLines $callLoggerLines @($telephonyLine, ";$newLine", $legacyLine, $historyLine)
$expected = New-Inf $systemLines $callLoggerLines @($telephonyLine, ";$newLine", ";$legacyLine", $historyLine)
$site = New-Site $in
$r = Invoke-Runbook $site
Assert-Bytes 'Commented new line (after rollback): legacy line commented out' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $r.Error })
Remove-Site $site

# 6b. A server-specific [<server> System Services] section a Control Program loads (a [Servers]
#     ServerN spells it) with a CallLogger line is refused: this machine's section, or another
#     listed server's, whose CallLogger the runbook cannot stop from here. A section no Control
#     Program reads is ignored: a server not listed in [Servers], an indented header, or one for
#     this machine with no ServerN naming it (LoadServiceList opens only the ServerN spellings).
$serversLines = @('[Servers]', $CRLF, 'NoServers=1', $CRLF, 'Server1=TESTSRV', $CRLF, $CRLF)
$twoServersLines = @('[Servers]', $CRLF, 'NoServers=2', $CRLF, 'Server1=TESTSRV', $CRLF, 'Server2=OTHERSRV', $CRLF, $CRLF)
foreach ($case in @(@{ Server = 'TESTSRV'; Line = $legacyLine; Fails = $true }, @{ Server = 'TESTSRV'; Line = $newLine; Fails = $true }, @{ Server = 'OTHERSRV'; Listed = $true; Line = $legacyLine; Fails = $true }, @{ Server = 'OTHERSRV'; Line = $legacyLine; Fails = $false }, @{ Server = 'TESTSRV'; Indent = '  '; Line = $legacyLine; Fails = $false }, @{ Server = 'TESTSRV'; NoServers = $true; Line = $legacyLine; Fails = $false })) {
    $servers = if ($case.NoServers) { @() } elseif ($case.Listed) { $twoServersLines } else { $serversLines }
    $in = ConvertTo-Bytes (@('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, $CRLF) + $servers + @('[System Services]', $CRLF, $legacyLine, $CRLF, $CRLF, "$($case.Indent)[$($case.Server) System Services]", $CRLF, $case.Line, $CRLF))
    $site = New-Site $in
    $r = Invoke-Runbook $site
    if ($case.Fails) {
        $expectedText = if ($case.Listed) { "*runs a CallLogger of its own*reload the services on $($case.Server) by hand*" } else { '*start CallLogger again on the next reload*' }
        Check "Server section ($($case.Server), $($case.Line.Split(',')[0])): refused" ($null -ne $r.Error -and "$($r.Error)" -like "*[[]$($case.Server) System Services[]]*" -and "$($r.Error)" -like $expectedText -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
        Check "Server section ($($case.Server), $($case.Line.Split(',')[0])): INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
    }
    else {
        $why = if ($case.Indent) { 'an indented section the Control Program does not read' } elseif ($case.NoServers) { 'a section with no ServerN naming this machine' } else { "an unlisted server's section" }
        Check "Server section ($($case.Server)): $why is ignored, legacy retired" ($null -eq $r.Error -and ((Get-Requests $site) -join '|') -eq "Stop:$legacyId|ReloadServices") "$($r.Error)"
    }
    Remove-Site $site
}

# 6c. A third program under the CallLogger name in this machine's own server section, not yet in the
#     Control Program's list (the section was edited after the last reload): the reload would load it
#     and the deploy would refuse the duplicate name, so it is refused on a live tenant (before the
#     stop) and on a retired one (not a completed cutover). A single server is enough (NoServers=1).
#     The same line in another listed server's section loads on that server only and is ignored.
$conflictText = '*Another program is registered under the service name CallLogger in [[]TESTSRV System Services[]]*Other.bat,CallLogger,Alternate,30*'
$in = ConvertTo-Bytes (@('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, $CRLF) + $serversLines + @('[System Services]', $CRLF, $legacyLine, $CRLF, $CRLF, '[TESTSRV System Services]', $CRLF, $otherNamedLine, $CRLF))
$site = New-Site $in
$r = Invoke-Runbook $site
Check 'Third CallLogger-named service in this server section, live tenant: refused naming it' ($null -ne $r.Error -and "$($r.Error)" -like $conflictText -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check 'Third CallLogger-named service in this server section, live tenant: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$in = ConvertTo-Bytes (@('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, $CRLF) + $serversLines + @('[System Services]', $CRLF, ";$legacyLine", $CRLF, $newLine, $CRLF, $CRLF, '[TESTSRV System Services]', $CRLF, $otherNamedLine, $CRLF))
$site = New-Site $in -Services @{ $newId = $newValue; $otherId = $otherValue }
$heldByTest = New-Object System.Threading.Mutex($false, $site.Mutex)
$r = Invoke-Runbook $site -Mutex None -NoControlProgram
$heldByTest.Dispose()
Check 'Third CallLogger-named service in this server section, retired tenant: refused, not a completed cutover' ($null -ne $r.Error -and "$($r.Error)" -like $conflictText) "$($r.Error)"
Check 'Third CallLogger-named service in this server section, retired tenant: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$in = ConvertTo-Bytes (@('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, $CRLF) + $twoServersLines + @('[System Services]', $CRLF, $legacyLine, $CRLF, $CRLF, '[OTHERSRV System Services]', $CRLF, $otherNamedLine, $CRLF))
$site = New-Site $in
$r = Invoke-Runbook $site
Check "Third CallLogger-named service in another server's section: ignored, legacy retired" ($null -eq $r.Error -and ((Get-Requests $site) -join '|') -eq "Stop:$legacyId|ReloadServices") "$($r.Error)"
Remove-Site $site

# 7. The legacy executable given with a folder, in a file with LF endings, a Windows-1252 byte and
#    no final newline: only that line changes.
$in = ConvertTo-Bytes @('[System]', $LF, 'TenantName=Contoso', $LF, $serverLine, $LF, 'Note=Caf', $eAcute, $LF, '[System Services]', $LF,
    '  C:\Synthesys\bin\CallLogger.exe , CallLogger , Populates the table , 40', $LF, $historyLine)
$expected = ConvertTo-Bytes @('[System]', $LF, 'TenantName=Contoso', $LF, $serverLine, $LF, 'Note=Caf', $eAcute, $LF, '[System Services]', $LF,
    ';  C:\Synthesys\bin\CallLogger.exe , CallLogger , Populates the table , 40', $LF, $historyLine)
$site = New-Site $in
$r = Invoke-Runbook $site
Assert-Bytes 'Folder path, LF endings and ANSI byte: only the legacy line is commented out' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $r.Error })
Remove-Site $site

# 7b. The section is found as the Control Program finds it (LookupServiceSection), the rule the
#     deploy's registration script uses too: [System Services] at column one, in that case, text
#     after the bracket allowed. A header with trailing text is the section.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, '[System Services] ; services', $CRLF, $legacyLine, $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, '[System Services] ; services', $CRLF, ";$legacyLine", $CRLF)
$site = New-Site $in
$r = Invoke-Runbook $site
Assert-Bytes 'Header with trailing text: accepted, legacy line commented out' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $r.Error })
Check 'Header with trailing text: legacy stopped and services reloaded' (((Get-Requests $site) -join '|') -eq "Stop:$legacyId|ReloadServices") "$((Get-Requests $site) -join '|')"
Remove-Site $site

# 7c. An indented or differently cased header is not one the Control Program reads, so the new
#     worker could not be registered into it: refused before anything is stopped.
foreach ($case in @(@{ Label = 'indented'; Header = '  [System Services]' }, @{ Label = 'lower-case'; Header = '[system services]' })) {
    $in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, $case.Header, $CRLF, $legacyLine, $CRLF)
    $site = New-Site $in
    $r = Invoke-Runbook $site
    Check "Header $($case.Label): refused" ($null -ne $r.Error -and "$($r.Error)" -like '*not at column one in that case*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
    Check "Header $($case.Label): INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
    Remove-Site $site
}

# 7d. An indented header ahead of the real one is skipped, as the Control Program skips it: only
#     the legacy line under the real header is commented out.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, '  [System Services]', $CRLF, '; old layout', $CRLF, '[System Services]', $CRLF, $legacyLine, $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, '  [System Services]', $CRLF, '; old layout', $CRLF, '[System Services]', $CRLF, ";$legacyLine", $CRLF)
$site = New-Site $in
$r = Invoke-Runbook $site
Assert-Bytes 'Indented header before the real one: skipped, legacy line under the real header commented out' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $r.Error })
Remove-Site $site

# 8. A UTF-8 BOM before a [System] header on the first line hides that section from
#    GetPrivateProfileString, the call the worker reads TenantName with, so it is refused before the
#    stop. With a blank line first the call reads the section, and the BOM is kept and none is added.
$bom = [byte[]](0xEF, 0xBB, 0xBF)
$in = ConvertTo-Bytes (@($bom) + @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, '[System Services]', $CRLF, $legacyLine, $CRLF))
$site = New-Site $in
$r = Invoke-Runbook $site
Check 'UTF-8 BOM before the first header: refused, the worker would find no TenantName' ($null -ne $r.Error -and "$($r.Error)" -like '*byte order mark*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check 'UTF-8 BOM before the first header: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$in = ConvertTo-Bytes (@($bom) + @($CRLF, '[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, '[System Services]', $CRLF, $legacyLine, $CRLF))
$expected = ConvertTo-Bytes (@($bom) + @($CRLF, '[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, '[System Services]', $CRLF, ";$legacyLine", $CRLF))
$site = New-Site $in
$r = Invoke-Runbook $site
Assert-Bytes 'UTF-8 BOM with a blank first line: accepted and kept' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $r.Error })
Remove-Site $site

# 9. -WhatIf: every check runs, nothing is stopped, written or reloaded.
$site = New-Site $typical
$r = Invoke-Runbook $site -WhatIf
Check 'WhatIf: runs without error' ($null -eq $r.Error) "$($r.Error)"
Check 'WhatIf: INF unchanged, nothing requested, legacy still Running' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0 -and (Get-ServiceValue $site $legacyId) -eq $legacyValue)
Remove-Site $site

# 9c. -WhatIf with a running CallLogger and nothing to stop: the preview warns that a manual stop
#     is needed, instead of claiming the stop above would end it.
$site = New-Site $typical -NoServicesKey
$heldByTest = New-Object System.Threading.Mutex($false, $site.Mutex)
$r = Invoke-Runbook $site -Mutex None -NoControlProgram -WhatIf
$heldByTest.Dispose()
Check 'WhatIf, mutex held, no entry to stop: warns about the manual stop' ($null -eq $r.Error -and $r.Warnings.Count -ge 1 -and (($r.Warnings -join ' ') -like '*stopped by hand*')) "error: $($r.Error); warnings: $($r.Warnings -join ' | ')"
Remove-Site $site

# 10. The Control Program never takes the Stop request: the runbook stops before touching the INF.
$site = New-Site $typical
$r = Invoke-Runbook $site -Behaviour IgnoreStop -Timeout 2
Check 'Stop not taken: fails and says the INF is unchanged' ($null -ne $r.Error -and "$($r.Error)" -like '*did not take the Stop request*' -and "$($r.Error)" -like '*INF is unchanged*') "$($r.Error)"
Check 'Stop not taken: INF unchanged, no reload' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site

# 11. The Stop request is taken but the service never reads Stopped.
$site = New-Site $typical
$r = Invoke-Runbook $site -Behaviour TakeButNoStop -Timeout 2
Check 'Never Stopped: fails and says the INF is unchanged' ($null -ne $r.Error -and "$($r.Error)" -like '*did not report Stopped*' -and "$($r.Error)" -like '*INF is unchanged*') "$($r.Error)"
Check 'Never Stopped: INF unchanged, no reload' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and ((Get-Requests $site) -join '|') -eq "Stop:$legacyId")
Remove-Site $site

# 11b. Stopped is reported but the process never lets go of the mutex: the INF is not touched.
$site = New-Site $typical
$r = Invoke-Runbook $site -Mutex Forever -Timeout 3
Check 'Mutex held after Stopped: fails and says the INF is unchanged' ($null -ne $r.Error -and "$($r.Error)" -like '*still holds*' -and "$($r.Error)" -like '*INF is unchanged*') "$($r.Error)"
Check 'Mutex held after Stopped: INF unchanged, no reload' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and ((Get-Requests $site) -join '|') -eq "Stop:$legacyId")
Remove-Site $site

# 12. No ServicesManager key (the Control Program runs but lists nothing): a warning, the line is
#     still commented out and the reload is still requested, provided no legacy process is running.
#     With the mutex held, an unregistered legacy is running: the INF is not touched.
$site = New-Site $typical -NoServicesKey
$heldByTest = New-Object System.Threading.Mutex($false, $site.Mutex)
$r = Invoke-Runbook $site -Mutex None -NoControlProgram -Timeout 3
$heldByTest.Dispose()
Check 'No services key, legacy running: fails' ($null -ne $r.Error -and "$($r.Error)" -like '*still holds*') "$($r.Error)"
Check 'No services key, legacy running: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$site = New-Site $typical -NoServicesKey
$r = Invoke-Runbook $site -Mutex None
Check 'No services key: runs with a warning' ($null -eq $r.Error -and $r.Warnings.Count -eq 1 -and $r.Warnings[0] -like '*does not manage that line*') "error: $($r.Error); warnings: $($r.Warnings -join ' | ')"
Check 'No services key: line commented out, ReloadServices requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter) -and ((Get-Requests $site) -join '|') -eq 'ReloadServices')
Remove-Site $site

# 13. The legacy entry already reads Stopped: no Stop request, the rest as usual.
$stoppedValue = $legacyValue.Substring(0, $legacyValue.LastIndexOf(',') + 1) + 'Stopped'
$site = New-Site $typical -Services @{ $legacyId = $stoppedValue; $otherId = $otherValue }
$r = Invoke-Runbook $site -Mutex None
Check 'Already Stopped: runs without error' ($null -eq $r.Error) "$($r.Error)"
Check 'Already Stopped: no Stop request, line commented out, reload requested, entry gone' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter) -and ((Get-Requests $site) -join '|') -eq 'ReloadServices' -and $null -eq (Get-ServiceValue $site $legacyId))
Remove-Site $site

# 14. The INF path comes from the Octopus variable Noetica.Inf when -InfPath is not given.
$site = New-Site $typical
$r = Invoke-Runbook $site -UseOctopusVariable
Check 'Noetica.Inf: line commented out' ($null -eq $r.Error -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter)) "$($r.Error)"
Remove-Site $site

# 15. No [System Services] section: fails, nothing changed.
$in = New-Inf $systemLines $callLoggerLines $null
$site = New-Site $in
$r = Invoke-Runbook $site
Check 'No services section: fails' ($null -ne $r.Error -and "$($r.Error)" -like '*[[]System Services[]] was not found*') "$($r.Error)"
Check 'No services section: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site

# 16. The reload is not completed: the INF is already updated, and the runbook fails saying so,
#     whether the request is never taken or the legacy entry stays listed.
$site = New-Site $typical
$r = Invoke-Runbook $site -Behaviour NoReload -Timeout 2
Check 'Reload not taken: fails and says the INF is updated' ($null -ne $r.Error -and "$($r.Error)" -like '*ReloadServices*' -and "$($r.Error)" -like '*INF is updated*') "$($r.Error)"
Check 'Reload not taken: INF updated' (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter)
Remove-Site $site
$site = New-Site $typical
$r = Invoke-Runbook $site -Behaviour ReloadKeepsLegacy -Timeout 2
Check 'Legacy still listed after reload: fails and says the INF is updated' ($null -ne $r.Error -and "$($r.Error)" -like '*still lists*' -and "$($r.Error)" -like '*INF is updated*') "$($r.Error)"
Check 'Legacy still listed after reload: INF updated, reload was requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter) -and ((Get-Requests $site) -join '|') -eq "Stop:$legacyId|ReloadServices")
Remove-Site $site

# 17. Another step writes the INF after the runbook read it: the runbook stops and keeps that change.
#     A breakpoint action on the assignment of the new content stands in for the other step.
$site = New-Site $typical
$changed = New-Inf @('TenantName=Contoso', 'Partner=talkdesk') $callLoggerLines @($legacyLine)
$infForAction = $site.Inf
$breakpoint = Set-PSBreakpoint -Script $scriptPath -Variable outputBytes -Mode Write -Action { [System.IO.File]::WriteAllBytes($infForAction, $changed) }
try { $r = Invoke-Runbook $site }
finally { Remove-PSBreakpoint -Breakpoint $breakpoint }
Check 'Concurrent change: fails' ($null -ne $r.Error -and "$($r.Error)" -like '*Another process changed the INF*') "$($r.Error)"
Check 'Concurrent change: the other change is kept, no reload' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $changed) -and ((Get-Requests $site) -join '|') -eq "Stop:$legacyId" -and (Get-OtherFiles $site).Count -eq 0)
Remove-Site $site

# 18. Declining a step at a -Confirm prompt fails the run. The child reads its prompt answers from
#     redirected input, one line per prompt, in step order: Stop, INF, Reload.
function Invoke-Child {
    param($Site, [string[]]$Answers)
    $exe = (Get-Process -Id $PID).Path
    # Windows PowerShell turns the child's stderr into a terminating error under Stop; the exit code
    # and output are what this test reads.
    $ErrorActionPreference = 'Continue'
    try { $output = $Answers | & $exe -NoProfile -File $scriptPath -InfPath $Site.Inf -ServicesManagerPath $Site.Services -ControlPanelPath $Site.Control -DotnetPath $Site.Dotnet -MutexName $Site.Mutex -ServerName 'TESTSRV' -SynthesysKeyPath $Site.Key -WorkerInfPath $Site.Inf -StopTimeoutSeconds 20 -Confirm 2>&1 }
    finally { $ErrorActionPreference = 'Stop' }
    return [PSCustomObject]@{ ExitCode = $LASTEXITCODE; Output = @($output | ForEach-Object { "$_" }) }
}
$site = New-Site $typical
$r = Invoke-Child $site @('N')
Check 'Confirm, Stop declined: non-zero exit, INF unchanged, nothing requested' ($r.ExitCode -ne 0 -and (($r.Output -join ' ') -like '*declined*') -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0) "exit $($r.ExitCode): $($r.Output -join ' | ')"
Remove-Site $site
$site = New-Site $typical
$job = Start-FakeControlProgram $site 'Normal' 'UntilStop'
try { $r = Invoke-Child $site @('Y', 'N') }
finally { Stop-Job -Job $job; Remove-Job -Job $job -Force }
Check 'Confirm, INF edit declined: non-zero exit, legacy Stopped, INF unchanged' ($r.ExitCode -ne 0 -and (($r.Output -join ' ') -like '*declined*') -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and ((Get-Requests $site) -join '|') -eq "Stop:$legacyId") "exit $($r.ExitCode): $($r.Output -join ' | ')"
Remove-Site $site

# 19. The Control Program is not running (no TOD under its ControlPanel key): refused before the INF
#     is read. It stops legacy and reloads for this runbook, and the deploy refuses without it too.
$site = New-Site $typical -NoTod
$r = Invoke-Runbook $site -NoControlProgram
Check 'No TOD: fails naming the Control Program' ($null -ne $r.Error -and "$($r.Error)" -like '*writes no TOD value*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check 'No TOD: INF unchanged, nothing requested, legacy still Running' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0 -and (Get-ServiceValue $site $legacyId) -eq $legacyValue)
Remove-Site $site

# 20. [System] Server: the Control Program reads [System Services] only on the machine it names
#     (upper-cased, \\<machine>\ at the start). A secondary is refused naming the primary, a missing
#     value is refused, a padded value in another case for this machine is accepted.
$in = New-Inf @('TenantName=Contoso', 'Server=\\Primary01\Synthesys\') $callLoggerLines @($legacyLine)
$site = New-Site $in
$r = Invoke-Runbook $site
Check 'Secondary server: refused naming the primary' ($null -ne $r.Error -and "$($r.Error)" -like '*primary Synthesys server is PRIMARY01, not this machine (TESTSRV)*' -and "$($r.Error)" -like '*Run this runbook on PRIMARY01*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check 'Secondary server: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$in = New-Inf @('TenantName=Contoso') $callLoggerLines @($legacyLine)
$site = New-Site $in
$r = Invoke-Runbook $site
Check 'Server not set: refused' ($null -ne $r.Error -and "$($r.Error)" -like '*[[]System[]] Server is not set*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check 'Server not set: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$in = New-Inf @('TenantName=Contoso', 'Server = \\testsrv\synthesys\ ') $callLoggerLines @($legacyLine)
$expected = New-Inf @('TenantName=Contoso', 'Server = \\testsrv\synthesys\ ') $callLoggerLines @(";$legacyLine")
$site = New-Site $in
$r = Invoke-Runbook $site
Assert-Bytes 'Server for this machine, padded and in another case: accepted, legacy line commented out' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $r.Error })
Remove-Site $site

# 21. [<server> System Services] is loaded for each [Servers] ServerN naming this machine, compared
#     without case, with the header spelt as ServerN spells it: that spelling is checked too. A
#     ServerN naming another machine is not.
foreach ($case in @(@{ Server1 = 'Testsrv'; Section = 'Testsrv'; Fails = $true }, @{ Server1 = 'OTHERSRV'; Section = 'Othersrv'; Fails = $false })) {
    $in = ConvertTo-Bytes (@('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, $CRLF, '[Servers]', $CRLF, 'NoServers=2', $CRLF, "Server1=$($case.Server1)", $CRLF, 'Server2=SPARE', $CRLF, $CRLF, '[System Services]', $CRLF, $legacyLine, $CRLF, $CRLF, "[$($case.Section) System Services]", $CRLF, $legacyLine, $CRLF))
    $site = New-Site $in
    $r = Invoke-Runbook $site
    if ($case.Fails) {
        Check "ServerN spelling ($($case.Server1)): refused naming [$($case.Section) System Services]" ($null -ne $r.Error -and "$($r.Error)" -like "*[[]$($case.Section) System Services[]]*" -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
        Check "ServerN spelling ($($case.Server1)): INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
    }
    else {
        Check "ServerN for another machine ($($case.Server1)): its section is ignored, legacy retired" ($null -eq $r.Error -and ((Get-Requests $site) -join '|') -eq "Stop:$legacyId|ReloadServices") "$($r.Error)"
    }
    Remove-Site $site
}

# 22. A vertical tab before the executable: the Control Program trims it (CString::Trim) and reads a
#     CallLogger.exe line, so the runbook does too, and puts its ';' before the byte.
$vt = [string][char]0x0B
$in = New-Inf $systemLines $callLoggerLines @($telephonyLine, "$vt$legacyLine", $historyLine)
$expected = New-Inf $systemLines $callLoggerLines @($telephonyLine, ";$vt$legacyLine", $historyLine)
$site = New-Site $in
$r = Invoke-Runbook $site
Assert-Bytes 'Vertical tab before the executable: read as the legacy line, commented out' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $r.Error })
Check 'Vertical tab: legacy stopped and services reloaded' (((Get-Requests $site) -join '|') -eq "Stop:$legacyId|ReloadServices") "$((Get-Requests $site) -join '|')"
Remove-Site $site

# 23. An INF the deploy's registration script refuses is refused here first, before anything is
#     stopped: UTF-16, a bare CR line ending, a line over 1,023 bytes anywhere, a legacy line the
#     added ';' would take over 1,023 bytes, a Ctrl-Z before the end of [System Services]. A Ctrl-Z
#     after the section is accepted, as the deploy accepts it.
$utf16 = [System.Text.Encoding]::Unicode
$utf16Inf = [byte[]]($utf16.GetPreamble() + $utf16.GetBytes("[System]`r`nTenantName=Contoso`r`n$serverLine`r`n[System Services]`r`n$legacyLine`r`n"))
$legacy1023 = $legacyLine + ',' + ('y' * (1023 - $legacyLine.Length - 1))
$infCases = @(
    @{ Label = 'UTF-16'; Inf = $utf16Inf; Like = '*UTF-16 or UTF-32*' },
    @{ Label = 'bare CR'; Inf = (ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, "`r", '[System Services]', $CRLF, $legacyLine, $CRLF)); Like = '*bare carriage return*' },
    @{ Label = '1,025-byte comment'; Inf = (New-Inf $systemLines @(';' + ('x' * 1024)) @($legacyLine)); Like = '*is 1025 bytes long*' },
    @{ Label = '1,023-byte legacy line'; Inf = (New-Inf $systemLines $callLoggerLines @($legacy1023)); Like = "*With the ';' this runbook adds*" },
    @{ Label = 'Ctrl-Z in the section'; Inf = (ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, '[System Services]', $CRLF, $legacyLine, $CRLF, 0x1A, $CRLF)); Like = '*Ctrl-Z*' }
)
foreach ($case in $infCases) {
    $in = $case.Inf
    $site = New-Site $in
    $r = Invoke-Runbook $site
    Check "INF the deploy refuses ($($case.Label)): fails" ($null -ne $r.Error -and "$($r.Error)" -like $case.Like -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
    Check "INF the deploy refuses ($($case.Label)): INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
    Remove-Site $site
}
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, '[System Services]', $CRLF, $legacyLine, $CRLF, '[Trailer]', $CRLF, 0x1A)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF, '[System Services]', $CRLF, ";$legacyLine", $CRLF, '[Trailer]', $CRLF, 0x1A)
$site = New-Site $in
$r = Invoke-Runbook $site
Assert-Bytes 'Ctrl-Z after the section: accepted, legacy line commented out' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $r.Error })
Remove-Site $site

# 24. Without -ServerName the runbook takes this machine's name as the Control Program does: the
#     registry value MachineNameToUse under the Synthesys key, or the computer name without one.
$site = New-Site $typical
New-ItemProperty -LiteralPath $site.Key -Name 'MachineNameToUse' -Value 'testsrv' -PropertyType String | Out-Null
$r = Invoke-Runbook $site -ResolveServerName
Assert-Bytes 'MachineNameToUse names this machine (another case): legacy retired' $typicalAfter ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $r.Error })
Remove-Site $site
$site = New-Site $typical
New-ItemProperty -LiteralPath $site.Key -Name 'MachineNameToUse' -Value 'OTHERSRV' -PropertyType String | Out-Null
$r = Invoke-Runbook $site -ResolveServerName
Check 'MachineNameToUse names another machine: refused as a secondary' ($null -ne $r.Error -and "$($r.Error)" -like '*primary Synthesys server is TESTSRV, not this machine (OTHERSRV)*') "$($r.Error)"
Check 'MachineNameToUse names another machine: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$site = New-Site $typical
$r = Invoke-Runbook $site -ResolveServerName
Check 'No MachineNameToUse: the computer name is used' ($null -ne $r.Error -and "$($r.Error)" -like "*not this machine ($env:COMPUTERNAME)*") "$($r.Error)"
Remove-Site $site

# 25. A read-only INF is refused before legacy is stopped: the INF writer would refuse it anyway.
$site = New-Site $typical
Set-ItemProperty -LiteralPath $site.Inf -Name IsReadOnly -Value $true
$r = Invoke-Runbook $site
Check 'Read-only INF: refused before the stop' ($null -ne $r.Error -and "$($r.Error)" -like '*is read-only*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check 'Read-only INF: INF unchanged, nothing requested, legacy still Running' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0 -and (Get-ServiceValue $site $legacyId) -eq $legacyValue)
Set-ItemProperty -LiteralPath $site.Inf -Name IsReadOnly -Value $false
Remove-Site $site

# 26. What the Control Program reads is read from the text before the first Ctrl-Z, as its
#     text-mode reader stops there: a [System] Server after one is one it never sees.
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $legacyLine, $CRLF, '[Trailer]', $CRLF, 0x1A, $CRLF, '[System]', $CRLF, 'TenantName=Contoso', $CRLF, $serverLine, $CRLF)
$site = New-Site $in
$r = Invoke-Runbook $site
Check 'Server after a Ctrl-Z: refused as not set' ($null -ne $r.Error -and "$($r.Error)" -like '*[[]System[]] Server is not set*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check 'Server after a Ctrl-Z: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site

if (Test-Path -Path $registryRoot) {
    if ((Get-ChildItem -Path $registryRoot).Count -eq 0) { Remove-Item -Path $registryRoot -Force }
}
foreach ($name in $savedDotnetRoots.Keys) { [Environment]::SetEnvironmentVariable($name, $savedDotnetRoots[$name]) }

Write-Host ""
Write-Host "$script:passes passed, $script:failures failed"
if ($script:failures -gt 0) { exit 1 }
exit 0
