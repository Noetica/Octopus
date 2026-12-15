<#
.SYNOPSIS
    Tests for starting and stopping a service with Scripts\utils\control-service.ps1 (ENG-1268).

.DESCRIPTION
    Runs the helper against a fake Control Program on registry keys under HKCU, never the live HKLM
    keys. The fake follows the archived Control Program (SynthesysCoreServices in LegacyTFS): it
    deletes the Request value and then acts on it, writes TOD after every check, and a Start closes
    the service first if it is already up.

        powershell -NoProfile -File .\Tests\ControlService.Tests.ps1
        pwsh       -NoProfile -File .\Tests\ControlService.Tests.ps1

    Exits 0 when every case passes, 1 otherwise.
#>

$ErrorActionPreference = 'Stop'
$script:passes = 0
$script:failures = 0
function Check([string]$Name, [bool]$Condition, [string]$Detail) {
    if ($Condition) { $script:passes++; Write-Host "PASS  $Name" -ForegroundColor Green }
    else { $script:failures++; Write-Host "FAIL  $Name" -ForegroundColor Red; Write-Host "      $Detail" }
}

$run = [guid]::NewGuid().ToString('N')
$registryRoot = "HKCU:\Software\NoeticaTests\ControlService\$run"
$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) "controlservice-$run"
New-Item -ItemType Directory -Path $tempDir | Out-Null
$previousTentacleHome = $env:TentacleHome
$env:TentacleHome = $tempDir
$serviceId = '6f1c2b3a-1111-4111-8111-000000000001'
$siblingId = '6f1c2b3a-2222-4222-8222-000000000002'

. (Join-Path (Split-Path -Parent $PSScriptRoot) 'Scripts\utils\control-service.ps1') 6>$null
# Shorter than a deploy's, so the failing cases finish quickly.
$script:startTimeoutSeconds = 8
$script:settleSeconds = 4

function Start-FakeControlProgram {
    # Normal: a started service reads Starting, then Running 1.5 s later.
    # SlowStatus: it keeps reading Stopped for 4.5 s after the start, then Running.
    # DiesAfterStart: it reads Running, then Stopped 2 s later.
    # StartStuck: it stays at Starting.  StartIgnored: it stays at Stopped.
    # NoHeartbeat: TOD is never written.  SlotBlocked: as Normal, then a request nobody takes arrives
    # once the service reads Running.
    # StartedElsewhere: something else has already started it, and it reads Running after 1.5 s.
    # StartedElsewhereDies: the same, but it reads Stopped 2 s after that.
    # FreezesAfterStart: as Normal, then the Control Program hangs: no more TOD or status changes.
    # StallsThenDies: the Control Program stalls for 7 s; TOD resumes 1.5 s before the status reads Stopped.
    # StallsAndRecovers: it stalls for 4 s, and the service stays up.
    # WhenTold: as Normal, until the test writes a Tell value: Die stops the service, Freeze hangs the fake.
    # In every case a second Start while the service is up, or coming up, leaves it Stopped for good.
    param([string]$Behaviour, [string]$Control, [string]$Services, [string]$Log)
    Start-Job -ArgumentList $Behaviour, $Control, $Services, $Log, $serviceId -ScriptBlock {
        param($behaviour, $control, $services, $log, $id)
        function Set-Status($status) {
            $current = (Get-ItemProperty -LiteralPath $services -Name $id).$id
            Set-ItemProperty -LiteralPath $services -Name $id -Value (($current.Split(',')[0..3] + @($status)) -join ',')
        }
        $startedAt = $null; $killed = $false; $tick = 0; $stalled = $false; $told = $null
        if ($behaviour -like 'StartedElsewhere*') { $startedAt = Get-Date }
        $until = (Get-Date).AddSeconds(90)
        while ((Get-Date) -lt $until) {
            if ($null -ne $startedAt -and -not $killed) {
                $age = ((Get-Date) - $startedAt).TotalSeconds
                if ($behaviour -in 'Normal', 'StartedElsewhere', 'FreezesAfterStart' -and $age -ge 1.5) { Set-Status 'Running' }
                if ($behaviour -eq 'StartedElsewhereDies' -and $age -ge 1.5) { if ($age -ge 3.5) { Set-Status 'Stopped' } else { Set-Status 'Running' } }
                if ($behaviour -eq 'FreezesAfterStart' -and $age -ge 2.5) { Start-Sleep -Seconds 60 }
                if ($behaviour -eq 'WhenTold') {
                    $told = (Get-ItemProperty -LiteralPath $control -Name 'Tell' -ErrorAction SilentlyContinue).Tell
                    if ($told -eq 'Freeze') { Start-Sleep -Seconds 60 }
                    if ($told -eq 'Die') { Set-Status 'Stopped' } elseif ($age -ge 1.5) { Set-Status 'Running' }
                }
                if ($behaviour -like 'Stalls*') {
                    if ($behaviour -eq 'StallsThenDies' -and $age -ge 11) { Set-Status 'Stopped' } elseif ($age -ge 1.5) { Set-Status 'Running' }
                    if ($age -ge 2.5 -and -not $stalled) { $stalled = $true; Start-Sleep -Seconds $(if ($behaviour -eq 'StallsThenDies') { 7 } else { 4 }) }
                }
                if ($behaviour -eq 'SlotBlocked' -and $age -ge 1.5) {
                    Set-Status 'Running'
                    Set-ItemProperty -LiteralPath $control -Name 'Request' -Value 'ReloadServices'
                    Start-Sleep -Seconds 60
                }
                if ($behaviour -eq 'SlowStatus' -and $age -ge 4.5) { Set-Status 'Running' }
                if ($behaviour -eq 'DiesAfterStart') { if ($age -ge 2) { Set-Status 'Stopped' } else { Set-Status 'Running' } }
            }
            $item = Get-ItemProperty -LiteralPath $control -Name 'Request' -ErrorAction SilentlyContinue
            if ($null -ne $item) {
                Remove-ItemProperty -LiteralPath $control -Name 'Request'
                Add-Content -LiteralPath $log -Value $item.Request -Encoding Ascii
                if ($item.Request -eq "Stop:$id") { Set-Status 'Stopped' }
                elseif ($item.Request -eq "Start:$id") {
                    if ($null -ne $startedAt) { $killed = $true; Set-Status 'Stopped' }
                    else {
                        $startedAt = Get-Date
                        if ($behaviour -notin 'SlowStatus', 'StartIgnored') { Set-Status 'Starting' }
                    }
                }
            }
            if ($behaviour -ne 'NoHeartbeat') { $tick++; Set-ItemProperty -LiteralPath $control -Name 'TOD' -Value "$tick" }
            Set-ItemProperty -LiteralPath $control -Name 'Ready' -Value '1'
            Start-Sleep -Milliseconds 100
        }
    }
}

function Invoke-Case {
    # Runs one start or stop and returns the error (or $null), the requests taken and the last status.
    # -SlowRead Status or Heartbeat: 8.5 s after the service first reads Running, one read of that key takes
    # its value, tells the fake -Tell, and only returns 2 s later.
    # -RecordName: the service name in the target's record (its executable stays StartPredictiveDialler.bat,
    # so a registration made under another name is still the target). -Extra: more records, id -> value.
    param([string]$Behaviour = 'Normal', [string]$Status = 'Stopped', [string]$Operation = 'Start', [string]$SlowRead, [string]$Tell, [string]$RecordName = 'PredictiveDialler', [hashtable]$Extra = @{})
    $key = "$registryRoot\" + [guid]::NewGuid().ToString('N')
    $script:controlPanel = "$key\ControlPanel"
    $script:serviceManager = "$key\ServicesManager"
    New-Item -Path $script:controlPanel -Force | Out-Null
    New-Item -Path $script:serviceManager -Force | Out-Null
    New-ItemProperty -LiteralPath $script:serviceManager -Name $serviceId -Value "$RecordName,Dialler,StartPredictiveDialler.bat,30,$Status" | Out-Null
    foreach ($extraId in $Extra.Keys) { New-ItemProperty -LiteralPath $script:serviceManager -Name $extraId -Value $Extra[$extraId] | Out-Null }
    # A second service whose description mentions the target's name. The helper selects a service by
    # its name, the first field, so this one must never be started or stopped on the target's behalf.
    New-ItemProperty -LiteralPath $script:serviceManager -Name $siblingId -Value 'HistoryLogger,History from PredictiveDialler,HistoryLogger.exe,40,Running' | Out-Null
    $log = Join-Path $tempDir ([guid]::NewGuid().ToString('N') + '.log')
    $job = Start-FakeControlProgram $Behaviour $script:controlPanel $script:serviceManager $log
    $err = $null
    try {
        $ready = (Get-Date).AddSeconds(20)
        while ($null -eq (Get-ItemProperty -LiteralPath $script:controlPanel).PSObject.Properties['Ready']) {
            if ((Get-Date) -ge $ready) { throw 'The fake Control Program did not become ready.' }
            Start-Sleep -Milliseconds 100
        }
        if ($SlowRead) {
            $slow = @{ Running = $null; Done = $false; Path = $(if ($SlowRead -eq 'Status') { $script:serviceManager } else { $script:controlPanel }) }
            function Get-ItemProperty {
                $value = Microsoft.PowerShell.Management\Get-ItemProperty @args
                if ($null -eq $slow.Running) {
                    if ($args -contains $script:serviceManager -and "$($value.$serviceId)" -like '*,Running') { $slow.Running = [System.Diagnostics.Stopwatch]::StartNew() }
                }
                elseif (-not $slow.Done -and $args -contains $slow.Path -and $slow.Running.Elapsed.TotalSeconds -ge 8.5) {
                    $slow.Done = $true
                    Set-ItemProperty -LiteralPath $script:controlPanel -Name 'Tell' -Value $Tell
                    Start-Sleep -Milliseconds 2000
                }
                return $value
            }
        }
        try { Use-ControlService -targets 'PredictiveDialler' -operation $Operation 6>$null | Out-Null }
        catch { $err = "$_" }
        Start-Sleep -Milliseconds 500
    }
    finally { Stop-Job $job; Remove-Job $job -Force }
    $requests = if (Test-Path -LiteralPath $log) { @(Get-Content -LiteralPath $log) } else { @() }
    $value = (Get-ItemProperty -LiteralPath $script:serviceManager).$serviceId
    [PSCustomObject]@{
        Error = $err; Status = $value.Split(',')[-1]
        Starts = @($requests | Where-Object { $_ -eq "Start:$serviceId" }).Count
        Stops = @($requests | Where-Object { $_ -eq "Stop:$serviceId" }).Count
        SiblingRequests = @($requests | Where-Object { $_ -like "*:$siblingId" }).Count
        Text = "error: $err; requests: $($requests -join ' | '); status: $($value.Split(',')[-1])"
    }
}

try {
    Write-Host "control-service.ps1 tests under PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

    $r = Invoke-Case
    Check 'Start: one request, finishes Running' ($null -eq $r.Error -and $r.Starts -eq 1 -and $r.Status -eq 'Running') $r.Text
    Check 'Start: a service whose description names the target is left alone' ($r.SiblingRequests -eq 0) $r.Text

    $r = Invoke-Case -Behaviour 'SlowStatus'
    Check 'Status still reads Stopped after the start: no second request, finishes Running' ($null -eq $r.Error -and $r.Starts -eq 1 -and $r.Status -eq 'Running') $r.Text

    $r = Invoke-Case -Behaviour 'DiesAfterStart'
    Check 'Service stops just after reading Running: the step fails, no second request' ("$($r.Error)" -like '*did not stay running*' -and $r.Starts -eq 1) $r.Text

    $r = Invoke-Case -Behaviour 'StartIgnored'
    Check 'Never leaves Stopped: the step fails naming the status, one request' ("$($r.Error)" -like "*'Stopped'*" -and $r.Starts -eq 1) $r.Text

    $r = Invoke-Case -Behaviour 'StartStuck'
    Check 'Stuck in Starting: the step fails naming the status, one request' ("$($r.Error)" -like "*'Starting'*" -and $r.Starts -eq 1) $r.Text

    $r = Invoke-Case -Behaviour 'SlotBlocked'
    Check 'Another request gets stuck after the start: the step gives up instead of hanging' ("$($r.Error)" -like '*Gave up waiting*' -and $r.Starts -eq 1) $r.Text

    $r = Invoke-Case -Behaviour 'StartedElsewhere' -Status 'Starting'
    Check 'Started by something else and stays up: passes, nothing requested' ($null -eq $r.Error -and $r.Starts -eq 0 -and $r.Status -eq 'Running') $r.Text

    $r = Invoke-Case -Behaviour 'StartedElsewhereDies' -Status 'Starting'
    Check 'Started by something else, then stops: the step fails, nothing requested' ("$($r.Error)" -like '*did not stay running*' -and $r.Starts -eq 0) $r.Text

    $r = Invoke-Case -Behaviour 'FreezesAfterStart'
    Check 'Control Program hangs after the service reads Running: the step fails' ("$($r.Error)" -like '*Gave up waiting*' -and $r.Starts -eq 1) $r.Text

    $r = Invoke-Case -Behaviour 'StallsThenDies'
    Check 'Control Program stalls and the service dies: the step fails, though the heartbeat is back before the status changes' ("$($r.Error)" -like '*did not stay running*' -and $r.Starts -eq 1) $r.Text

    $r = Invoke-Case -Behaviour 'StallsAndRecovers'
    Check 'Control Program stalls and the service stays up: passes, one request' ($null -eq $r.Error -and $r.Starts -eq 1 -and $r.Status -eq 'Running') $r.Text

    $r = Invoke-Case -Behaviour 'WhenTold' -SlowRead 'Status' -Tell 'Die'
    Check 'Service stops while a status read is slow: the step fails, the late answer does not pass it' ("$($r.Error)" -like '*did not stay running*' -and $r.Starts -eq 1) $r.Text

    $r = Invoke-Case -Behaviour 'WhenTold' -SlowRead 'Heartbeat' -Tell 'Freeze'
    Check 'Control Program hangs while a heartbeat read is slow: the step fails, the late answer does not pass it' ("$($r.Error)" -like '*Gave up waiting*' -and $r.Starts -eq 1) $r.Text

    $r = Invoke-Case -Status 'Running'
    Check 'Already Running: nothing requested' ($null -eq $r.Error -and $r.Starts -eq 0) $r.Text

    $r = Invoke-Case -Behaviour 'NoHeartbeat'
    Check 'No Control Program heartbeat: the step fails, nothing requested' ("$($r.Error)" -like '*heartbeat*' -and $r.Starts -eq 0) $r.Text

    $r = Invoke-Case -Status 'Running' -Operation 'Stop'
    Check 'Stop: finishes Stopped' ($null -eq $r.Error -and $r.Stops -ge 1 -and $r.Status -eq 'Stopped') $r.Text
    Check 'Stop: a service whose description names the target is left alone' ($r.SiblingRequests -eq 0) $r.Text

    # A registration made under another name is still the target, through its Start<name>.bat executable.
    $r = Invoke-Case -Status 'Running' -Operation 'Stop' -RecordName 'Reports'
    Check 'Stop: a service registered under another name is found by its Start<name>.bat and stopped' ($null -eq $r.Error -and $r.Stops -ge 1 -and $r.Status -eq 'Stopped' -and $r.SiblingRequests -eq 0) $r.Text
    # A padded service name is still the target.
    $r = Invoke-Case -Status 'Running' -Operation 'Stop' -RecordName ' PredictiveDialler '
    Check 'Stop: a padded service name is found and stopped' ($null -eq $r.Error -and $r.Stops -ge 1 -and $r.Status -eq 'Stopped') $r.Text
    # Two records for one name (one by name, one by executable) is an ambiguity the step fails on, not two requests.
    $r = Invoke-Case -Status 'Running' -Operation 'Stop' -RecordName 'Reports' -Extra @{ '6f1c2b3a-3333-4333-8333-000000000003' = 'PredictiveDialler,Dialler,PredictiveDialler.exe,30,Running' }
    Check 'Stop: two services for one name: the step fails naming both, nothing requested' ("$($r.Error)" -like '*more than one service*' -and $r.Stops -eq 0 -and $r.SiblingRequests -eq 0) $r.Text
}
finally {
    $env:TentacleHome = $previousTentacleHome
    Remove-Item -Path $registryRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "$script:passes passed, $script:failures failed"
if ($script:failures -gt 0) { exit 1 }
exit 0
