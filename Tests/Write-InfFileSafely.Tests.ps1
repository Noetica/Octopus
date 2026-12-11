<#
.SYNOPSIS
    Tests for Write-InfFileSafely, the staged INF replace in Write-OctopusVariablesToInf.ps1,
    SetDefaultCountryCode.ps1, AddTalkdeskBranding.ps1 and RemoveLegacyCallLogger.ps1 (DEF-323).

.DESCRIPTION
    All four scripts carry an identical copy of the function, so they stay self-contained. This file
    checks the copies match, then loads the function from the writer and tests it. Rare Windows
    replace failures cannot be triggered on demand, so the function takes -ReplaceAction and the
    tests pass a fake that fails in each documented way. One test uses the real File.Replace.

        powershell -NoProfile -File .\Tests\Write-InfFileSafely.Tests.ps1
        pwsh       -NoProfile -File .\Tests\Write-InfFileSafely.Tests.ps1

    Windows only: the permission and hard-link cases use icacls and New-Item -ItemType HardLink.
    Exits 0 when every case passes, 1 otherwise. Pure ASCII.
#>

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$writerPath = Join-Path $root 'Scripts\Runbooks\Write-OctopusVariablesToInf.ps1'
$countryPath = Join-Path $root 'Scripts\Runbooks\SetDefaultCountryCode.ps1'
$brandingPath = Join-Path $root 'Scripts\Runbooks\AddTalkdeskBranding.ps1'
$retirePath = Join-Path $root 'Scripts\Runbooks\RemoveLegacyCallLogger.ps1'
$registerPath = Join-Path $root 'Scripts\add-api-to-synthesys-inf.ps1'
. (Join-Path $PSScriptRoot 'InfTestHelpers.ps1')

function Get-FunctionText {
    param([string]$ScriptPath, [string]$Name)
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$tokens, [ref]$errors)
    $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true) | Select-Object -First 1
    if ($null -eq $fn) { return $null }
    return ($fn.Extent.Text -replace "`r`n", "`n")
}

function Pass([string]$Name) { $script:passes++; Write-Host "PASS  $Name" -ForegroundColor Green }
function Fail([string]$Name, [string]$Detail) { $script:failures++; Write-Host "FAIL  $Name" -ForegroundColor Red; if ($Detail) { Write-Host "      $Detail" } }

function New-TestDir {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("def323-dir-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    return $dir
}

function Remove-TestDir([string]$Dir) {
    Get-ChildItem -LiteralPath $Dir -Force -Recurse | ForEach-Object { if (-not $_.PSIsContainer) { $_.IsReadOnly = $false } }
    Remove-Item -LiteralPath $Dir -Recurse -Force
}

function Get-Others {
    # Names in the directory other than synthesys.inf (staging or backup files left behind).
    param([string]$Dir)
    return @(Get-ChildItem -LiteralPath $Dir -Force | Where-Object { $_.Name -ne 'synthesys.inf' } | ForEach-Object Name)
}

function Get-AccessSddl([string]$File) {
    # The file's access rules (DACL) as SDDL, through .NET so no module is needed.
    $access = [System.Security.AccessControl.AccessControlSections]::Access
    if ($PSVersionTable.PSEdition -eq 'Core') { $security = [System.IO.FileSystemAclExtensions]::GetAccessControl((New-Object System.IO.FileInfo($File)), $access) }
    else { $security = [System.IO.File]::GetAccessControl($File, $access) }
    return $security.GetSecurityDescriptorSddlForm($access)
}

function Test-SameBytes([byte[]]$A, [byte[]]$B) {
    return ([Convert]::ToBase64String($A) -ceq [Convert]::ToBase64String($B))
}

$old = ConvertTo-Bytes @('[System]', $CRLF, 'Key=old', $CRLF, 'Password=secret', $CRLF)
$new = ConvertTo-Bytes @('[System]', $CRLF, 'Key=new', $CRLF, 'Password=secret', $CRLF)

Write-Host "Write-InfFileSafely tests under PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

# 0. Through the scripts: a hard-linked INF makes both runbooks fail and leaves both names unchanged.
foreach ($case in @('writer', 'country code')) {
    $dir = New-TestDir
    $path = Join-Path $dir 'synthesys.inf'
    $in = ConvertTo-Bytes @('[System]', $CRLF, 'TenantName=old', $CRLF, '[Predictive]', $CRLF, 'DefaultCountryCode=+1', $CRLF)
    [System.IO.File]::WriteAllBytes($path, $in)
    $otherName = Join-Path $dir 'other-name.inf'
    New-Item -ItemType HardLink -Path $otherName -Value $path | Out-Null
    $err = $null
    $global:LASTEXITCODE = 0
    try {
        $ErrorActionPreference = 'Continue'
        if ($case -eq 'writer') {
            $OctopusParameters = @{ T = 'new' }
            & $writerPath -InfPath $path -Mappings @('System|TenantName|T') -Confirm:$false 6>$null 2>$null | Out-Null
        }
        else {
            $OctopusParameters = @{ 'Tenant.DefaultCountryCode' = '+44'; 'Noetica.Inf' = $path }
            & $countryPath 6>$null 2>$null | Out-Null
            if ($LASTEXITCODE -ne 0) { $err = "exit code $LASTEXITCODE" }
        }
    }
    catch { $err = $_ }
    finally { $ErrorActionPreference = 'Stop' }
    $same = (Test-SameBytes ([System.IO.File]::ReadAllBytes($path)) $in) -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($otherName)) $in)
    if ($null -ne $err -and $same) { Pass "Hard-linked INF: the $case runbook fails and both names are unchanged" }
    else { Fail "Hard-linked INF: the $case runbook fails and both names are unchanged" "error: $err; both unchanged: $same" }
    Remove-TestDir $dir
}

# 1. Every runbook that edits the INF carries the same function.
$writerText = Get-FunctionText $writerPath 'Write-InfFileSafely'
$countryText = Get-FunctionText $countryPath 'Write-InfFileSafely'
if ($null -eq $writerText -or $null -eq $countryText) {
    Fail 'Both scripts define Write-InfFileSafely' "writer: $($null -ne $writerText); country code: $($null -ne $countryText)"
    Write-Host ""
    Write-Host "$script:passes passed, $script:failures failed (remaining cases need the function)"
    exit 1
}
if ($writerText -ceq $countryText) { Pass 'Both scripts carry an identical Write-InfFileSafely' }
else { Fail 'Both scripts carry an identical Write-InfFileSafely' 'The two copies differ.' }
$brandingText = Get-FunctionText $brandingPath 'Write-InfFileSafely'
if ($writerText -ceq $brandingText) { Pass 'AddTalkdeskBranding.ps1 carries an identical Write-InfFileSafely' }
else { Fail 'AddTalkdeskBranding.ps1 carries an identical Write-InfFileSafely' 'Its copy differs from the writer''s, or is missing.' }
$retireText = Get-FunctionText $retirePath 'Write-InfFileSafely'
if ($writerText -ceq $retireText) { Pass 'RemoveLegacyCallLogger.ps1 carries an identical Write-InfFileSafely' }
else { Fail 'RemoveLegacyCallLogger.ps1 carries an identical Write-InfFileSafely' 'Its copy differs from the writer''s, or is missing.' }
$registerText = Get-FunctionText $registerPath 'Write-InfFileSafely'
if ($writerText -ceq $registerText) { Pass 'add-api-to-synthesys-inf.ps1 carries an identical Write-InfFileSafely' }
else { Fail 'add-api-to-synthesys-inf.ps1 carries an identical Write-InfFileSafely' 'Its copy differs from the writer''s, or is missing.' }

. ([scriptblock]::Create($writerText))

function Invoke-Safely {
    # Runs Write-InfFileSafely on a fresh synthesys.inf holding $old. Returns the outcome.
    param([scriptblock]$ReplaceAction, [scriptblock]$Arrange)
    $dir = New-TestDir
    $path = Join-Path $dir 'synthesys.inf'
    [System.IO.File]::WriteAllBytes($path, $old)
    if ($Arrange) { & $Arrange $dir $path }
    $script:attempts = 0
    $err = $null
    $warnings = $null
    try {
        if ($ReplaceAction) { Write-InfFileSafely -Path $path -Bytes $new -ReplaceAction $ReplaceAction -WarningVariable warnings -WarningAction SilentlyContinue }
        else { Write-InfFileSafely -Path $path -Bytes $new -WarningVariable warnings -WarningAction SilentlyContinue }
    }
    catch { $err = $_ }
    return [PSCustomObject]@{ Dir = $dir; Path = $path; Error = $err; Attempts = $script:attempts; Warnings = $warnings }
}

$realReplace = { param($s, $d, $b) $script:attempts++; [System.IO.File]::Replace($s, $d, $b) }

# 2. Success: the INF holds the new bytes, and no staging or backup file is left.
$r = Invoke-Safely $realReplace
$bytes = [System.IO.File]::ReadAllBytes($r.Path); $others = Get-Others $r.Dir
if ($null -eq $r.Error -and (Test-SameBytes $bytes $new) -and $others.Count -eq 0) { Pass 'Successful replace leaves only the new INF' }
else { Fail 'Successful replace leaves only the new INF' "error: $($r.Error); new bytes: $(Test-SameBytes $bytes $new); left: $($others -join ', ')" }
Remove-TestDir $r.Dir

# 3. Fault after Windows moved the INF to the backup (error 1177): the INF is restored from the backup.
$r = Invoke-Safely { param($s, $d, $b) $script:attempts++; [System.IO.File]::Move($d, $b); throw (New-Object System.IO.IOException 'simulated 1177') }
$exists = [System.IO.File]::Exists($r.Path); $others = Get-Others $r.Dir
if ($null -ne $r.Error -and "$($r.Error)" -like '*restored from its backup*' -and $exists -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($r.Path)) $old) -and $others.Count -eq 0) {
    Pass 'INF moved to the backup is restored, and nothing is left behind'
}
else { Fail 'INF moved to the backup is restored, and nothing is left behind' "error: $($r.Error); INF exists: $exists; left: $($others -join ', ')" }
Remove-TestDir $r.Dir

# 4. Fault after the move, and the restore is blocked: both files are kept and both paths reported.
$r = Invoke-Safely { param($s, $d, $b) $script:attempts++; [System.IO.File]::Move($d, $b); New-Item -ItemType Directory -Path $d | Out-Null; throw (New-Object System.IO.IOException 'simulated 1177') }
$backup = Get-ChildItem -LiteralPath $r.Dir -Force -Filter '*.bak' | Select-Object -First 1
$staging = Get-ChildItem -LiteralPath $r.Dir -Force -Filter '*.tmp' | Select-Object -First 1
$ok = $null -ne $r.Error -and "$($r.Error)" -like '*could not be restored*' -and $null -ne $backup -and $null -ne $staging
if ($ok) { $ok = (Test-SameBytes ([System.IO.File]::ReadAllBytes($backup.FullName)) $old) -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($staging.FullName)) $new) -and "$($r.Error)" -like "*$($backup.Name)*" -and "$($r.Error)" -like "*$($staging.Name)*" }
if ($ok) { Pass 'Blocked restore keeps the backup and the new content and reports both paths' }
else { Fail 'Blocked restore keeps the backup and the new content and reports both paths' "error: $($r.Error); backup: $($backup.Name); staging: $($staging.Name)" }
Remove-TestDir $r.Dir

# 5. A replace that fails with both files intact (error 1175 or 1176) is retried 5 times, then reported unchanged.
$r = Invoke-Safely { param($s, $d, $b) $script:attempts++; throw (New-Object System.IO.IOException 'simulated 1176') }
$others = Get-Others $r.Dir
if ($null -ne $r.Error -and "$($r.Error)" -like '*unchanged*' -and $r.Attempts -eq 5 -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($r.Path)) $old) -and $others.Count -eq 0) {
    Pass 'Failure with both files intact is retried 5 times, then reported unchanged'
}
else { Fail 'Failure with both files intact is retried 5 times, then reported unchanged' "error: $($r.Error); attempts: $($r.Attempts); left: $($others -join ', ')" }
Remove-TestDir $r.Dir

# 5b. Another process writes the INF while a retry waits: the retry is not made and that change is kept.
#     A breakpoint action on Start-Sleep stands in for the other process, writing during the wait.
$global:otherWrite = ConvertTo-Bytes @('[System]', $CRLF, 'Key=old', $CRLF, 'Password=changed-meanwhile', $CRLF)
$global:waitPath = $null
$breakpoint = Set-PSBreakpoint -Command 'Start-Sleep' -Action { if ($global:waitPath) { [System.IO.File]::WriteAllBytes($global:waitPath, $global:otherWrite) } }
try {
    $r = Invoke-Safely { param($s, $d, $b) $script:attempts++; throw (New-Object System.IO.IOException 'simulated 1176') } -Arrange { param($dir, $path) $global:waitPath = $path }
}
finally {
    Remove-PSBreakpoint -Breakpoint $breakpoint
    $global:waitPath = $null
}
$others = Get-Others $r.Dir
if ($null -ne $r.Error -and "$($r.Error)" -like '*Another process changed the INF*' -and $r.Attempts -eq 1 -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($r.Path)) $global:otherWrite) -and $others.Count -eq 0) {
    Pass 'A change made while a retry waits stops the retry and is kept'
}
else { Fail 'A change made while a retry waits stops the retry and is kept' "error: $($r.Error); attempts: $($r.Attempts); left: $($others -join ', ')" }
Remove-TestDir $r.Dir

# 5c. Another process writes the INF during a wait and holds it exclusively through the next check,
#     then releases it: the replace is not retried while the INF is unreadable, and the change is kept.
# 5d. The INF stays unreadable through every wait: it is never replaced, and the error says so.
foreach ($case in @('released', 'held')) {
    $global:otherWrite = ConvertTo-Bytes @('[System]', $CRLF, 'Key=old', $CRLF, 'Password=changed-and-held', $CRLF)
    $global:waitPath = $null
    $global:waits = 0
    $global:hold = $null
    $global:releaseAfterWaits = if ($case -eq 'released') { 2 } else { 99 }
    $breakpoint = Set-PSBreakpoint -Command 'Start-Sleep' -Action {
        if (-not $global:waitPath) { return }
        $global:waits++
        if ($global:waits -eq 1) {
            [System.IO.File]::WriteAllBytes($global:waitPath, $global:otherWrite)
            $global:hold = [System.IO.File]::Open($global:waitPath, 'Open', 'ReadWrite', 'None')
        }
        elseif ($global:waits -ge $global:releaseAfterWaits -and $null -ne $global:hold) {
            $global:hold.Dispose(); $global:hold = $null
        }
    }
    try {
        $r = Invoke-Safely { param($s, $d, $b) $script:attempts++; throw (New-Object System.IO.IOException 'simulated 1176') } -Arrange { param($dir, $path) $global:waitPath = $path }
    }
    finally {
        Remove-PSBreakpoint -Breakpoint $breakpoint
        if ($null -ne $global:hold) { $global:hold.Dispose(); $global:hold = $null }
        $global:waitPath = $null
    }
    $others = Get-Others $r.Dir
    $kept = Test-SameBytes ([System.IO.File]::ReadAllBytes($r.Path)) $global:otherWrite
    if ($case -eq 'released') {
        $name = 'A change held locked through a check is never replaced, and is kept once released'
        $ok = $null -ne $r.Error -and "$($r.Error)" -like '*Another process changed the INF*' -and $r.Attempts -eq 1 -and $kept -and $others.Count -eq 0
    }
    else {
        $name = 'An INF that stays unreadable after a failed replace is never replaced, and the error says so'
        $ok = $null -ne $r.Error -and "$($r.Error)" -like '*could not be read to confirm*' -and $r.Attempts -eq 1 -and $kept -and $others.Count -eq 0
    }
    if ($ok) { Pass $name }
    else { Fail $name "error: $($r.Error); attempts: $($r.Attempts); waits: $global:waits; change kept: $kept; left: $($others -join ', ')" }
    Remove-TestDir $r.Dir
}

# 5e. -ExpectedBytes: the INF changed after the caller read it, before this function did. Nothing is
#     staged or replaced, and the change is kept.
$dir = New-TestDir
$path = Join-Path $dir 'synthesys.inf'
$changedMeanwhile = ConvertTo-Bytes @('[System]', $CRLF, 'Key=old', $CRLF, 'Password=saved-meanwhile', $CRLF)
[System.IO.File]::WriteAllBytes($path, $changedMeanwhile)
$script:attempts = 0
$err = $null
try { Write-InfFileSafely -Path $path -Bytes $new -ExpectedBytes $old -ReplaceAction { param($s, $d, $b) $script:attempts++; [System.IO.File]::Replace($s, $d, $b) } }
catch { $err = $_ }
$others = Get-Others $dir
if ($null -ne $err -and "$err" -like '*Another process changed the INF*' -and $script:attempts -eq 0 -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($path)) $changedMeanwhile) -and $others.Count -eq 0) {
    Pass 'A change made before the function reads the INF is caught through -ExpectedBytes and kept'
}
else { Fail 'A change made before the function reads the INF is caught through -ExpectedBytes and kept' "error: $err; attempts: $script:attempts; left: $($others -join ', ')" }
Remove-TestDir $dir

# 5f. The INF changes after the new content is staged, before the first replace attempt. A breakpoint
#     action on the start of the replace loop stands in for the other process.
$global:otherWrite = ConvertTo-Bytes @('[System]', $CRLF, 'Key=old', $CRLF, 'Password=saved-before-replace', $CRLF)
$global:waitPath = $null
$breakpoint = Set-PSBreakpoint -Variable attempt -Mode Write -Action {
    if ($global:waitPath) { [System.IO.File]::WriteAllBytes($global:waitPath, $global:otherWrite); $global:waitPath = $null }
}
try {
    $r = Invoke-Safely $realReplace -Arrange { param($dir, $path) $global:waitPath = $path }
}
finally {
    Remove-PSBreakpoint -Breakpoint $breakpoint
    $global:waitPath = $null
}
$others = Get-Others $r.Dir
if ($null -ne $r.Error -and "$($r.Error)" -like '*Another process changed the INF*' -and $r.Attempts -eq 0 -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($r.Path)) $global:otherWrite) -and $others.Count -eq 0) {
    Pass 'A change made after staging, before the first replace, is caught and kept'
}
else { Fail 'A change made after staging, before the first replace, is caught and kept' "error: $($r.Error); attempts: $($r.Attempts); left: $($others -join ', ')" }
Remove-TestDir $r.Dir

# 5g. Another writer swaps a new INF into place (File.Replace on the path) while the final check has
#     the INF open, before it reads any bytes. A breakpoint action on the check's MemoryStream stands
#     in for that writer. The newer file must never be overwritten silently: either the swap is
#     refused while the check reads, or the swap lands and the run stops with the swapped file kept.
$global:swapPath = $null
$global:swapOutcome = $null
$global:swapBytes = ConvertTo-Bytes @('[System]', $CRLF, 'Key=old', $CRLF, 'Password=swapped-in', $CRLF)
$breakpoint = Set-PSBreakpoint -Variable reader -Mode Write -Action {
    if (-not $global:swapPath) { return }
    $source = Join-Path ([System.IO.Path]::GetDirectoryName($global:swapPath)) 'swap-source.inf'
    [System.IO.File]::WriteAllBytes($source, $global:swapBytes)
    try { [System.IO.File]::Replace($source, $global:swapPath, [NullString]::Value); $global:swapOutcome = 'swapped' }
    catch { $global:swapOutcome = 'refused'; Remove-Item -LiteralPath $source -Force -ErrorAction SilentlyContinue }
    $global:swapPath = $null
}
try {
    $r = Invoke-Safely $realReplace -Arrange { param($dir, $path) $global:swapPath = $path }
}
finally {
    Remove-PSBreakpoint -Breakpoint $breakpoint
    $global:swapPath = $null
}
$final = [System.IO.File]::ReadAllBytes($r.Path)
$others = Get-Others $r.Dir
$refusedOk = $global:swapOutcome -eq 'refused' -and $null -eq $r.Error -and (Test-SameBytes $final $new)
$stoppedOk = $global:swapOutcome -eq 'swapped' -and $null -ne $r.Error -and (Test-SameBytes $final $global:swapBytes)
if (($refusedOk -or $stoppedOk) -and $others.Count -eq 0) {
    Pass "A swap of the INF during the final check never overwrites the newer file (swap $global:swapOutcome)"
}
else { Fail 'A swap of the INF during the final check never overwrites the newer file' "swap: $global:swapOutcome; error: $($r.Error); INF is ours: $(Test-SameBytes $final $new); INF is swapped: $(Test-SameBytes $final $global:swapBytes); left: $($others -join ', ')" }
Remove-TestDir $r.Dir

# 5h. Another writer tries to save the INF in place while the final check has it open. If that were
#     allowed, a save landing after the check had read part of the file would be approved as the
#     old bytes and then overwritten. The exact interleaving inside the read cannot be timed from
#     PowerShell, so this checks the rule that prevents it: no process can open the INF for writing
#     while the check reads it. A breakpoint action on the check's MemoryStream makes the attempt.
$global:savePath = $null
$global:saveOutcome = $null
$breakpoint = Set-PSBreakpoint -Variable reader -Mode Write -Action {
    if (-not $global:savePath) { return }
    try {
        $writer = [System.IO.File]::Open($global:savePath, 'Open', 'Write', 'ReadWrite')
        try { $writer.Seek(0, 'End') | Out-Null; $writer.WriteByte(59); $writer.Flush() } finally { $writer.Dispose() }
        $global:saveOutcome = 'written'
    }
    catch { $global:saveOutcome = 'refused' }
    $global:savePath = $null
}
try {
    $r = Invoke-Safely $realReplace -Arrange { param($dir, $path) $global:savePath = $path }
}
finally {
    Remove-PSBreakpoint -Breakpoint $breakpoint
    $global:savePath = $null
}
$others = Get-Others $r.Dir
if ($global:saveOutcome -eq 'refused' -and $null -eq $r.Error -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($r.Path)) $new) -and $others.Count -eq 0) {
    Pass 'No process can write the INF in place while the final check reads it'
}
else { Fail 'No process can write the INF in place while the final check reads it' "save: $global:saveOutcome; error: $($r.Error); left: $($others -join ', ')" }
Remove-TestDir $r.Dir

# 6. A non-IO failure (access denied) is not retried.
$r = Invoke-Safely { param($s, $d, $b) $script:attempts++; throw (New-Object System.UnauthorizedAccessException 'simulated access denied') }
if ($null -ne $r.Error -and "$($r.Error)" -like '*unchanged*' -and $r.Attempts -eq 1) { Pass 'Access denied is not retried and is reported unchanged' }
else { Fail 'Access denied is not retried and is reported unchanged' "error: $($r.Error); attempts: $($r.Attempts)" }
Remove-TestDir $r.Dir

# 7. Real File.Replace: the INF is held open without delete sharing for two attempts, then released.
$script:lock = $null
$r = Invoke-Safely {
    param($s, $d, $b)
    $script:attempts++
    if ($script:attempts -le 2) { if ($null -eq $script:lock) { $script:lock = [System.IO.File]::Open($d, 'Open', 'Read', 'Read') } }
    elseif ($null -ne $script:lock) { $script:lock.Dispose(); $script:lock = $null }
    [System.IO.File]::Replace($s, $d, $b)
}
if ($null -ne $script:lock) { $script:lock.Dispose(); $script:lock = $null }
$others = Get-Others $r.Dir
if ($null -eq $r.Error -and $r.Attempts -eq 3 -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($r.Path)) $new) -and $others.Count -eq 0) {
    Pass 'Real replace blocked by a sharing lock is retried and succeeds'
}
else { Fail 'Real replace blocked by a sharing lock is retried and succeeds' "error: $($r.Error); attempts: $($r.Attempts); left: $($others -join ', ')" }
Remove-TestDir $r.Dir

# 8. Permissions: the staging file has the INF's own access rules before the replace, and the INF keeps them.
#    The INF has inheritance disabled and grants only the current user; the folder grants Everyone read.
#    This shows the staging file's rules at replace time; that they are set before content is written
#    holds by code order only.
$sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$script:stagingSddl = $null
$r = Invoke-Safely -Arrange {
    param($dir, $path)
    & icacls.exe $dir /grant '*S-1-1-0:(OI)(CI)R' | Out-Null
    & icacls.exe $path /inheritance:r /grant:r "*${sid}:F" | Out-Null
    $script:infSddl = Get-AccessSddl $path
} -ReplaceAction {
    param($s, $d, $b)
    $script:attempts++
    $script:stagingSddl = Get-AccessSddl $s
    [System.IO.File]::Replace($s, $d, $b)
}
$finalSddl = Get-AccessSddl $r.Path
if ($null -eq $r.Error -and $script:stagingSddl -eq $script:infSddl -and $finalSddl -eq $script:infSddl -and $script:infSddl -notmatch 'WD') {
    Pass 'Staging file and final INF have the INF''s own access rules'
}
else { Fail 'Staging file and final INF have the INF''s own access rules' "error: $($r.Error); INF: $script:infSddl; staging: $script:stagingSddl; final: $finalSddl" }
Remove-TestDir $r.Dir

# 9. A read-only INF is refused before anything is staged.
$r = Invoke-Safely $realReplace -Arrange { param($dir, $path) Set-ItemProperty -LiteralPath $path -Name IsReadOnly -Value $true }
$others = Get-Others $r.Dir
if ($null -ne $r.Error -and "$($r.Error)" -like '*read-only*' -and $r.Attempts -eq 0 -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($r.Path)) $old) -and $others.Count -eq 0) {
    Pass 'Read-only INF is refused before staging'
}
else { Fail 'Read-only INF is refused before staging' "error: $($r.Error); attempts: $($r.Attempts); left: $($others -join ', ')" }
Remove-TestDir $r.Dir

# 10. An INF with a second name (hard link) is refused, so no name is left with stale settings.
$r = Invoke-Safely $realReplace -Arrange { param($dir, $path) New-Item -ItemType HardLink -Path (Join-Path $dir 'other-name.inf') -Value $path | Out-Null }
$otherName = Join-Path $r.Dir 'other-name.inf'
if ($null -ne $r.Error -and "$($r.Error)" -like '*hard link*' -and $r.Attempts -eq 0 -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($r.Path)) $old) -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($otherName)) $old)) {
    Pass 'INF with a hard link is refused and both names are unchanged'
}
else { Fail 'INF with a hard link is refused and both names are unchanged' "error: $($r.Error); attempts: $($r.Attempts)" }
Remove-TestDir $r.Dir

# 12. A backup that cannot be deleted after success gives a warning with its path; the update still succeeds.
$r = Invoke-Safely {
    param($s, $d, $b)
    $script:attempts++
    [System.IO.File]::Replace($s, $d, $b)
    # Hold the backup open without delete sharing, so its deletion fails.
    $script:lock = [System.IO.File]::Open($b, 'Open', 'Read', 'Read')
}
if ($null -ne $script:lock) { $script:lock.Dispose(); $script:lock = $null }
$backup = Get-ChildItem -LiteralPath $r.Dir -Force -Filter '*.bak' | Select-Object -First 1
if ($null -eq $r.Error -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($r.Path)) $new) -and $null -ne $backup -and "$($r.Warnings)" -like "*$($backup.Name)*") {
    Pass 'Undeletable backup gives a warning with its path and the update succeeds'
}
else { Fail 'Undeletable backup gives a warning with its path and the update succeeds' "error: $($r.Error); backup: $($backup.Name); warnings: $($r.Warnings)" }
Remove-TestDir $r.Dir

Write-Host ""
Write-Host "$script:passes passed, $script:failures failed"
if ($script:failures -gt 0) { exit 1 }
exit 0
