<#
.SYNOPSIS
    Byte-level tests for Scripts\add-api-to-synthesys-inf.ps1, the registration step of the API
    deploy template.

.DESCRIPTION
    Every case runs the script against a temp folder holding its own synthesys.inf and a fake
    Control Program on registry keys under HKCU, never the live C:\Synthesys or the HKLM keys. The
    fake follows the archived Control Program (SynthesysCoreServices at LegacyTFS f57d5d93): it
    deletes the Request value first and acts on it afterwards; on ReloadServices it re-reads
    [System Services] the way LookupServiceSection and EnumerateServices do (the header at column
    one in exact case, lines trimmed, blank and ; lines skipped, fields split on commas), lists each
    line it does not list yet as Stopped and drops entries whose executable is no longer in the INF;
    on Start:<id> it marks that entry Running; and it writes the time of day to TOD after every
    check, which the script waits on before it trusts the service list.

        powershell -NoProfile -File .\Tests\AddApiToSynthesysInf.Tests.ps1
        pwsh       -NoProfile -File .\Tests\AddApiToSynthesysInf.Tests.ps1

    Exits 0 when every case passes, 1 otherwise. Pure ASCII; fixtures are built from byte values.
#>

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $root 'Scripts\add-api-to-synthesys-inf.ps1'
$writerPath = Join-Path $root 'Scripts\Runbooks\Write-OctopusVariablesToInf.ps1'
. (Join-Path $PSScriptRoot 'InfTestHelpers.ps1')

function Pass([string]$Name) { $script:passes++; Write-Host "PASS  $Name" -ForegroundColor Green }
function Fail([string]$Name, [string]$Detail) { $script:failures++; Write-Host "FAIL  $Name" -ForegroundColor Red; if ($Detail) { Write-Host "      $Detail" } }
function Check([string]$Name, [bool]$Condition, [string]$Detail) { if ($Condition) { Pass $Name } else { Fail $Name $Detail } }

function Test-SameBytes([byte[]]$A, [byte[]]$B) {
    return ([Convert]::ToBase64String($A) -ceq [Convert]::ToBase64String($B))
}

function Get-FunctionText {
    param([string]$ScriptPath, [string]$Name)
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$tokens, [ref]$errors)
    $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true) | Select-Object -First 1
    if ($null -eq $fn) { return $null }
    return ($fn.Extent.Text -replace "`r`n", "`n")
}

# Each run owns its own registry subtree, so simultaneous runs under the two editions do not
# delete each other's fixtures.
$registryRoot = 'HKCU:\Software\NoeticaTests\AddApiToSynthesysInf\' + [guid]::NewGuid().ToString('N')
$package = 'CallLogger'
$newExe = 'StartCallLogger.bat'
$newLine = 'StartCallLogger.bat,CallLogger,CallLogger,30'
$historyInf = 'HistoryLogger.exe,HistoryLogger,Writes CRM history,40'
$historyId = '6f1c2b3a-3333-4333-8333-000000000003'
$historyValue = 'HistoryLogger,Writes CRM history, with a comma,HistoryLogger.exe,40,Running'
$staleId = '6f1c2b3a-2222-4222-8222-000000000002'
$staleRunning = 'CallLogger,CallLogger,StartCallLogger.bat,30,Running'
$staleStopped = 'CallLogger,CallLogger,StartCallLogger.bat,30,Stopped'
$staleStarting = 'CallLogger,CallLogger,StartCallLogger.bat,30,Starting'

function New-Site {
    # A temp folder with synthesys.inf holding $InfBytes, plus registry keys under HKCU: a
    # ControlPanel key and a ServicesManager key holding $Services (id -> value).
    param([byte[]]$InfBytes, [hashtable]$Services, [switch]$NoServicesKey)
    if ($null -eq $Services) { $Services = @{ $historyId = $historyValue } }
    $id = [guid]::NewGuid().ToString('N')
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) "addapi-$id"
    New-Item -ItemType Directory -Path $dir | Out-Null
    $inf = Join-Path $dir 'synthesys.inf'
    [System.IO.File]::WriteAllBytes($inf, $InfBytes)
    $key = "$registryRoot\$id"
    $control = "$key\ControlPanel"
    $servicesKey = "$key\ServicesManager"
    New-Item -Path $control -Force | Out-Null
    if (-not $NoServicesKey) {
        New-Item -Path $servicesKey -Force | Out-Null
        foreach ($entry in $Services.GetEnumerator()) {
            New-ItemProperty -LiteralPath $servicesKey -Name $entry.Key -Value $entry.Value -PropertyType String | Out-Null
        }
    }
    return [PSCustomObject]@{
        Dir      = $dir
        Inf      = $inf
        Key      = $key
        Control  = $control
        Services = $servicesKey
        Log      = Join-Path $dir 'requests.log'
    }
}

function Remove-Site($Site) {
    Get-ChildItem -LiteralPath $Site.Dir -Force -Recurse | ForEach-Object { if (-not $_.PSIsContainer) { $_.IsReadOnly = $false } }
    Remove-Item -LiteralPath $Site.Dir -Recurse -Force
    Remove-Item -Path $Site.Key -Recurse -Force
}

function Get-Requests($Site) {
    # The requests the fake Control Program took, in order.
    Start-Sleep -Milliseconds 300
    if (-not (Test-Path -LiteralPath $Site.Log)) { return @() }
    return @(Get-Content -LiteralPath $Site.Log)
}

function Get-Entries($Site) {
    # Id, Name, Executable and Status of each entry the fake Control Program lists.
    $entries = @()
    if (-not (Test-Path -LiteralPath $Site.Services)) { return $entries }
    $item = Get-ItemProperty -LiteralPath $Site.Services
    foreach ($property in $item.PSObject.Properties) {
        if ($property.Name -like 'PS*') { continue }
        $fields = ([string]$property.Value).Split(',')
        if ($fields.Count -lt 5) { continue }
        $entries += [PSCustomObject]@{ Id = $property.Name; Name = $fields[0]; Executable = $fields[$fields.Count - 3]; Status = $fields[$fields.Count - 1] }
    }
    return $entries
}

function Get-OtherFiles($Site) {
    # Files in the site folder other than the fixtures (staging or backup files left behind).
    return @(Get-ChildItem -LiteralPath $Site.Dir -Force -File | Where-Object { $_.Name -notin @('synthesys.inf', 'requests.log') } | ForEach-Object Name)
}

function Start-FakeControlProgram {
    # Normal: takes every request (deletes Request, then acts, then writes TOD, as the real one
    # does once a second). ReloadServices re-reads [System Services] from the INF, lists each line
    # not listed yet as Stopped and drops entries whose executable the INF no longer has. Start:<id>
    # marks that entry Running.
    # ReloadAddsNothing: takes the reload, changes nothing.  NoReload: never takes a request.
    # SlowRefreshDropsAll: takes the reload, waits 1.5 s (the refresh running), then drops every
    # entry, the way a line the Control Program could not read disappears on refresh.
    # StartIgnored: takes the start, leaves the status.  StartStuck: sets Starting.
    # StartThenStops: the entry reads Running, then Stopped 1.5 s later.
    # StartingElsewhereStops: an entry that reads Starting settles at Running, then Stopped 2 s later.
    # FreezesAfterStart: as Normal, but no TOD or status change from 1 s after the start.
    # StallsThenStops: as Normal, then no TOD for 7 s from 1 s after the start; TOD resumes 1.5 s before
    # the entry reads Stopped.
    # WhenTold: as Normal, until the test writes a Tell value: Die stops the entry, Freeze hangs the fake, and
    # Stall writes no TOD for 4.2 s and stops the entry 2 s after that.
    # StartingSettlesRunning / StartingSettlesStopped: as Normal, and 1.5 s after the reload every
    # entry that reads Starting settles at Running or Stopped, as a worker coming up (or failing)
    # on its own would.  QueuedStart: as Normal, but right after the reload someone else queues
    # Start:<id> for the StartCallLogger.bat entry; the fake leaves that request pending for 2 s,
    # then takes it, marks the entry Starting and lets it settle at Running 1.5 s later.
    # SlowEarlierRequest: a Stop:x request queued before the script ran is taken only 3.5 s after
    # the fake starts, and the reload is taken 2 s after it is first seen; each wait fits a 5 s
    # timeout, the two together do not.  NoHeartbeat: never writes TOD.
    param($Site, [string]$Behaviour = 'Normal')
    return Start-Job -ArgumentList $Site.Inf, $Site.Services, $Site.Control, $Site.Log, $Behaviour, 90 -ScriptBlock {
        param($inf, $services, $control, $log, $behaviour, $seconds)
        $header = '[System Services]'
        $latin1 = [System.Text.Encoding]::GetEncoding(28591)
        function Read-InfServices {
            # exe -> Name,Description,Executable,Priority as the Control Program would build them.
            $found = [ordered]@{}
            $bytes = [System.IO.File]::ReadAllBytes($inf)
            $skip = 0
            if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $skip = 3 }
            $text = $latin1.GetString($bytes, $skip, $bytes.Length - $skip)
            $lines = @($text -split "\r\n|\n|\r")
            $start = -1
            for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i].StartsWith($header, [StringComparison]::Ordinal)) { $start = $i; break } }
            if ($start -lt 0) { return $found }
            for ($i = $start + 1; $i -lt $lines.Count; $i++) {
                $line = $lines[$i].Trim([char[]]" `t")
                if ($line.Length -eq 0 -or $line[0] -eq ';') { continue }
                if ($line[0] -eq '[' -and $line.IndexOf(']') -gt 0) { break }
                $fields = @($line.Split(',') | ForEach-Object { $_.Trim([char[]]" `t") })
                if ($fields.Count -lt 2 -or $fields[0].Length -eq 0 -or $fields[1].Length -eq 0) { continue }
                $desc = ''; $prio = 0
                if ($fields.Count -ge 4) { $desc = $fields[2]; $prio = $fields[3] } elseif ($fields.Count -eq 3) { $prio = $fields[2] }
                if (-not $found.Contains($fields[0])) { $found[$fields[0]] = "$($fields[1]),$desc,$($fields[0]),$prio" }
            }
            return $found
        }
        function Get-Listed {
            $listed = @{}
            if (-not (Test-Path -LiteralPath $services)) { return $listed }
            foreach ($property in (Get-ItemProperty -LiteralPath $services).PSObject.Properties) {
                if ($property.Name -like 'PS*') { continue }
                $fields = ([string]$property.Value).Split(',')
                if ($fields.Count -ge 5) { $listed[$property.Name] = $fields[$fields.Count - 3].Trim() }
            }
            return $listed
        }
        $tick = 0
        $reloadAt = $null
        $queuedAt = $null
        $queuedTakenAt = $null
        $startedAt = Get-Date
        $reloadSeenAt = $null
        # Ready tells the test the fake is polling; the script ignores values it does not know.
        Set-ItemProperty -LiteralPath $control -Name 'Ready' -Value '1'
        $end = (Get-Date).AddSeconds($seconds)
        while ((Get-Date) -lt $end) {
            if ($null -ne $queuedTakenAt -and ((Get-Date) - $queuedTakenAt).TotalMilliseconds -gt 1500) {
                foreach ($property in (Get-ItemProperty -LiteralPath $services).PSObject.Properties) {
                    if ($property.Name -like 'PS*') { continue }
                    $value = [string]$property.Value
                    if ($value.EndsWith(',Starting')) { Set-ItemProperty -LiteralPath $services -Name $property.Name -Value ($value.Substring(0, $value.LastIndexOf(',') + 1) + 'Running') }
                }
            }
            if ($null -ne $reloadAt -and $behaviour -like 'StartingSettles*' -and ((Get-Date) - $reloadAt).TotalMilliseconds -gt 1500) {
                $settled = if ($behaviour -eq 'StartingSettlesRunning') { 'Running' } else { 'Stopped' }
                foreach ($property in (Get-ItemProperty -LiteralPath $services).PSObject.Properties) {
                    if ($property.Name -like 'PS*') { continue }
                    $value = [string]$property.Value
                    if ($value.EndsWith(',Starting')) { Set-ItemProperty -LiteralPath $services -Name $property.Name -Value ($value.Substring(0, $value.LastIndexOf(',') + 1) + $settled) }
                }
            }
            if ($behaviour -eq 'FreezesAfterStart' -and $null -ne $ranAt -and ((Get-Date) - $ranAt).TotalMilliseconds -gt 1000) { Start-Sleep -Seconds 60 }
            if ($behaviour -eq 'StallsThenStops' -and $null -ne $ranAt) {
                $age = ((Get-Date) - $ranAt).TotalMilliseconds
                if ($age -gt 1000 -and -not $stalled) { $stalled = $true; Start-Sleep -Seconds 7 }
                elseif ($age -gt 9500) { Set-ItemProperty -LiteralPath $services -Name $ranId -Value ((Get-ItemProperty -LiteralPath $services).$ranId -replace ',Running$', ',Stopped') }
            }
            if ($behaviour -eq 'WhenTold' -and $null -ne $ranAt) {
                $told = (Get-ItemProperty -LiteralPath $control -Name 'Tell' -ErrorAction SilentlyContinue).Tell
                if ($told -eq 'Freeze') { Start-Sleep -Seconds 60 }
                if ($told -eq 'Stall' -and $null -eq $stopAt) { Start-Sleep -Milliseconds 4200; $stopAt = (Get-Date).AddSeconds(2) }
                if ($told -eq 'Die' -or ($null -ne $stopAt -and (Get-Date) -ge $stopAt)) {
                    Set-ItemProperty -LiteralPath $services -Name $ranId -Value ((Get-ItemProperty -LiteralPath $services).$ranId -replace ',Running$', ',Stopped')
                }
            }
            if ($behaviour -eq 'StartingElsewhereStops' -and $null -ne $reloadAt) {
                $age = ((Get-Date) - $reloadAt).TotalMilliseconds
                $from, $to = if ($age -gt 3500) { ',Running$', ',Stopped' } elseif ($age -gt 1500) { ',Starting$', ',Running' } else { '^$', '' }
                foreach ($property in (Get-ItemProperty -LiteralPath $services).PSObject.Properties) {
                    if ($property.Name -notlike 'PS*' -and $property.Value -like '*StartCallLogger.bat*' -and $property.Value -match $from) { Set-ItemProperty -LiteralPath $services -Name $property.Name -Value ($property.Value -replace $from, $to) }
                }
            }
            if ($behaviour -eq 'StartThenStops' -and $null -ne $ranAt -and ((Get-Date) - $ranAt).TotalMilliseconds -gt 1500) {
                Set-ItemProperty -LiteralPath $services -Name $ranId -Value ((Get-ItemProperty -LiteralPath $services).$ranId -replace ',Running$', ',Stopped')
            }
            $item = Get-ItemProperty -LiteralPath $control -Name 'Request' -ErrorAction SilentlyContinue
            if ($null -ne $item) {
                $request = [string]$item.Request
                $take = -not ($behaviour -eq 'NoReload')
                if ($behaviour -eq 'SlowEarlierRequest') {
                    if ($request -eq 'Stop:x' -and ((Get-Date) - $startedAt).TotalMilliseconds -lt 3500) { $take = $false }
                    if ($request -eq 'ReloadServices') {
                        if ($null -eq $reloadSeenAt) { $reloadSeenAt = Get-Date }
                        if (((Get-Date) - $reloadSeenAt).TotalMilliseconds -lt 2000) { $take = $false }
                    }
                }
                if ($null -ne $queuedAt -and $null -eq $queuedTakenAt -and $request -like 'Start:*') {
                    # The queued start stays pending for 2 s, then is taken and leaves the entry Starting.
                    if (((Get-Date) - $queuedAt).TotalMilliseconds -lt 2000) { $take = $false }
                    else { $queuedTakenAt = Get-Date }
                }
                if ($take) {
                    # The real Control Program deletes the request before it acts on it.
                    Remove-ItemProperty -LiteralPath $control -Name 'Request'
                    Add-Content -LiteralPath $log -Value $request -Encoding Ascii
                    if ($request -eq 'ReloadServices') {
                        $reloadAt = Get-Date
                        if ($behaviour -eq 'SlowRefreshDropsAll') {
                            Start-Sleep -Milliseconds 1500
                            foreach ($id in @((Get-Listed).Keys)) { Remove-ItemProperty -LiteralPath $services -Name $id }
                        }
                        elseif ($behaviour -ne 'ReloadAddsNothing') {
                            if (-not (Test-Path -LiteralPath $services)) { New-Item -Path $services -Force | Out-Null }
                            $wanted = Read-InfServices
                            $listed = Get-Listed
                            foreach ($id in @($listed.Keys)) {
                                if (-not $wanted.Contains($listed[$id])) { Remove-ItemProperty -LiteralPath $services -Name $id }
                            }
                            foreach ($exe in $wanted.Keys) {
                                if ($listed.Values -notcontains $exe) {
                                    New-ItemProperty -LiteralPath $services -Name ([guid]::NewGuid().ToString()) -Value "$($wanted[$exe]),Stopped" -PropertyType String | Out-Null
                                }
                            }
                        }
                    }
                    elseif ($request -like 'Start:*') {
                        $id = $request.Substring(6)
                        $entry = Get-ItemProperty -LiteralPath $services -Name $id -ErrorAction SilentlyContinue
                        if ($null -ne $entry -and $behaviour -ne 'StartIgnored') {
                            $value = [string]$entry.$id
                            $cut = $value.LastIndexOf(',')
                            $status = if ($behaviour -eq 'StartStuck' -or $behaviour -eq 'QueuedStart') { 'Starting' } else { 'Running' }
                            Set-ItemProperty -LiteralPath $services -Name $id -Value ($value.Substring(0, $cut + 1) + $status)
                            $ranAt = Get-Date; $ranId = $id
                        }
                    }
                    if ($request -eq 'ReloadServices' -and $behaviour -eq 'QueuedStart') {
                        foreach ($property in (Get-ItemProperty -LiteralPath $services).PSObject.Properties) {
                            if ($property.Name -like 'PS*') { continue }
                            $fields = ([string]$property.Value).Split(',')
                            if ($fields.Count -ge 5 -and $fields[$fields.Count - 3].Trim() -eq 'StartCallLogger.bat') {
                                New-ItemProperty -LiteralPath $control -Name 'Request' -Value "Start:$($property.Name)" -PropertyType String -Force | Out-Null
                                $queuedAt = Get-Date
                            }
                        }
                    }
                }
            }
            if ($behaviour -ne 'NoHeartbeat') {
                $tick++
                Set-ItemProperty -LiteralPath $control -Name 'TOD' -Value ((Get-Date).ToString('HH:mm:ss') + ".$tick")
            }
            Start-Sleep -Milliseconds 100
        }
    }
}

function Invoke-Script {
    # Runs the script on $Site with a fake Control Program (unless -NoControlProgram). Returns the
    # error, or $null on success, and the INF's bytes afterwards.
    # -SlowRead @{ Of = 'Status' or 'Heartbeat'; After; Tell; Seconds }: After seconds from the service first
    # reading Running, one read of that key takes its value, tells the fake Tell, and returns Seconds later.
    param($Site, [string]$Behaviour = 'Normal', [switch]$UseOctopusVariables, [string]$Package = $script:package, [int]$Timeout = 5, [int]$StartTimeout = 4, [int]$Settle = 0, [switch]$NoControlProgram, [switch]$ClockJumps, [hashtable]$SlowRead)
    $job = $null
    if (-not $NoControlProgram) {
        $job = Start-FakeControlProgram $Site $Behaviour
        # Wait until the fake is polling and, unless it never writes one, has written its first TOD;
        # a fixed pause is not enough when both editions' suites run at once.
        $ready = (Get-Date).AddSeconds(20)
        while ((Get-Date) -lt $ready) {
            $item = Get-ItemProperty -LiteralPath $Site.Control -ErrorAction SilentlyContinue
            $isReady = ($null -ne $item) -and ($null -ne $item.PSObject.Properties['Ready'])
            if ($isReady -and ($Behaviour -eq 'NoHeartbeat' -or $null -ne $item.PSObject.Properties['TOD'])) { break }
            Start-Sleep -Milliseconds 100
        }
        if ((Get-Date) -ge $ready) { throw "The fake Control Program did not become ready for $($Site.Dir)" }
    }
    if ($ClockJumps) {
        # The script sees the clock go forward an hour, 1.5 s after the service first reads Running.
        $clock = @{ Running = $null; Services = $Site.Services }
        function Get-Date {
            if ($null -eq $clock.Running) {
                $listed = (Get-ItemProperty -LiteralPath $clock.Services).PSObject.Properties | Where-Object { $_.Value -like '*StartCallLogger.bat*,Running' }
                if ($listed) { $clock.Running = [System.Diagnostics.Stopwatch]::StartNew() }
            }
            $now = [datetime]::Now
            if ($null -ne $clock.Running -and $clock.Running.Elapsed.TotalSeconds -gt 1.5) { $now = $now.AddHours(1) }
            return $now
        }
    }
    if ($SlowRead) {
        $slow = @{ Running = $null; Done = $false; Site = $Site; LastHeartbeatRead = [System.Diagnostics.Stopwatch]::StartNew() }
        function Get-ItemProperty {
            $value = Microsoft.PowerShell.Management\Get-ItemProperty @args
            $isStatus = $args -contains $slow.Site.Services
            $isHeartbeat = $args -contains $slow.Site.Control
            # Two heartbeat reads close together are the script noting the current TOD, not polling for a new one.
            $isPoll = $isHeartbeat -and $slow.LastHeartbeatRead.ElapsedMilliseconds -ge 200
            if ($isHeartbeat) { $slow.LastHeartbeatRead.Restart() }
            if ($null -eq $slow.Running) {
                if ($isStatus -and @($value.PSObject.Properties | Where-Object { $_.Value -like '*StartCallLogger.bat*,Running' }).Count) { $slow.Running = [System.Diagnostics.Stopwatch]::StartNew() }
            }
            elseif (-not $slow.Done -and $slow.Running.Elapsed.TotalSeconds -ge $SlowRead.After -and $(if ($SlowRead.Of -eq 'Status') { $isStatus } else { $isPoll })) {
                $slow.Done = $true
                Set-ItemProperty -LiteralPath $slow.Site.Control -Name 'Tell' -Value $SlowRead.Tell
                Start-Sleep -Milliseconds ([int]($SlowRead.Seconds * 1000))
            }
            return $value
        }
    }
    $err = $null
    try {
        if ($UseOctopusVariables) {
            $OctopusParameters = @{ 'Synthesys.Inf' = $Site.Inf; 'Octopus.Action[Deploy latest package].Package.PackageId' = $Package }
            & $scriptPath -ServicesManagerPath $Site.Services -ControlPanelPath $Site.Control -ReloadTimeoutSeconds $Timeout -StartTimeoutSeconds $StartTimeout -SettleSeconds $Settle 6>$null | Out-Null
        }
        else {
            & $scriptPath -InfPath $Site.Inf -PackageName $Package -ServicesManagerPath $Site.Services -ControlPanelPath $Site.Control -ReloadTimeoutSeconds $Timeout -StartTimeoutSeconds $StartTimeout -SettleSeconds $Settle 6>$null | Out-Null
        }
    }
    catch { $err = $_ }
    finally {
        if ($null -ne $job) { Stop-Job -Job $job; Remove-Job -Job $job -Force }
    }
    return [PSCustomObject]@{ Error = $err; Bytes = [System.IO.File]::ReadAllBytes($Site.Inf) }
}

function Test-Registered($Site, $Result) {
    # The script succeeded, the fake took a reload then a start for the one entry, which is Running.
    $requests = @(Get-Requests $Site)
    $entry = @(Get-Entries $Site | Where-Object { $_.Executable -eq $newExe })
    return ($null -eq $Result.Error) -and $entry.Count -eq 1 -and $entry[0].Status -eq 'Running' -and ($requests -join '|') -eq "ReloadServices|Start:$($entry[0].Id)" -and (Get-OtherFiles $Site).Count -eq 0
}

function Format-Result($Site, $Result) {
    return "error: $($Result.Error); requests: $((Get-Requests $Site) -join ' | '); entries: $((Get-Entries $Site | ForEach-Object { "$($_.Executable)=$($_.Status)" }) -join ' '); other files: $((Get-OtherFiles $Site) -join ', ')"
}

function Test-NothingRequested($Site) { return (Get-Requests $Site).Count -eq 0 }

Write-Host "add-api-to-synthesys-inf.ps1 tests under PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

# 1. The ASCII rewrite: a Windows-1252 byte on an unrelated line survives, the new line is appended
#    after the section's last line with its CRLF, and the service is reloaded and started.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, 'Note=Caf', $eAcute, $CRLF, $CRLF, '[System Services]', $CRLF, $historyInf, $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, 'Note=Caf', $eAcute, $CRLF, $CRLF, '[System Services]', $CRLF, $historyInf, $CRLF, $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Windows-1252 byte on an unrelated line is preserved; line appended' (Test-SameBytes $r.Bytes $expected) (Format-Bytes $r.Bytes)
Check 'Typical INF: reloaded, listed, started by id and Running' (Test-Registered $site $r) (Format-Result $site $r)
Remove-Site $site

# 2. Every byte value except NUL, Ctrl-Z, CR and LF survives on an unrelated line before the
#    section, and a Ctrl-Z after the section is left alone. (NUL is refused as a sign of UTF-16 or
#    UTF-32 without a byte order mark; a Ctrl-Z before the end of the section is refused because the
#    Control Program's text-mode reader stops there.)
$all = [byte[]](1..255 | Where-Object { $_ -ne 10 -and $_ -ne 13 -and $_ -ne 26 })
$in = ConvertTo-Bytes @('[Other]', $CRLF, 'Blob=', $all, $CRLF, '[System Services]', $CRLF, $historyInf, $CRLF, '[Tail]', $CRLF, 'Z=', 26, $CRLF)
$expected = ConvertTo-Bytes @('[Other]', $CRLF, 'Blob=', $all, $CRLF, '[System Services]', $CRLF, $historyInf, $CRLF, $newLine, $CRLF, '[Tail]', $CRLF, 'Z=', 26, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'All 252 other byte values before the section are preserved; a Ctrl-Z after it is left alone' (Test-SameBytes $r.Bytes $expected) (Format-Result $site $r)
Remove-Site $site
$in = ConvertTo-Bytes @('[Other]', $CRLF, 'Z=', 26, $CRLF, '[System Services]', $CRLF, $historyInf, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Ctrl-Z before the section: refused, INF unchanged, nothing requested' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*Ctrl-Z*' -and (Test-NothingRequested $site)) (Format-Result $site $r)
Remove-Site $site
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, '; note', 26, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Ctrl-Z inside the section: refused, INF unchanged, nothing requested' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*Ctrl-Z*' -and (Test-NothingRequested $site)) (Format-Result $site $r)
Remove-Site $site
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, 'X=', 0, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'NUL byte: refused as BOM-less UTF-16, INF unchanged, nothing requested' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*holds NUL bytes*' -and (Test-NothingRequested $site)) (Format-Result $site $r)
Remove-Site $site
$in = [byte[]]([System.Text.Encoding]::Unicode.GetPreamble() + [System.Text.Encoding]::Unicode.GetBytes("[System Services]`r`n$historyInf`r`n"))
$site = New-Site $in
$r = Invoke-Script $site
Check 'UTF-16 INF: refused, the Control Program cannot read it, nothing requested' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*UTF-16 or UTF-32*' -and (Test-NothingRequested $site)) (Format-Result $site $r)
Remove-Site $site
$in = ConvertTo-Bytes @('[System]', $CR, 'A=1', $CR, '[System Services]', $CRLF, $historyInf, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Bare CR line ending: refused, nothing requested' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*bare carriage return*' -and (Test-NothingRequested $site)) (Format-Result $site $r)
Remove-Site $site
# The Control Program reads at most 1,023 bytes of a line at a time: a 1,023-byte comment is one
# line to it and is fine; a 1,024-byte one, here a comment that carries "[Other]" past the
# boundary, would be read as two lines with a header in the second, so it is refused.
$longOk = '; ' + ('x' * 1021)
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $longOk, $CRLF, $historyInf, $CRLF)
$expected = ConvertTo-Bytes @('[System Services]', $CRLF, $longOk, $CRLF, $historyInf, $CRLF, $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'A 1,023-byte line is accepted and preserved' ((Test-SameBytes $r.Bytes $expected) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site
$longBad = '; ' + ('x' * 1021) + '[Other]'
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $longBad, $CRLF, $historyInf, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'A line over 1,023 bytes: refused, INF unchanged, nothing requested' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*1,023 bytes*' -and (Test-NothingRequested $site)) (Format-Result $site $r)
Remove-Site $site

# 3. A UTF-8 BOM and a UTF-8 value elsewhere are kept.
$bom = [byte[]](0xEF, 0xBB, 0xBF)
$in = ConvertTo-Bytes @($bom, '[System]', $CRLF, 'Note=Caf', $eAcuteUtf8, $CRLF, '[System Services]', $CRLF, $historyInf, $CRLF)
$expected = ConvertTo-Bytes @($bom, '[System]', $CRLF, 'Note=Caf', $eAcuteUtf8, $CRLF, '[System Services]', $CRLF, $historyInf, $CRLF, $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'UTF-8 BOM and UTF-8 bytes are preserved' ((Test-SameBytes $r.Bytes $expected) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 4. The section in the middle of the file: the line goes after the last service line, and the
#    blank lines and the next sections keep their bytes. Nothing else in the file is tidied.
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, $CRLF, $CRLF, '[Next]', $CRLF, 'K=V', $CRLF, $CRLF, $CRLF, $CRLF, '[Last]', $CRLF)
$expected = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, $newLine, $CRLF, $CRLF, $CRLF, '[Next]', $CRLF, 'K=V', $CRLF, $CRLF, $CRLF, $CRLF, '[Last]', $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Line inserted after the last service line; blank lines and later sections untouched' ((Test-SameBytes $r.Bytes $expected) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 5. A comment at the end of the section counts as its last line.
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, '; end of services', $CRLF, '[Next]', $CRLF)
$expected = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, '; end of services', $CRLF, $newLine, $CRLF, '[Next]', $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Line inserted after a trailing comment line' ((Test-SameBytes $r.Bytes $expected) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 6. LF endings: the new line uses LF.
$in = ConvertTo-Bytes @('[System Services]', $LF, $historyInf, $LF)
$expected = ConvertTo-Bytes @('[System Services]', $LF, $historyInf, $LF, $newLine, $LF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'LF file: the new line ends with LF' ((Test-SameBytes $r.Bytes $expected) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 7. A last line without an ending gets one, and the new line gets the same.
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf)
$expected = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Unterminated last line gains an ending before the new line' ((Test-SameBytes $r.Bytes $expected) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 8. An empty section: the line goes right after the header.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'A=1', $CRLF, '[System Services]', $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'A=1', $CRLF, '[System Services]', $CRLF, $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Empty section: line inserted after the header' ((Test-SameBytes $r.Bytes $expected) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 9. Text after the header is allowed: the Control Program matches the header as a prefix.
$in = ConvertTo-Bytes @('[System Services] ; services', $CRLF, $historyInf, $CRLF)
$expected = ConvertTo-Bytes @('[System Services] ; services', $CRLF, $historyInf, $CRLF, $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Header with trailing text: accepted as the Control Program accepts it' ((Test-SameBytes $r.Bytes $expected) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 10. An indented or differently cased header is not the section: the Control Program needs it at
#     column one in exact case. Nothing is written into it.
foreach ($case in @(@{ Name = 'indented'; Header = '  [System Services]' }, @{ Name = 'lower-case'; Header = '[system services]' })) {
    $in = ConvertTo-Bytes @($case.Header, $CRLF, $historyInf, $CRLF)
    $site = New-Site $in
    $r = Invoke-Script $site
    Check "Header $($case.Name): not the section, fails, INF unchanged, nothing requested" ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*starts with [[]System Services] at column one*' -and (Test-NothingRequested $site)) (Format-Result $site $r)
    Remove-Site $site
}

# 11. An indented header ahead of a real one: the line goes under the real one.
$in = ConvertTo-Bytes @(' [System Services]', $CRLF, 'Other.exe,Other,Other,40', $CRLF, '[System Services]', $CRLF, $historyInf, $CRLF)
$expected = ConvertTo-Bytes @(' [System Services]', $CRLF, 'Other.exe,Other,Other,40', $CRLF, '[System Services]', $CRLF, $historyInf, $CRLF, $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Indented header before the real one: line goes under the real one' ((Test-SameBytes $r.Bytes $expected) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 12. The line is already there: nothing is written, the service is still reloaded and started.
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Existing line: INF unchanged, still reloaded and started' ((Test-SameBytes $r.Bytes $in) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 13. An active line with the same executable and other fields is this service too: not added twice.
$in = ConvertTo-Bytes @('[System Services]', $CRLF, '  StartCallLogger.bat , CallLogger , Statistics , 40', $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Existing line with other fields: INF unchanged, reloaded and started' ((Test-SameBytes $r.Bytes $in) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 14. A commented-out copy of the line, the state after a rollback: the step fails before anything
#     is written, reloaded or started, and says to remove the ';'.
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, ';', $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Commented-out line: fails up front, INF unchanged, nothing requested' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*only as a comment*' -and (Test-NothingRequested $site)) (Format-Result $site $r)
Remove-Site $site
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, ';; StartCallLogger.bat, CallLogger, Custom description, 30', $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Commented-out line with other fields: still the rollback state, fails up front' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*only as a comment*' -and (Test-NothingRequested $site)) (Format-Result $site $r)
Remove-Site $site
foreach ($case in @(@{ Name = 'vertical tab'; Byte = 11 }, @{ Name = 'form feed'; Byte = 12 })) {
    # The Control Program trims these too (CString::Trim) before it looks for the ';'.
    $in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, $case.Byte, ';', $newLine, $CRLF)
    $site = New-Site $in
    $r = Invoke-Script $site
    Check "Commented-out line behind a $($case.Name): still the rollback state, fails up front" ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*only as a comment*' -and (Test-NothingRequested $site)) (Format-Result $site $r)
    Remove-Site $site
}

# 15. No [System Services] section: the step fails before anything is reloaded or started.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'A=1', $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Missing section: fails, INF unchanged, nothing requested' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*starts with [[]System Services] at column one*' -and (Test-NothingRequested $site)) (Format-Result $site $r)
Remove-Site $site

# 16. A read-only INF cannot be written: the step fails there, nothing is reloaded or started.
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF)
$site = New-Site $in
Set-ItemProperty -LiteralPath $site.Inf -Name IsReadOnly -Value $true
$r = Invoke-Script $site
Check 'Read-only INF: fails, INF unchanged, nothing requested' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*read-only*' -and (Test-NothingRequested $site) -and (Get-OtherFiles $site).Count -eq 0) (Format-Result $site $r)
Remove-Site $site

# 17. The Control Program takes the reload but does not list the new entry: the step fails and
#     says the INF is already updated. No start is requested.
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF)
$expected = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site -Behaviour 'ReloadAddsNothing'
Check 'Reload lists nothing: fails after the INF update, no start' ((Test-SameBytes $r.Bytes $expected) -and "$($r.Error)" -like '*does not list StartCallLogger.bat*' -and "$($r.Error)" -like '*holds the CallLogger line*' -and ((Get-Requests $site) -join '|') -eq 'ReloadServices') (Format-Result $site $r)
Remove-Site $site

# 18. Nothing takes the reload request: the step fails at the deadline. A Control Program that has
#     stopped leaves its last TOD behind, so the fixture carries one.
$site = New-Site $in
New-ItemProperty -LiteralPath $site.Control -Name 'TOD' -Value '09:00:00' -PropertyType String | Out-Null
$r = Invoke-Script $site -NoControlProgram
Check 'No Control Program: fails after the INF update' ((Test-SameBytes $r.Bytes $expected) -and "$($r.Error)" -like '*did not take the reload request*') (Format-Result $site $r)
Remove-Site $site

# 19. An earlier request nobody takes: the step fails without sending its own, and leaves it alone.
$site = New-Site $in
New-ItemProperty -LiteralPath $site.Control -Name 'TOD' -Value '09:00:00' -PropertyType String | Out-Null
New-ItemProperty -LiteralPath $site.Control -Name 'Request' -Value 'Stop:x' -PropertyType String | Out-Null
$r = Invoke-Script $site -NoControlProgram
$request = (Get-ItemProperty -LiteralPath $site.Control -Name 'Request').Request
Check 'Earlier request pending: fails, its request is left alone' ((Test-SameBytes $r.Bytes $expected) -and "$($r.Error)" -like '*did not take the reload request*' -and $request -eq 'Stop:x') (Format-Result $site $r)
Remove-Site $site

# 20. No ServicesManager key yet: that is no entries, not an error; the reload creates it.
$site = New-Site $in -NoServicesKey
$r = Invoke-Script $site
Check 'Missing ServicesManager key: registered once the reload creates it' ((Test-SameBytes $r.Bytes $expected) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 21. As an Octopus step: the INF path and package name come from the deployment's variables.
$site = New-Site $in
$r = Invoke-Script $site -UseOctopusVariables
Check 'Octopus variables supply the INF path and package name' ((Test-SameBytes $r.Bytes $expected) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 22. A package name the service line cannot carry is refused.
$site = New-Site $in
$r = Invoke-Script $site -Package 'Call,Logger'
Check 'Package name with a comma: refused, nothing changed' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*cannot carry*' -and (Test-NothingRequested $site)) (Format-Result $site $r)
Remove-Site $site

# 23. A stale Running entry from before the reload is not taken as proof: the Control Program
#     deletes the request before it refreshes, so the script waits for its next check. Here the
#     refresh drops the entry 1.5 s after the request was taken, and the step fails instead of
#     reporting success from the stale entry. No start is requested.
$site = New-Site $in -Services @{ $historyId = $historyValue; $staleId = $staleRunning }
$r = Invoke-Script $site -Behaviour 'SlowRefreshDropsAll'
Check 'Stale Running entry dropped by the refresh: fails, no start' ("$($r.Error)" -like '*does not list StartCallLogger.bat*' -and ((Get-Requests $site) -join '|') -eq 'ReloadServices') (Format-Result $site $r)
Remove-Site $site

# 24. The entry already reads Running after the reload (a redeploy that did not stop it): nothing
#     is started.
$withLine = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, $newLine, $CRLF)
$site = New-Site $withLine -Services @{ $historyId = $historyValue; $staleId = $staleRunning }
$r = Invoke-Script $site
Check 'Entry already Running: no start requested' ($null -eq $r.Error -and ((Get-Requests $site) -join '|') -eq 'ReloadServices') (Format-Result $site $r)
Remove-Site $site

# 25. Two entries for the executable: there is no single service to start, so the step fails.
$site = New-Site $withLine -Services @{ $staleId = $staleStopped; '6f1c2b3a-4444-4444-8444-000000000004' = $staleStopped }
$r = Invoke-Script $site
Check 'Two entries for the executable: fails, no start' ("$($r.Error)" -like '*lists 2 entries for StartCallLogger.bat*' -and ((Get-Requests $site) -join '|') -eq 'ReloadServices') (Format-Result $site $r)
Remove-Site $site

# 25b. Another entry with the same service name (a legacy CallLogger.exe still registered as
#      CallLogger): the Control Program reports Running by window title, so the two cannot be told
#      apart. The step fails naming both executables, and nothing is started.
$legacyInf = 'CallLogger.exe,CallLogger,Populates Phoenix_Statistics,40'
$legacyId = '6f1c2b3a-1111-4111-8111-000000000001'
$legacyValue = 'CallLogger,Populates Phoenix_Statistics,CallLogger.exe,40,Running'
$in2 = ConvertTo-Bytes @('[System Services]', $CRLF, $legacyInf, $CRLF, $historyInf, $CRLF)
$site = New-Site $in2 -Services @{ $historyId = $historyValue; $legacyId = $legacyValue }
$r = Invoke-Script $site
Check 'Legacy entry with the same name: fails naming both executables, no start' ("$($r.Error)" -like "*another entry named 'CallLogger'*" -and "$($r.Error)" -like '*CallLogger.exe*' -and ((Get-Requests $site) -join '|') -eq 'ReloadServices') (Format-Result $site $r)
Remove-Site $site

# 26. The start is taken but the entry never reads Running: the step fails with the status seen.
$site = New-Site $in
$r = Invoke-Script $site -Behaviour 'StartIgnored'
$requests = @(Get-Requests $site)
Check 'Start ignored: fails naming Stopped, start was requested by id' ("$($r.Error)" -like "*reads 'Stopped'*" -and $requests.Count -eq 2 -and $requests[1] -like 'Start:*') (Format-Result $site $r)
Remove-Site $site
$site = New-Site $in
$r = Invoke-Script $site -Behaviour 'StartThenStops' -Settle 5
Check 'Service stops just after reading Running: fails, one start' ("$($r.Error)" -like '*did not stay running*' -and @(Get-Requests $site | Where-Object { $_ -like 'Start:*' }).Count -eq 1) (Format-Result $site $r)
Remove-Site $site
$site = New-Site $in
$r = Invoke-Script $site -Behaviour 'FreezesAfterStart' -Settle 3
Check 'Control Program hangs after the entry reads Running: fails, one start' ("$($r.Error)" -like '*heartbeat*' -and @(Get-Requests $site | Where-Object { $_ -like 'Start:*' }).Count -eq 1) (Format-Result $site $r)
Remove-Site $site
$site = New-Site $in
$r = Invoke-Script $site -Behaviour 'StallsThenStops' -Settle 3
Check 'Control Program stalls and the service stops: fails, though the heartbeat is back before the status changes' ("$($r.Error)" -like '*did not stay running*' -and @(Get-Requests $site | Where-Object { $_ -like 'Start:*' }).Count -eq 1) (Format-Result $site $r)
Remove-Site $site
$site = New-Site $in
$r = Invoke-Script $site -Behaviour 'WhenTold' -Settle 3 -SlowRead @{ Of = 'Status'; After = 4.3; Tell = 'Stall'; Seconds = 2.2 }
Check 'Slow status read during a stall: the gap is still seen, so a service that stopped in it fails the step' ("$($r.Error)" -like '*did not stay running*' -and @(Get-Requests $site | Where-Object { $_ -like 'Start:*' }).Count -eq 1) (Format-Result $site $r)
Remove-Site $site
$site = New-Site $in
$r = Invoke-Script $site -Behaviour 'WhenTold' -Settle 3 -SlowRead @{ Of = 'Status'; After = 7.5; Tell = 'Die'; Seconds = 2.5 }
Check 'Service stops while a status read is slow: fails, the late answer does not pass it' ("$($r.Error)" -like '*did not stay running*' -and @(Get-Requests $site | Where-Object { $_ -like 'Start:*' }).Count -eq 1) (Format-Result $site $r)
Remove-Site $site
$site = New-Site $in
$r = Invoke-Script $site -Behaviour 'WhenTold' -Settle 3 -SlowRead @{ Of = 'Heartbeat'; After = 7.5; Tell = 'Freeze'; Seconds = 2.5 }
Check 'Control Program hangs while a heartbeat read is slow: fails, the late answer does not pass it' ("$($r.Error)" -like '*heartbeat*' -and @(Get-Requests $site | Where-Object { $_ -like 'Start:*' }).Count -eq 1) (Format-Result $site $r)
Remove-Site $site
$site = New-Site $in
$r = Invoke-Script $site -Settle 3 -ClockJumps
Check 'Clock goes forward an hour during the stays-running check: passes, one start' ((Test-Registered $site $r) -and @(Get-Requests $site | Where-Object { $_ -like 'Start:*' }).Count -eq 1) (Format-Result $site $r)
Remove-Site $site
$site = New-Site $in
$r = Invoke-Script $site -Behaviour 'StartStuck'
Check 'Start stuck in Starting: fails naming Starting' ("$($r.Error)" -like "*reads 'Starting'*") (Format-Result $site $r)
Remove-Site $site

# 27. An entry that reads Starting is never started over (the Control Program stops before it
#     starts): the script waits. Settling at Running needs no start; settling at Stopped gets one;
#     still Starting at the deadline fails without a start.
$site = New-Site $withLine -Services @{ $historyId = $historyValue; $staleId = $staleStarting }
$r = Invoke-Script $site -Behaviour 'StartingSettlesRunning'
Check 'Starting entry settles at Running: no start requested' ($null -eq $r.Error -and ((Get-Requests $site) -join '|') -eq 'ReloadServices' -and @(Get-Entries $site | Where-Object { $_.Id -eq $staleId })[0].Status -eq 'Running') (Format-Result $site $r)
Remove-Site $site
$site = New-Site $withLine -Services @{ $historyId = $historyValue; $staleId = $staleStarting }
$r = Invoke-Script $site -Behaviour 'StartingElsewhereStops' -Settle 5
Check 'Starting entry reads Running, then stops: fails, no start requested' ("$($r.Error)" -like '*did not stay running*' -and ((Get-Requests $site) -join '|') -eq 'ReloadServices') (Format-Result $site $r)
Remove-Site $site
$site = New-Site $withLine -Services @{ $historyId = $historyValue; $staleId = $staleStarting }
$r = Invoke-Script $site -Behaviour 'StartingSettlesStopped'
Check 'Starting entry settles at Stopped: started then, by id' ((Test-Registered $site $r) -and ((Get-Requests $site) -join '|') -eq "ReloadServices|Start:$staleId") (Format-Result $site $r)
Remove-Site $site
$site = New-Site $withLine -Services @{ $historyId = $historyValue; $staleId = $staleStarting }
$r = Invoke-Script $site
Check 'Entry still Starting at the deadline: fails, no start requested' ("$($r.Error)" -like "*still reads 'Starting'*" -and ((Get-Requests $site) -join '|') -eq 'ReloadServices') (Format-Result $site $r)
Remove-Site $site

# 27b. Someone else queues a start for this entry while the script is about to start it. The script
#      has no separate queue check: its start is written only while nothing is waiting, so the
#      sender is the first to see the queued request, lets it through, waits for the heartbeat,
#      reads Starting and waits for it instead of starting a second time. Exactly one start in the
#      log, the queued one.
$site = New-Site $in
$r = Invoke-Script $site -Behaviour 'QueuedStart' -StartTimeout 8
$requests = @(Get-Requests $site)
$entry = @(Get-Entries $site | Where-Object { $_.Executable -eq $newExe })
Check 'Queued start by someone else: let through, not started a second time, ends Running' ($null -eq $r.Error -and $requests.Count -eq 2 -and $requests[0] -eq 'ReloadServices' -and $requests[1] -like 'Start:*' -and $entry.Count -eq 1 -and $entry[0].Status -eq 'Running') (Format-Result $site $r)
Remove-Site $site

# 27c. An earlier request that takes most of the timeout does not shorten the reload's own wait:
#      the Stop:x queued before the script is taken after 3.5 s, the reload 2 s after it is seen,
#      and with a 5 s timeout for each the registration still succeeds.
$site = New-Site $in
New-ItemProperty -LiteralPath $site.Control -Name 'Request' -Value 'Stop:x' -PropertyType String | Out-Null
$r = Invoke-Script $site -Behaviour 'SlowEarlierRequest'
$requests = @(Get-Requests $site)
Check 'Earlier request eats most of the timeout: the reload still gets its own full wait' ($null -eq $r.Error -and $requests.Count -eq 3 -and $requests[0] -eq 'Stop:x' -and $requests[1] -eq 'ReloadServices' -and $requests[2] -like 'Start:*') (Format-Result $site $r)
Remove-Site $site

# 28. A Control Program that writes no TOD: the reload could not be waited for, so nothing is done.
$site = New-Site $in
$r = Invoke-Script $site -Behaviour 'NoHeartbeat'
Check 'No TOD heartbeat: fails before anything is changed, nothing requested' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*writes no TOD value*' -and (Test-NothingRequested $site)) (Format-Result $site $r)
Remove-Site $site

# 29. The script carries the same Write-InfFileSafely as the INF writer runbook.
$writerText = Get-FunctionText $writerPath 'Write-InfFileSafely'
$scriptText = Get-FunctionText $scriptPath 'Write-InfFileSafely'
Check 'add-api-to-synthesys-inf.ps1 carries an identical Write-InfFileSafely' ($null -ne $writerText -and $writerText -ceq $scriptText) 'Its copy differs from the writer''s, or is missing.'

if (Test-Path -Path $registryRoot) { Remove-Item -Path $registryRoot -Recurse -Force }

Write-Host ""
Write-Host "$script:passes passed, $script:failures failed"
if ($script:failures -gt 0) { exit 1 }
exit 0
