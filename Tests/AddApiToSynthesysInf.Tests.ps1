<#
.SYNOPSIS
    Byte-level tests for Scripts\add-api-to-synthesys-inf.ps1, the registration step of the API
    deploy template.

.DESCRIPTION
    Every case runs the script against a temp folder holding its own synthesys.inf and a fake
    Control Program on registry keys under HKCU, never the live C:\Synthesys or the HKLM keys. The
    fake takes requests as the real one does: ReloadServices re-reads [System Services] and lists
    each active line as Stopped, Start:<id> marks that entry Running. The file logger the script
    loads writes under $env:TentacleHome, which points at the temp folder while a case runs.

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

$registryRoot = 'HKCU:\Software\NoeticaTests\AddApiToSynthesysInf\' + [guid]::NewGuid().ToString('N')
$package = 'CallLogger'
$newLine = 'StartCallLogger.bat,CallLogger,CallLogger,30'
$historyInf = 'HistoryLogger.exe,HistoryLogger,Writes CRM history,40'
$historyValue = 'HistoryLogger,Writes CRM history, with a comma,HistoryLogger.exe,40,Running'

function New-Site {
    # A temp folder with synthesys.inf holding $InfBytes, plus registry keys under HKCU: an empty
    # ControlPanel key and a ServicesManager key holding $Services (id -> value).
    param([byte[]]$InfBytes, [hashtable]$Services, [switch]$NoServicesKey)
    if ($null -eq $Services) { $Services = @{ '6f1c2b3a-3333-4333-8333-000000000003' = $historyValue } }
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
    # Name, Executable and Status of each entry the fake Control Program lists.
    $entries = @()
    if (-not (Test-Path -LiteralPath $Site.Services)) { return $entries }
    $item = Get-ItemProperty -LiteralPath $Site.Services
    foreach ($property in $item.PSObject.Properties) {
        if ($property.Name -like 'PS*') { continue }
        $fields = ([string]$property.Value).Split(',')
        if ($fields.Count -lt 5) { continue }
        $entries += [PSCustomObject]@{ Name = $fields[0]; Executable = $fields[$fields.Count - 3]; Status = $fields[$fields.Count - 1] }
    }
    return $entries
}

function Get-OtherFiles($Site) {
    # Files in the site folder other than the fixtures (staging or backup files left behind).
    return @(Get-ChildItem -LiteralPath $Site.Dir -Force -File | Where-Object { $_.Name -notin @('synthesys.inf', 'requests.log') } | ForEach-Object Name)
}

function Start-FakeControlProgram {
    # Normal takes every request: on ReloadServices it re-reads [System Services] from the INF and
    # lists every active line it does not list yet, as Stopped; on Start:<id> it marks that entry
    # Running. ReloadAddsNothing takes the reload without reading the INF. NoReload never takes a
    # request.
    param($Site, [string]$Behaviour = 'Normal')
    return Start-Job -ArgumentList $Site.Inf, $Site.Services, $Site.Control, $Site.Log, $Behaviour, 60 -ScriptBlock {
        param($inf, $services, $control, $log, $behaviour, $seconds)
        $end = (Get-Date).AddSeconds($seconds)
        while ((Get-Date) -lt $end) {
            $item = Get-ItemProperty -LiteralPath $control -Name 'Request' -ErrorAction SilentlyContinue
            if ($null -ne $item) {
                $request = [string]$item.Request
                $take = $true
                if ($request -eq 'ReloadServices') {
                    if ($behaviour -eq 'NoReload') { $take = $false }
                    elseif ($behaviour -ne 'ReloadAddsNothing') {
                        if (-not (Test-Path -LiteralPath $services)) { New-Item -Path $services -Force | Out-Null }
                        $listed = @()
                        foreach ($property in (Get-ItemProperty -LiteralPath $services).PSObject.Properties) {
                            if ($property.Name -like 'PS*') { continue }
                            $fields = ([string]$property.Value).Split(',')
                            if ($fields.Count -ge 5) { $listed += $fields[$fields.Count - 3].Trim() }
                        }
                        $bytes = [System.IO.File]::ReadAllBytes($inf)
                        $skip = 0
                        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $skip = 3 }
                        $text = [System.Text.Encoding]::GetEncoding(28591).GetString($bytes, $skip, $bytes.Length - $skip)
                        $inSection = $false
                        foreach ($line in ($text -split "\r\n|\n|\r")) {
                            if ($line -match '^[ \t]*\[([^\]]*)\]') {
                                $inSection = ($matches[1].Trim() -ieq 'System Services')
                                continue
                            }
                            if (-not $inSection -or $line -match '^[ \t]*$' -or $line -match '^[ \t]*;') { continue }
                            $fields = $line.Split(',')
                            if ($fields.Count -lt 4) { continue }
                            $exe = $fields[0].Trim()
                            if ($listed -contains $exe) { continue }
                            $value = "$($fields[1].Trim()),$($fields[2].Trim()),$exe,$($fields[3].Trim()),Stopped"
                            New-ItemProperty -LiteralPath $services -Name ([guid]::NewGuid().ToString()) -Value $value -PropertyType String | Out-Null
                        }
                    }
                }
                elseif ($request -like 'Start:*') {
                    $id = $request.Substring(6)
                    $entry = Get-ItemProperty -LiteralPath $services -Name $id -ErrorAction SilentlyContinue
                    if ($null -ne $entry) {
                        $value = [string]$entry.$id
                        $cut = $value.LastIndexOf(',')
                        Set-ItemProperty -LiteralPath $services -Name $id -Value ($value.Substring(0, $cut + 1) + 'Running')
                    }
                }
                if ($take) {
                    Add-Content -LiteralPath $log -Value $request -Encoding Ascii
                    Remove-ItemProperty -LiteralPath $control -Name 'Request'
                }
            }
            Start-Sleep -Milliseconds 100
        }
    }
}

function Invoke-Script {
    # Runs the script on $Site with a fake Control Program (unless -NoControlProgram). Returns the
    # error, or $null on success, and the INF's bytes afterwards.
    param($Site, [string]$Behaviour = 'Normal', [switch]$UseOctopusVariables, [string]$Package = $script:package, [int]$Timeout = 5, [switch]$NoControlProgram)
    $job = $null
    if (-not $NoControlProgram) { $job = Start-FakeControlProgram $Site $Behaviour }
    $previousHome = $env:TentacleHome
    $env:TentacleHome = $Site.Dir
    $err = $null
    try {
        if ($UseOctopusVariables) {
            $OctopusParameters = @{ 'Synthesys.Inf' = $Site.Inf; 'Octopus.Action[Deploy latest package].Package.PackageId' = $Package }
            & $scriptPath -ServicesManagerPath $Site.Services -ControlPanelPath $Site.Control -ReloadTimeoutSeconds $Timeout -WarningAction SilentlyContinue 6>$null | Out-Null
        }
        else {
            & $scriptPath -InfPath $Site.Inf -PackageName $Package -ServicesManagerPath $Site.Services -ControlPanelPath $Site.Control -ReloadTimeoutSeconds $Timeout -WarningAction SilentlyContinue 6>$null | Out-Null
        }
    }
    catch { $err = $_ }
    finally {
        $env:TentacleHome = $previousHome
        if ($null -ne $job) { Stop-Job -Job $job; Remove-Job -Job $job -Force }
    }
    return [PSCustomObject]@{ Error = $err; Bytes = [System.IO.File]::ReadAllBytes($Site.Inf) }
}

function Test-Registered($Site, $Result) {
    # The script succeeded, the fake took a reload then a start, and lists the new entry Running.
    $requests = Get-Requests $Site
    $entry = @(Get-Entries $Site | Where-Object { $_.Executable -eq 'StartCallLogger.bat' })
    return ($null -eq $Result.Error) -and $requests.Count -eq 2 -and $requests[0] -eq 'ReloadServices' -and $requests[1] -like 'Start:*' -and $entry.Count -eq 1 -and $entry[0].Status -eq 'Running' -and (Get-OtherFiles $Site).Count -eq 0
}

function Format-Result($Site, $Result) {
    return "error: $($Result.Error); requests: $((Get-Requests $Site) -join ' | '); entries: $((Get-Entries $Site | ForEach-Object { "$($_.Executable)=$($_.Status)" }) -join ' '); other files: $((Get-OtherFiles $Site) -join ', ')"
}

Write-Host "add-api-to-synthesys-inf.ps1 tests under PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

# 1. The ASCII rewrite: a Windows-1252 byte on an unrelated line survives, the new line is appended
#    after the section's last line with its CRLF, and the service is reloaded and started.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, 'Note=Caf', $eAcute, $CRLF, $CRLF, '[System Services]', $CRLF, $historyInf, $CRLF)
$expected = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=Contoso', $CRLF, 'Note=Caf', $eAcute, $CRLF, $CRLF, '[System Services]', $CRLF, $historyInf, $CRLF, $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Windows-1252 byte on an unrelated line is preserved; line appended' (Test-SameBytes $r.Bytes $expected) (Format-Bytes $r.Bytes)
Check 'Typical INF: reloaded, listed and started' (Test-Registered $site $r) (Format-Result $site $r)
Remove-Site $site

# 2. Every byte value except NUL, CR and LF survives on an unrelated line. (A NUL byte is refused
#    as a sign of UTF-16 or UTF-32 without a byte order mark, as in RemoveLegacyCallLogger.ps1.)
$all = [byte[]](1..255 | Where-Object { $_ -ne 10 -and $_ -ne 13 })
$in = ConvertTo-Bytes @('[Other]', $CRLF, 'Blob=', $all, $CRLF, '[System Services]', $CRLF, $historyInf, $CRLF)
$expected = ConvertTo-Bytes @('[Other]', $CRLF, 'Blob=', $all, $CRLF, '[System Services]', $CRLF, $historyInf, $CRLF, $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'All 253 non-NUL, non-newline byte values on an unrelated line are preserved' (Test-SameBytes $r.Bytes $expected) (Format-Result $site $r)
Remove-Site $site
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, 'X=', 0, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'NUL byte: refused as BOM-less UTF-16, INF unchanged, nothing requested' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*holds NUL bytes*' -and (Get-Requests $site).Count -eq 0) (Format-Result $site $r)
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
#    blank line and the next section keep their bytes. Nothing else in the file is tidied.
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

# 9. The header may be indented, padded and in any case: the same rule as the retirement runbook.
$in = ConvertTo-Bytes @('  [system services]', 9, $CRLF, $historyInf, $CRLF)
$expected = ConvertTo-Bytes @('  [system services]', 9, $CRLF, $historyInf, $CRLF, $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Indented, padded, lower-case header is accepted and kept' ((Test-SameBytes $r.Bytes $expected) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 10. The line is already there: nothing is written, the service is still reloaded and started.
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Existing line: INF unchanged, still reloaded and started' ((Test-SameBytes $r.Bytes $in) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 11. A commented-out copy of the line counts as present, as before, so nothing is added; the
#     Control Program then lists no entry for it and the step fails there instead of starting
#     nothing. (After a rollback, remove the comment before deploying again.)
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, ';', $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Commented-out line: not added; fails because the Control Program does not list it' ((Test-SameBytes $r.Bytes $in) -and $null -ne $r.Error -and "$($r.Error)" -like '*does not list StartCallLogger.bat*' -and "$($r.Error)" -like '*only as a comment*' -and ((Get-Requests $site) -join '|') -eq 'ReloadServices') (Format-Result $site $r)
Remove-Site $site

# 12. No [System Services] section: the step fails before anything is reloaded or started.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'A=1', $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Missing section: fails, INF unchanged, nothing requested' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*was not found*' -and (Get-Requests $site).Count -eq 0) (Format-Result $site $r)
Remove-Site $site

# 13. A header with text after it is refused, as the retirement runbook refuses it.
$in = ConvertTo-Bytes @('[System Services] ; services', $CRLF, $historyInf, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site
Check 'Header with trailing text: fails, INF unchanged, nothing requested' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*has text after it*' -and (Get-Requests $site).Count -eq 0) (Format-Result $site $r)
Remove-Site $site

# 14. A read-only INF cannot be written: the step fails there, nothing is reloaded or started.
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF)
$site = New-Site $in
Set-ItemProperty -LiteralPath $site.Inf -Name IsReadOnly -Value $true
$r = Invoke-Script $site
Check 'Read-only INF: fails, INF unchanged, nothing requested' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*read-only*' -and (Get-Requests $site).Count -eq 0 -and (Get-OtherFiles $site).Count -eq 0) (Format-Result $site $r)
Remove-Site $site

# 15. The Control Program takes the reload but does not list the new entry: the step fails and
#     says the INF is already updated. No start is requested.
$in = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF)
$expected = ConvertTo-Bytes @('[System Services]', $CRLF, $historyInf, $CRLF, $newLine, $CRLF)
$site = New-Site $in
$r = Invoke-Script $site -Behaviour 'ReloadAddsNothing'
Check 'Reload lists nothing: fails after the INF update, no start' ((Test-SameBytes $r.Bytes $expected) -and "$($r.Error)" -like '*does not list StartCallLogger.bat*' -and "$($r.Error)" -like '*now holds*' -and ((Get-Requests $site) -join '|') -eq 'ReloadServices') (Format-Result $site $r)
Remove-Site $site

# 16. Nothing takes the reload request: the step fails at the deadline.
$site = New-Site $in
$r = Invoke-Script $site -NoControlProgram
Check 'No Control Program: fails after the INF update' ((Test-SameBytes $r.Bytes $expected) -and "$($r.Error)" -like '*does not list StartCallLogger.bat*') (Format-Result $site $r)
Remove-Site $site

# 17. An earlier request nobody takes: the step fails before sending its own.
$site = New-Site $in
New-ItemProperty -LiteralPath $site.Control -Name 'Request' -Value 'Stop:x' -PropertyType String | Out-Null
$r = Invoke-Script $site -NoControlProgram
$request = (Get-ItemProperty -LiteralPath $site.Control -Name 'Request').Request
Check 'Earlier request pending: fails, its request is left alone' ((Test-SameBytes $r.Bytes $expected) -and "$($r.Error)" -like '*earlier request*' -and $request -eq 'Stop:x') (Format-Result $site $r)
Remove-Site $site

# 18. No ServicesManager key yet: that is no entries, not an error; the reload creates it.
$site = New-Site $in -NoServicesKey
$r = Invoke-Script $site
Check 'Missing ServicesManager key: registered once the reload creates it' ((Test-SameBytes $r.Bytes $expected) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 19. As an Octopus step: the INF path and package name come from the deployment's variables.
$site = New-Site $in
$r = Invoke-Script $site -UseOctopusVariables
Check 'Octopus variables supply the INF path and package name' ((Test-SameBytes $r.Bytes $expected) -and (Test-Registered $site $r)) (Format-Result $site $r)
Remove-Site $site

# 20. A package name the service line cannot carry is refused.
$site = New-Site $in
$r = Invoke-Script $site -Package 'Call,Logger'
Check 'Package name with a comma: refused, nothing changed' ((Test-SameBytes $r.Bytes $in) -and "$($r.Error)" -like '*cannot carry*' -and (Get-Requests $site).Count -eq 0) (Format-Result $site $r)
Remove-Site $site

# 21. The script carries the same Write-InfFileSafely as the INF writer runbook.
$writerText = Get-FunctionText $writerPath 'Write-InfFileSafely'
$scriptText = Get-FunctionText $scriptPath 'Write-InfFileSafely'
Check 'add-api-to-synthesys-inf.ps1 carries an identical Write-InfFileSafely' ($null -ne $writerText -and $writerText -ceq $scriptText) 'Its copy differs from the writer''s, or is missing.'

if (Test-Path -Path $registryRoot) { Remove-Item -Path $registryRoot -Recurse -Force }

Write-Host ""
Write-Host "$script:passes passed, $script:failures failed"
if ($script:failures -gt 0) { exit 1 }
exit 0
