<#
.SYNOPSIS
    Tests for Scripts\Runbooks\AddTalkdeskBranding.ps1.

.DESCRIPTION
    Every case runs the runbook against a fresh temp folder holding its own synthesys.inf,
    Properties and OptionalProperties, never the real C:\Synthesys. The identical copy of
    Write-InfFileSafely is checked by Tests\Write-InfFileSafely.Tests.ps1.

        powershell -NoProfile -File .\Tests\AddTalkdeskBranding.Tests.ps1
        pwsh       -NoProfile -File .\Tests\AddTalkdeskBranding.Tests.ps1

    Exits 0 when every case passes, 1 otherwise. Pure ASCII.
#>

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $root 'Scripts\Runbooks\AddTalkdeskBranding.ps1'
. (Join-Path $PSScriptRoot 'InfTestHelpers.ps1')

function Pass([string]$Name) { $script:passes++; Write-Host "PASS  $Name" -ForegroundColor Green }
function Fail([string]$Name, [string]$Detail) { $script:failures++; Write-Host "FAIL  $Name" -ForegroundColor Red; if ($Detail) { Write-Host "      $Detail" } }
function Check([string]$Name, [bool]$Condition, [string]$Detail) { if ($Condition) { Pass $Name } else { Fail $Name $Detail } }

function Test-SameBytes([byte[]]$A, [byte[]]$B) {
    return ([Convert]::ToBase64String($A) -ceq [Convert]::ToBase64String($B))
}

function New-Site {
    # A temp Etc folder with Properties, OptionalProperties and synthesys.inf holding $InfBytes.
    param([byte[]]$InfBytes, [switch]$NoProperties)
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("talkdesk-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    if (-not $NoProperties) { New-Item -ItemType Directory -Path (Join-Path $dir 'Properties') | Out-Null }
    New-Item -ItemType Directory -Path (Join-Path $dir 'OptionalProperties') | Out-Null
    $inf = Join-Path $dir 'synthesys.inf'
    [System.IO.File]::WriteAllBytes($inf, $InfBytes)
    return [PSCustomObject]@{
        Dir      = $dir
        Inf      = $inf
        Props    = Join-Path $dir 'Properties'
        Optional = Join-Path $dir 'OptionalProperties'
        Xml      = Join-Path $dir 'Properties\TalkdeskBranded.xml'
        Txt      = Join-Path $dir 'OptionalProperties\TalkdeskBranded.txt'
    }
}

function Invoke-Runbook {
    # Runs the runbook on $Site. Returns the error, or $null on success.
    param($Site, [switch]$WhatIf, [switch]$UseOctopusVariable)
    $err = $null
    try {
        if ($UseOctopusVariable) {
            $OctopusParameters = @{ 'Noetica.Inf' = $Site.Inf }
            & $scriptPath -PropertiesPath $Site.Props -OptionalPropertiesPath $Site.Optional 6>$null | Out-Null
        }
        else {
            & $scriptPath -InfPath $Site.Inf -PropertiesPath $Site.Props -OptionalPropertiesPath $Site.Optional -WhatIf:$WhatIf 6>$null | Out-Null
        }
    }
    catch { $err = $_ }
    return $err
}

function Get-Names([string]$Dir) {
    return @(Get-ChildItem -LiteralPath $Dir -Force -Recurse | ForEach-Object { $_.FullName.Substring($Dir.Length + 1) } | Sort-Object)
}

$added = @(
    'TalkdeskOAUTHUrl=', $CRLF,
    'TalkdeskOAUTHScope=cas-call:authenticate', $CRLF,
    'TalkdeskOAUTHClientId=', $CRLF,
    'TalkdeskOAUTHClientSecret=', $CRLF,
    'BrandingAuthenticateUrl=', $CRLF,
    'BrandingTimeoutMs=1000', $CRLF
)

$typical = ConvertTo-Bytes @(
    '[System]', $CRLF, 'Server=X', $CRLF, $CRLF,
    '[SynthesysSwitch]', $CRLF, '; Default settings', $CRLF, 'MaxRingTime=20', $CRLF, ';BillingWebhook=http://x', $CRLF, $CRLF,
    '[SynthesysSwitch-SWITCH01]', $CRLF, 'EndpointAddress=net.tcp://x', $CRLF
)
$typicalAfter = ConvertTo-Bytes (@(
    '[System]', $CRLF, 'Server=X', $CRLF, $CRLF,
    '[SynthesysSwitch]', $CRLF, '; Default settings', $CRLF, 'MaxRingTime=20', $CRLF, ';BillingWebhook=http://x', $CRLF) + $added + @($CRLF,
    '[SynthesysSwitch-SWITCH01]', $CRLF, 'EndpointAddress=net.tcp://x', $CRLF
))

Write-Host "AddTalkdeskBranding tests under PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

# 1. A typical INF: all three steps, keys added after the section's last non-blank line.
$site = New-Site $typical
$err = Invoke-Runbook $site
Check 'Typical: runs without error' ($null -eq $err) "$err"
Assert-Bytes 'Typical: keys added at the end of [SynthesysSwitch], every other byte kept' $typicalAfter ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $null })

$xmlBytes = [System.IO.File]::ReadAllBytes($site.Xml)
$xmlBody = [System.Text.Encoding]::UTF8.GetString($xmlBytes, 3, $xmlBytes.Length - 3)
Check 'XML: starts with a UTF-8 BOM' ($xmlBytes.Length -gt 3 -and $xmlBytes[0] -eq 0xEF -and $xmlBytes[1] -eq 0xBB -and $xmlBytes[2] -eq 0xBF)
Check 'XML: every line ends in CRLF' (($xmlBody -replace "`r`n", '') -notmatch "[`r`n]")
Check 'XML: ends with </Property> and CRLF' ($xmlBody.EndsWith("</Property>`r`n"))
Check 'XML: keeps the tab indents and the space-indented module' ($xmlBody.Contains("`r`n`t<DisplayName>Talkdesk Branding</DisplayName>`r`n") -and $xmlBody.Contains("<Modules>`r`n    SynthesysSwitch`r`n`t</Modules>"))
$doc = New-Object System.Xml.XmlDocument
$doc.Load($site.Xml)
Check 'XML: parses, with the TalkdeskBranded Boolean property' ($doc.Property.name -eq 'TalkdeskBranded' -and $doc.Property.type -eq 'Boolean' -and $doc.Property.Default -eq 'False')
Check 'TXT: holds exactly TalkdeskBranded, ASCII, no BOM, no newline' (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Txt)) (ConvertTo-Bytes @('TalkdeskBranded')))

# 2. A second run changes nothing and leaves no staging or backup files.
$namesBefore = Get-Names $site.Dir
$xmlBefore = [System.IO.File]::ReadAllBytes($site.Xml)
$infTime = (Get-Item -LiteralPath $site.Inf).LastWriteTimeUtc
Start-Sleep -Milliseconds 50
$err = Invoke-Runbook $site
Check 'Re-run: runs without error' ($null -eq $err) "$err"
Check 'Re-run: INF bytes unchanged' (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter)
Check 'Re-run: INF not rewritten' ((Get-Item -LiteralPath $site.Inf).LastWriteTimeUtc -eq $infTime)
Check 'Re-run: XML unchanged' (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Xml)) $xmlBefore)
$namesAfter = Get-Names $site.Dir
Check 'Re-run: no other files appear' (($namesAfter -join '|') -eq ($namesBefore -join '|')) "$($namesAfter -join ', ')"
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 3. Existing values survive; a commented-out key does not count; key names match case-insensitively.
$in = ConvertTo-Bytes @(
    '[synthesysswitch]', $CRLF, ';TalkdeskOAUTHUrl=http://old', $CRLF, '  talkdeskoauthclientid = abc', $CRLF,
    'TalkdeskOAUTHClientSecret=s3cret', $CRLF, 'BrandingTimeoutMs=5000', $CRLF
)
$expected = ConvertTo-Bytes @(
    '[synthesysswitch]', $CRLF, ';TalkdeskOAUTHUrl=http://old', $CRLF, '  talkdeskoauthclientid = abc', $CRLF,
    'TalkdeskOAUTHClientSecret=s3cret', $CRLF, 'BrandingTimeoutMs=5000', $CRLF,
    'TalkdeskOAUTHUrl=', $CRLF, 'TalkdeskOAUTHScope=cas-call:authenticate', $CRLF, 'BrandingAuthenticateUrl=', $CRLF
)
$site = New-Site $in
$err = Invoke-Runbook $site
Assert-Bytes 'Existing keys keep their values; only missing keys are added' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $err })
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 4. Existing XML and TXT files are left alone.
$site = New-Site $typical
[System.IO.File]::WriteAllBytes($site.Xml, (ConvertTo-Bytes @('<custom/>')))
[System.IO.File]::WriteAllBytes($site.Txt, (ConvertTo-Bytes @('Custom', $CRLF)))
$err = Invoke-Runbook $site
Check 'Existing files: runs without error' ($null -eq $err) "$err"
Check 'Existing files: XML left unchanged' (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Xml)) (ConvertTo-Bytes @('<custom/>')))
Check 'Existing files: TXT left unchanged' (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Txt)) (ConvertTo-Bytes @('Custom', $CRLF)))
Check 'Existing files: INF still updated' (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter)
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 5. Neither a machine suffix nor a Windows-1252 ellipsis (85) belongs to the target section name.
$in = ConvertTo-Bytes @('[System]', $CRLF, 'Server=X', $CRLF, '[SynthesysSwitch-SWITCH01]', $CRLF,
    'EndpointAddress=x', $CRLF, '[SynthesysSwitch', 0x85, ']', $CRLF)
$site = New-Site $in
$err = Invoke-Runbook $site
Check 'Missing section: fails' ($null -ne $err -and "$err" -like '*Section `[SynthesysSwitch`] was not found*') "$err"
Check 'Missing section: INF unchanged' (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in)
Check 'Missing section: no XML or TXT created' (-not (Test-Path -LiteralPath $site.Xml) -and -not (Test-Path -LiteralPath $site.Txt))
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 6. A missing folder: fails and changes nothing.
$site = New-Site $typical -NoProperties
$err = Invoke-Runbook $site
Check 'Missing Properties folder: fails' ($null -ne $err -and "$err" -like '*Folder not found*') "$err"
Check 'Missing Properties folder: INF unchanged, no TXT created' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and -not (Test-Path -LiteralPath $site.Txt))
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 7. Windows-1252 bytes and LF endings kept; section last with no final newline gains one.
#    85 (an ellipsis) is not whitespace in Windows-1252 and must not hide a key.
$in = ConvertTo-Bytes @('[System]', $LF, 'Name=Caf', $eAcute, $LF, '[SynthesysSwitch]', $LF, 'Note=', 0x85, $LF, 0x85, 'BrandingTimeoutMs=1', $LF, 'MaxRingTime=20')
$expected = ConvertTo-Bytes @('[System]', $LF, 'Name=Caf', $eAcute, $LF, '[SynthesysSwitch]', $LF, 'Note=', 0x85, $LF, 0x85, 'BrandingTimeoutMs=1', $LF, 'MaxRingTime=20', $LF,
    'TalkdeskOAUTHUrl=', $LF, 'TalkdeskOAUTHScope=cas-call:authenticate', $LF, 'TalkdeskOAUTHClientId=', $LF,
    'TalkdeskOAUTHClientSecret=', $LF, 'BrandingAuthenticateUrl=', $LF, 'BrandingTimeoutMs=1000', $LF)
$site = New-Site $in
$err = Invoke-Runbook $site
Assert-Bytes 'ANSI bytes and LF kept; last line gains an ending; 85 does not count as whitespace' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $err })
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 8. A UTF-8 BOM is kept and none is added.
$bom = [byte[]](0xEF, 0xBB, 0xBF)
$site = New-Site (ConvertTo-Bytes (@($bom) + @('[SynthesysSwitch]', $CRLF, 'Name=Caf', $eAcuteUtf8, $CRLF)))
$err = Invoke-Runbook $site
Assert-Bytes 'UTF-8 BOM and UTF-8 text kept' (ConvertTo-Bytes (@($bom) + @('[SynthesysSwitch]', $CRLF, 'Name=Caf', $eAcuteUtf8, $CRLF) + $added)) ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $err })
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 9. UTF-16 LE with BOM stays UTF-16 LE.
$utf16 = New-Object System.Text.UnicodeEncoding($false, $true)
$in = [byte[]]($utf16.GetPreamble() + $utf16.GetBytes("[SynthesysSwitch]`r`nName=Caf$([char]0xE9)`r`n"))
$addedText = "TalkdeskOAUTHUrl=`r`nTalkdeskOAUTHScope=cas-call:authenticate`r`nTalkdeskOAUTHClientId=`r`nTalkdeskOAUTHClientSecret=`r`nBrandingAuthenticateUrl=`r`nBrandingTimeoutMs=1000`r`n"
$expected = [byte[]]($utf16.GetPreamble() + $utf16.GetBytes("[SynthesysSwitch]`r`nName=Caf$([char]0xE9)`r`n$addedText"))
$site = New-Site $in
$err = Invoke-Runbook $site
Assert-Bytes 'UTF-16 LE file stays UTF-16 LE with its BOM' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $err })
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 10. An empty [SynthesysSwitch] section at the end of the file, with a blank line after it.
$site = New-Site (ConvertTo-Bytes @('[SynthesysSwitch]', $CRLF, $CRLF))
$err = Invoke-Runbook $site
Assert-Bytes 'Empty section: keys go straight after the header' (ConvertTo-Bytes (@('[SynthesysSwitch]', $CRLF) + $added + @($CRLF))) ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $err })
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 11. -WhatIf changes nothing.
$site = New-Site $typical
$err = Invoke-Runbook $site -WhatIf
Check 'WhatIf: runs without error' ($null -eq $err) "$err"
Check 'WhatIf: nothing written' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and -not (Test-Path -LiteralPath $site.Xml) -and -not (Test-Path -LiteralPath $site.Txt))
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 12. The INF path comes from the Octopus variable Noetica.Inf when -InfPath is not given.
$site = New-Site $typical
$err = Invoke-Runbook $site -UseOctopusVariable
Check 'Noetica.Inf: INF updated' ($null -eq $err -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter)) "$err"
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 13. The inserted lines must leave the existing LF blank line intact in a mixed-ending INF.
$cr = "`r"
$before = @('[System]', $cr, 'Server=X', $cr, '[SynthesysSwitch]', $CRLF, 'MaxRingTime=20', $CRLF)
$after = @($LF, '[Other]', $CRLF)
$inserted = $added -replace $CRLF, $cr
$inserted[-1] = $CRLF
$site = New-Site (ConvertTo-Bytes ($before + $after))
$err = Invoke-Runbook $site
Assert-Bytes 'Mixed endings: insertion preserves the LF blank line' (ConvertTo-Bytes ($before + $inserted + $after)) ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $err })
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 14. A header with text after the ] is still a header: the next one ends the section, and the
#     target section is found with its own trailing comment.
$in = ConvertTo-Bytes @('[SynthesysSwitch] ; main', $CRLF, 'MaxRingTime=20', $CRLF, $CRLF, '[SynthesysSwitch-SWITCH01] ; site A', $CRLF, 'EndpointAddress=x', $CRLF)
$expected = ConvertTo-Bytes (@('[SynthesysSwitch] ; main', $CRLF, 'MaxRingTime=20', $CRLF) + $added + @($CRLF, '[SynthesysSwitch-SWITCH01] ; site A', $CRLF, 'EndpointAddress=x', $CRLF))
$site = New-Site $in
$err = Invoke-Runbook $site
Assert-Bytes 'Headers with trailing comments: keys go into [SynthesysSwitch], not the next section' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $err })
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 15. A comment directly above the next header stays with that header. A comment followed by a
#     blank line stays in this section, and the keys go after it.
$in = ConvertTo-Bytes @('[SynthesysSwitch]', $CRLF, 'A=1', $CRLF, ';Old=1', $CRLF, $CRLF, '; Switch 1 settings', $CRLF, '; more', $CRLF, '[SynthesysSwitch-SWITCH01]', $CRLF)
$expected = ConvertTo-Bytes (@('[SynthesysSwitch]', $CRLF, 'A=1', $CRLF, ';Old=1', $CRLF) + $added + @($CRLF, '; Switch 1 settings', $CRLF, '; more', $CRLF, '[SynthesysSwitch-SWITCH01]', $CRLF))
$site = New-Site $in
$err = Invoke-Runbook $site
Assert-Bytes 'Comments labelling the next header stay above it' $expected ([PSCustomObject]@{ Bytes = [System.IO.File]::ReadAllBytes($site.Inf); Error = $err })
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 16. A read-only INF: fails before either property file is created.
$site = New-Site $typical
(Get-Item -LiteralPath $site.Inf).IsReadOnly = $true
$err = Invoke-Runbook $site
Check 'Read-only INF: fails' ($null -ne $err -and "$err" -like '*read-only*') "$err"
Check 'Read-only INF: INF unchanged, no XML or TXT created' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and -not (Test-Path -LiteralPath $site.Xml) -and -not (Test-Path -LiteralPath $site.Txt))
(Get-Item -LiteralPath $site.Inf).IsReadOnly = $false
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 17. A property file that cannot be created after the INF write: the error says the INF was updated.
$site = New-Site $typical
New-Item -ItemType Directory -Path $site.Xml | Out-Null
$err = Invoke-Runbook $site
Check 'XML blocked after the INF write: fails and says the INF was updated' ($null -ne $err -and "$err" -like '*already added to `[SynthesysSwitch`]*Run the runbook again*') "$err"
Check 'XML blocked after the INF write: INF updated, TXT not created' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter) -and -not (Test-Path -LiteralPath $site.Txt))
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 18. An explicit -InfPath with [ and ] is taken literally.
$site = New-Site $typical
$bracketDir = Join-Path $site.Dir '[Prod]'
[void][System.IO.Directory]::CreateDirectory($bracketDir)
$bracketInf = Join-Path $bracketDir 'synthesys.inf'
[System.IO.File]::Move($site.Inf, $bracketInf)
$site.Inf = $bracketInf
$err = Invoke-Runbook $site
Check 'Brackets in -InfPath: INF found and updated' ($null -eq $err -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($bracketInf)) $typicalAfter)) "$err"
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 19. UTF-16 LE with no BOM: refused, nothing written.
$in = (New-Object System.Text.UnicodeEncoding($false, $false)).GetBytes("[SynthesysSwitch]`r`nA=1`r`n")
$site = New-Site $in
$err = Invoke-Runbook $site
Check 'BOM-less UTF-16: fails' ($null -ne $err -and "$err" -like '*NUL bytes*') "$err"
Check 'BOM-less UTF-16: INF unchanged, no XML or TXT created' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $in) -and -not (Test-Path -LiteralPath $site.Xml) -and -not (Test-Path -LiteralPath $site.Txt))
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 20. Another step writes the INF after the runbook read it: the runbook stops and keeps that change.
#     A breakpoint action on the assignment of the new content stands in for the other step.
$site = New-Site $typical
$changed = ConvertTo-Bytes @('[SynthesysSwitch]', $CRLF, 'TalkdeskOAUTHClientSecret=!saved', $CRLF)
$infForAction = $site.Inf
$breakpoint = Set-PSBreakpoint -Script $scriptPath -Variable outputBytes -Mode Write -Action { [System.IO.File]::WriteAllBytes($infForAction, $changed) }
try { $err = Invoke-Runbook $site }
finally { Remove-PSBreakpoint -Breakpoint $breakpoint }
Check 'Concurrent change: fails' ($null -ne $err -and "$err" -like '*Another process changed the INF*') "$err"
Check 'Concurrent change: the other change is kept, no XML or TXT created' ((Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $changed) -and -not (Test-Path -LiteralPath $site.Xml) -and -not (Test-Path -LiteralPath $site.Txt))
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 21-24. -Confirm and -WhatIf, run in a child PowerShell of this edition. The child reads its prompt
#        answers from redirected input, one line per prompt, in step order: INF, XML, TXT.
function Invoke-Child {
    param($Site, [string[]]$Answers, [string]$Switch)
    $exe = (Get-Process -Id $PID).Path
    $output = $Answers | & $exe -NoProfile -File $scriptPath -InfPath $Site.Inf -PropertiesPath $Site.Props -OptionalPropertiesPath $Site.Optional $Switch 2>&1
    return [PSCustomObject]@{ ExitCode = $LASTEXITCODE; Output = @($output | ForEach-Object { "$_" }) }
}

$site = New-Site $typical
$r = Invoke-Child $site @('N', 'Y', 'Y') '-Confirm'
Check 'Confirm, INF declined: no XML or TXT created, INF unchanged' ($r.ExitCode -eq 0 -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typical) -and -not (Test-Path -LiteralPath $site.Xml) -and -not (Test-Path -LiteralPath $site.Txt)) "exit $($r.ExitCode): $($r.Output -join ' | ')"
Remove-Item -LiteralPath $site.Dir -Recurse -Force

$site = New-Site $typicalAfter
$r = Invoke-Child $site @('N', 'Y') '-Confirm'
Check 'Confirm, INF complete and XML declined: no TXT created' ($r.ExitCode -eq 0 -and -not (Test-Path -LiteralPath $site.Xml) -and -not (Test-Path -LiteralPath $site.Txt)) "exit $($r.ExitCode): $($r.Output -join ' | ')"
Remove-Item -LiteralPath $site.Dir -Recurse -Force

$site = New-Site $typical
$r = Invoke-Child $site @('Y', 'Y', 'Y') '-Confirm'
Check 'Confirm, all accepted: INF, XML and TXT all written' ($r.ExitCode -eq 0 -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $typicalAfter) -and (Test-Path -LiteralPath $site.Xml) -and (Test-Path -LiteralPath $site.Txt)) "exit $($r.ExitCode): $($r.Output -join ' | ')"
Remove-Item -LiteralPath $site.Dir -Recurse -Force

$site = New-Site $typical
$r = Invoke-Child $site @() '-WhatIf'
$previews = @($r.Output | Where-Object { $_ -like 'What if:*' })
Check 'WhatIf previews all three steps' ($r.ExitCode -eq 0 -and $previews.Count -eq 3) "previews: $($previews.Count): $($r.Output -join ' | ')"
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 25. Where a killed run would stop, the final file does not exist yet. A breakpoint action on the
#     assignment of the write stream (the file is open, nothing written) records what is on disk.
$site = New-Site $typicalAfter
$global:openSeen = New-Object System.Collections.ArrayList
$global:watchSite = $site
$breakpoint = Set-PSBreakpoint -Script $scriptPath -Variable stream -Mode Write -Action {
    [void]$global:openSeen.Add([PSCustomObject]@{ Xml = [System.IO.File]::Exists($global:watchSite.Xml); Txt = [System.IO.File]::Exists($global:watchSite.Txt) })
}
try { $err = Invoke-Runbook $site }
finally { Remove-PSBreakpoint -Breakpoint $breakpoint }
Check 'While a property file is being written, its final name does not exist yet' ($null -eq $err -and $global:openSeen.Count -eq 2 -and -not $global:openSeen[0].Xml -and -not $global:openSeen[1].Txt) "error: $err; seen: $(($global:openSeen | ForEach-Object { "xml=$($_.Xml) txt=$($_.Txt)" }) -join '; ')"
$others = @(Get-ChildItem -LiteralPath $site.Props, $site.Optional -Force | ForEach-Object Name)
Check 'After the write, only the final files are left' (($others -join '|') -eq 'TalkdeskBranded.xml|TalkdeskBranded.txt') "$($others -join ', ')"
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 26. A run killed while writing leaves only a .tmp file. A re-run creates both files in full.
$site = New-Site $typicalAfter
$leftover = Join-Path $site.Props '.TalkdeskBranded.xml.0123456789abcdef0123456789abcdef.tmp'
[System.IO.File]::WriteAllBytes($leftover, [byte[]]@())
$err = Invoke-Runbook $site
Check 'Re-run after a killed write: XML created in full' ($null -eq $err -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Xml)) $xmlBytes)) "$err"
Check 'Re-run after a killed write: TXT created' (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Txt)) (ConvertTo-Bytes @('TalkdeskBranded')))
Remove-Item -LiteralPath $site.Dir -Recurse -Force

# 27-28. Another step saves a secret inside Write-InfFileSafely: just before it reads the INF, and
#        after it stages the new content but before the first replace. Both are caught through
#        -ExpectedBytes: the saved secret is kept, and no property file is created.
foreach ($point in @(@{ Name = 'before Write-InfFileSafely reads the INF'; Variable = 'onWindows' }, @{ Name = 'after staging, before the first replace'; Variable = 'attempt' })) {
    $site = New-Site $typical
    $global:otherWrite = ConvertTo-Bytes @('[SynthesysSwitch]', $CRLF, 'TalkdeskOAUTHClientSecret=!saved', $CRLF, 'MaxRingTime=20', $CRLF)
    $global:waitPath = $site.Inf
    $breakpoint = Set-PSBreakpoint -Script $scriptPath -Variable $point.Variable -Mode Write -Action {
        if ($global:waitPath) { [System.IO.File]::WriteAllBytes($global:waitPath, $global:otherWrite); $global:waitPath = $null }
    }
    try { $err = Invoke-Runbook $site }
    finally { Remove-PSBreakpoint -Breakpoint $breakpoint; $global:waitPath = $null }
    $others = @(Get-ChildItem -LiteralPath $site.Dir -Force -Filter '.synthesys.inf.*')
    Check "Change saved $($point.Name): fails, keeps the change, creates no property file" ($null -ne $err -and "$err" -like '*Another process changed the INF*' -and (Test-SameBytes ([System.IO.File]::ReadAllBytes($site.Inf)) $global:otherWrite) -and -not (Test-Path -LiteralPath $site.Xml) -and -not (Test-Path -LiteralPath $site.Txt) -and $others.Count -eq 0) "error: $err; staging or backup left: $($others.Count)"
    Remove-Item -LiteralPath $site.Dir -Recurse -Force
}

Write-Host ""
Write-Host "$script:passes passed, $script:failures failed"
if ($script:failures -gt 0) { exit 1 }
exit 0
