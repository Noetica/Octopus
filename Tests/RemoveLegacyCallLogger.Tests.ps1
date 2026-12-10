<#
.SYNOPSIS
    Tests for Scripts\Runbooks\RemoveLegacyCallLogger.ps1.

.DESCRIPTION
    Every case runs the runbook against a fresh temp folder holding its own synthesys.inf and a fake
    dotnet, and against its own registry keys under HKCU, never the live C:\Synthesys or the HKLM
    keys. A background job stands in for the Control Program: it takes requests from the ControlPanel
    key, marks a stopped service Stopped in the ServicesManager key, and logs each request it took.
    The identical copy of Write-InfFileSafely is checked by Tests\Write-InfFileSafely.Tests.ps1.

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

# ServicesManager values are Name,Description,Executable,Priority,Running, one per service id.
$legacyId = '6f1c2b3a-1111-4111-8111-000000000001'
$newId = '6f1c2b3a-2222-4222-8222-000000000002'
$otherId = '6f1c2b3a-3333-4333-8333-000000000003'
$legacyValue = 'CallLogger,Populates the Phoenix_Statistics table with all calls and CTI actions,CallLogger.exe,40,Running'
$newValue = 'CallLogger,CallLogger,StartCallLogger.bat,30,Running'
$otherValue = 'HistoryLogger,Writes CRM history, with a comma,HistoryLogger.exe,40,Running'

$runtime10 = 'Microsoft.NETCore.App 10.0.1 [C:\Program Files\dotnet\shared\Microsoft.NETCore.App]'
$runtime8 = 'Microsoft.NETCore.App 8.0.22 [C:\Program Files\dotnet\shared\Microsoft.NETCore.App]'

function New-Site {
    # A temp folder with synthesys.inf holding $InfBytes and a fake dotnet that lists $Runtimes, plus
    # registry keys under HKCU holding $Services (id -> value) and an empty ControlPanel key.
    param([byte[]]$InfBytes, [hashtable]$Services, [string[]]$Runtimes, [switch]$NoServicesKey)
    if ($null -eq $Services) { $Services = @{ $legacyId = $legacyValue; $otherId = $otherValue } }
    if ($null -eq $Runtimes) { $Runtimes = @($runtime8, $runtime10) }
    $id = [guid]::NewGuid().ToString('N')
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) "calllogger-$id"
    New-Item -ItemType Directory -Path $dir | Out-Null
    $inf = Join-Path $dir 'synthesys.inf'
    [System.IO.File]::WriteAllBytes($inf, $InfBytes)
    $dotnet = Join-Path $dir 'dotnet.cmd'
    $cmd = @('@echo off') + @($Runtimes | ForEach-Object { "echo $_" })
    [System.IO.File]::WriteAllLines($dotnet, [string[]]$cmd, [System.Text.Encoding]::ASCII)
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
        Dotnet   = $dotnet
        Key      = $key
        Control  = $control
        Services = $servicesKey
        Log      = Join-Path $dir 'requests.log'
    }
}

function Remove-Site($Site) {
    Remove-Item -LiteralPath $Site.Dir -Recurse -Force
    Remove-Item -Path $Site.Key -Recurse -Force
}

function Get-ServiceValue($Site, [string]$Id) {
    return [string](Get-ItemProperty -LiteralPath $Site.Services -Name $Id).$Id
}

function Get-Requests($Site) {
    # The requests the fake Control Program took, in order.
    Start-Sleep -Milliseconds 300
    if (-not (Test-Path -LiteralPath $Site.Log)) { return @() }
    return @(Get-Content -LiteralPath $Site.Log)
}

function Get-OtherFiles($Site) {
    # Names in the site folder other than the fixtures (staging or backup files left behind).
    return @(Get-ChildItem -LiteralPath $Site.Dir -Force | Where-Object { $_.Name -notin @('synthesys.inf', 'dotnet.cmd', 'requests.log') } | ForEach-Object Name)
}

function Start-FakeControlProgram {
    # Behaviour: Normal takes every request and marks a stopped service Stopped. IgnoreStop never
    # takes a Stop request. TakeButNoStop takes it without changing the status. NoReload never takes
    # ReloadServices.
    param($Site, [string]$Behaviour = 'Normal')
    return Start-Job -ArgumentList $Site.Services, $Site.Control, $Site.Log, $Behaviour, 60 -ScriptBlock {
        param($services, $control, $log, $behaviour, $seconds)
        $end = (Get-Date).AddSeconds($seconds)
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
                    }
                }
                elseif ($request -eq 'ReloadServices' -and $behaviour -eq 'NoReload') { $take = $false }
                if ($take) {
                    Add-Content -LiteralPath $log -Value $request -Encoding Ascii
                    Remove-ItemProperty -LiteralPath $control -Name 'Request'
                }
            }
            Start-Sleep -Milliseconds 100
        }
    }
}

function Invoke-Runbook {
    # Runs the runbook on $Site with a fake Control Program (unless -NoControlProgram). Returns the
    # error, or $null on success, and the warnings.
    param($Site, [string]$Behaviour = 'Normal', [switch]$WhatIf, [switch]$UseOctopusVariable, [int]$Timeout = 20, [string]$DotnetPath, [switch]$NoControlProgram)
    if (-not $DotnetPath) { $DotnetPath = $Site.Dotnet }
    $job = $null
    if (-not $NoControlProgram) { $job = Start-FakeControlProgram $Site $Behaviour }
    $err = $null
    $warnings = @()
    try {
        if ($UseOctopusVariable) {
            $OctopusParameters = @{ 'Noetica.Inf' = $Site.Inf }
            & $scriptPath -ServicesManagerPath $Site.Services -ControlPanelPath $Site.Control -DotnetPath $DotnetPath -StopTimeoutSeconds $Timeout -WarningVariable warnings -WarningAction SilentlyContinue 6>$null | Out-Null
        }
        else {
            & $scriptPath -InfPath $Site.Inf -ServicesManagerPath $Site.Services -ControlPanelPath $Site.Control -DotnetPath $DotnetPath -StopTimeoutSeconds $Timeout -WhatIf:$WhatIf -WarningVariable warnings -WarningAction SilentlyContinue 6>$null | Out-Null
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
$systemLines = @('TenantName=Contoso', 'HybridDialler=no')
$callLoggerLines = @(';InsertMethod=BulkFiles', 'BulkLockTimeout=30000')

$typical = New-Inf $systemLines $callLoggerLines @($telephonyLine, $legacyLine, $historyLine)
$typicalAfter = New-Inf $systemLines $callLoggerLines @($telephonyLine, ";$legacyLine", $historyLine)

Write-Host "RemoveLegacyCallLogger tests under PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

# 1. A typical tenant: the legacy service is stopped, its line commented out, the services reloaded.
$site = New-Site $typical
$r = Invoke-Runbook $site
Check 'Typical: runs without error' ($null -eq $r.Error) "$($r.Error)"
Assert-Bytes 'Typical: only the legacy line is commented out, every other byte kept' $typicalAfter ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $null })
$requests = Get-Requests $site
Check 'Typical: Stop for the legacy id, then ReloadServices' (($requests -join '|') -eq "Stop:$legacyId|ReloadServices") "$($requests -join ', ')"
Check 'Typical: the legacy entry reads Stopped, the other is untouched' ((Get-ServiceValue $site $legacyId).EndsWith(',Stopped') -and (Get-ServiceValue $site $otherId) -eq $otherValue)
Check 'Typical: no staging or backup file left' ((Get-OtherFiles $site).Count -eq 0) "$((Get-OtherFiles $site) -join ', ')"
Check 'Typical: no warnings' ($r.Warnings.Count -eq 0) "$($r.Warnings -join ' | ')"
Remove-Site $site

# 2. A retired tenant: nothing happens, nothing is requested.
$site = New-Site $typicalAfter
$infTime = (Get-Item -LiteralPath $site.Inf).LastWriteTimeUtc
$r = Invoke-Runbook $site
Check 'Retired: runs without error' ($null -eq $r.Error) "$($r.Error)"
Check 'Retired: INF not rewritten' ((Get-Item -LiteralPath $site.Inf).LastWriteTimeUtc -eq $infTime -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter))
Check 'Retired: no request sent' ((Get-Requests $site).Count -eq 0) "$((Get-Requests $site) -join ', ')"
Check 'Retired: the legacy entry is left alone' ((Get-ServiceValue $site $legacyId) -eq $legacyValue)
Remove-Site $site

# 3. InsertMethod: only an unset, blank or BulkClass tenant is cut over.
foreach ($case in @('InsertMethod=BulkFiles', 'insertmethod = InsertStatement', 'InsertMethod=Foo')) {
    $in = New-Inf $systemLines @($case, 'BulkLockTimeout=30000') @($legacyLine)
    $site = New-Site $in
    $r = Invoke-Runbook $site
    Check "InsertMethod refused ($case): fails naming the value" ($null -ne $r.Error -and "$($r.Error)" -like '*InsertMethod is*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
    Check "InsertMethod refused ($case): INF unchanged, nothing requested" ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and (Get-Requests $site).Count -eq 0)
    Remove-Site $site
}
foreach ($case in @(@('InsertMethod=bulkclass'), @('InsertMethod='), @(';InsertMethod=InsertStatement'), $null)) {
    $label = if ($null -eq $case) { 'no [CallLogger] section' } else { $case[0] }
    $in = New-Inf $systemLines $case @($legacyLine)
    $expected = New-Inf $systemLines $case @(";$legacyLine")
    $site = New-Site $in
    $r = Invoke-Runbook $site
    Check "InsertMethod accepted ($label): line commented out" ($null -eq $r.Error -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $expected)) "$($r.Error)"
    Remove-Site $site
}

# 4. TenantName: the new worker refuses to start without a plain-ASCII value, so the runbook refuses first.
$tenantCases = @(
    @{ Label = 'missing key'; Inf = (New-Inf @('HybridDialler=no') $callLoggerLines @($legacyLine)) },
    @{ Label = 'blank'; Inf = (New-Inf @('TenantName=   ') $callLoggerLines @($legacyLine)) },
    @{ Label = 'commented out'; Inf = (New-Inf @(';TenantName=Contoso') $callLoggerLines @($legacyLine)) },
    @{ Label = 'non-ASCII (Windows-1252)'; Inf = (ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcute, $CRLF, $CRLF, '[System Services]', $CRLF, $legacyLine, $CRLF)) },
    @{ Label = 'non-ASCII (UTF-8)'; Inf = (ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Caf', $eAcuteUtf8, $CRLF, $CRLF, '[System Services]', $CRLF, $legacyLine, $CRLF)) },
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

# 5. The .NET 10 runtime must be there; dotnet itself must be there.
$site = New-Site $typical -Runtimes @($runtime8)
$r = Invoke-Runbook $site
Check 'Runtime missing: fails naming the runtime' ($null -ne $r.Error -and "$($r.Error)" -like '*.NET 10 runtime*' -and "$($r.Error)" -like '*Nothing was changed*') "$($r.Error)"
Check 'Runtime missing: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site
$site = New-Site $typical
$r = Invoke-Runbook $site -DotnetPath (Join-Path $site.Dir 'no-such-dotnet.cmd')
Check 'dotnet missing: fails' ($null -ne $r.Error -and "$($r.Error)" -like '*dotnet was not found*') "$($r.Error)"
Check 'dotnet missing: INF unchanged, nothing requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0)
Remove-Site $site

# 6. Both entries present, both named CallLogger: only the one whose executable is CallLogger.exe is
#    stopped, and only its line is commented out. A description with a comma does not confuse it.
$in = New-Inf $systemLines $callLoggerLines @($telephonyLine, $newLine, $legacyLine, $historyLine)
$expected = New-Inf $systemLines $callLoggerLines @($telephonyLine, $newLine, ";$legacyLine", $historyLine)
$site = New-Site $in -Services @{ $newId = $newValue; $legacyId = $legacyValue; $otherId = $otherValue }
$r = Invoke-Runbook $site
Check 'Both entries: runs without error' ($null -eq $r.Error) "$($r.Error)"
Assert-Bytes 'Both entries: the StartCallLogger.bat line stays active' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $null })
$requests = Get-Requests $site
Check 'Both entries: only the legacy id is stopped' (($requests -join '|') -eq "Stop:$legacyId|ReloadServices") "$($requests -join ', ')"
Check 'Both entries: the new entry still reads Running' ((Get-ServiceValue $site $newId) -eq $newValue)
Remove-Site $site

# 7. The legacy executable given with a folder, in a file with LF endings, a Windows-1252 byte, a
#    header comment and no final newline: only that line changes.
$in = ConvertTo-Bytes @('[System]', $LF, 'TenantName=Contoso', $LF, 'Note=Caf', $eAcute, $LF, '[System Services] ; services', $LF,
    '  C:\Synthesys\bin\CallLogger.exe , CallLogger , Populates the table , 40', $LF, $historyLine)
$expected = ConvertTo-Bytes @('[System]', $LF, 'TenantName=Contoso', $LF, 'Note=Caf', $eAcute, $LF, '[System Services] ; services', $LF,
    ';  C:\Synthesys\bin\CallLogger.exe , CallLogger , Populates the table , 40', $LF, $historyLine)
$site = New-Site $in
$r = Invoke-Runbook $site
Assert-Bytes 'Folder path, LF endings and ANSI byte: only the legacy line is commented out' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $r.Error })
Remove-Site $site

# 8. A UTF-8 BOM is kept and none is added.
$bom = [byte[]](0xEF, 0xBB, 0xBF)
$in = ConvertTo-Bytes (@($bom) + @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, '[System Services]', $CRLF, $legacyLine, $CRLF))
$expected = ConvertTo-Bytes (@($bom) + @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, '[System Services]', $CRLF, ";$legacyLine", $CRLF))
$site = New-Site $in
$r = Invoke-Runbook $site
Assert-Bytes 'UTF-8 BOM kept' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $r.Error })
Remove-Site $site

# 9. -WhatIf: every check runs, nothing is stopped, written or reloaded.
$site = New-Site $typical
$r = Invoke-Runbook $site -WhatIf
Check 'WhatIf: runs without error' ($null -eq $r.Error) "$($r.Error)"
Check 'WhatIf: INF unchanged, nothing requested, legacy still Running' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and (Get-Requests $site).Count -eq 0 -and (Get-ServiceValue $site $legacyId) -eq $legacyValue)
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

# 12. No ServicesManager key (the Control Program is not running): a warning, the line is still
#     commented out and the reload is still requested.
$site = New-Site $typical -NoServicesKey
$r = Invoke-Runbook $site
Check 'No services key: runs with a warning' ($null -eq $r.Error -and $r.Warnings.Count -eq 1 -and $r.Warnings[0] -like '*Control Program may not be running*') "error: $($r.Error); warnings: $($r.Warnings -join ' | ')"
Check 'No services key: line commented out, ReloadServices requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter) -and ((Get-Requests $site) -join '|') -eq 'ReloadServices')
Remove-Site $site

# 13. The legacy entry already reads Stopped: no Stop request, the rest as usual.
$stoppedValue = $legacyValue.Substring(0, $legacyValue.LastIndexOf(',') + 1) + 'Stopped'
$site = New-Site $typical -Services @{ $legacyId = $stoppedValue; $otherId = $otherValue }
$r = Invoke-Runbook $site
Check 'Already Stopped: runs without error' ($null -eq $r.Error) "$($r.Error)"
Check 'Already Stopped: no Stop request, line commented out, reload requested' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter) -and ((Get-Requests $site) -join '|') -eq 'ReloadServices')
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

# 16. The Control Program never takes the reload request: the INF is updated and a warning says so.
$site = New-Site $typical
$r = Invoke-Runbook $site -Behaviour NoReload -Timeout 2
Check 'Reload not taken: runs with a warning' ($null -eq $r.Error -and $r.Warnings.Count -eq 1 -and $r.Warnings[0] -like '*ReloadServices*') "error: $($r.Error); warnings: $($r.Warnings -join ' | ')"
Check 'Reload not taken: INF updated' (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter)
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

if (Test-Path -Path $registryRoot) {
    if ((Get-ChildItem -Path $registryRoot).Count -eq 0) { Remove-Item -Path $registryRoot -Force }
}

Write-Host ""
Write-Host "$script:passes passed, $script:failures failed"
if ($script:failures -gt 0) { exit 1 }
exit 0
