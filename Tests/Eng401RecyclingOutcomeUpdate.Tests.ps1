<#
.SYNOPSIS
    Database tests for Scripts/Runbooks/Eng401RecyclingOutcomeUpdate.ps1 (ENG-401).

.DESCRIPTION
    Builds a throwaway database with the Campaign Manager recycling tables, seeds rulesets that
    cover each migration case, and runs the runbook in Preview and Apply under Windows
    PowerShell 5.1 (the edition the runbook step uses). Covers saved rulesets, Campaign Manager
    drafts and their Save and Discard SQL, disabled rulesets and the default ruleset 0, invalid
    XML, reruns, and catalogue rows that are missing, duplicated or spelt differently.

    Needs a SQL Server the current Windows user can create databases on. LocalDB is the default:

        powershell -NoProfile -File .\Tests\Eng401RecyclingOutcomeUpdate.Tests.ps1
        powershell -NoProfile -File .\Tests\Eng401RecyclingOutcomeUpdate.Tests.ps1 -Server 'localhost\SQLEXPRESS'

    The database is dropped afterwards. Exits 0 when every case passes, 1 otherwise. Pure ASCII.
#>
param(
    [string]$Server = '(localdb)\MSSQLLocalDB'
)

$ErrorActionPreference = 'Stop'

$runbook = Join-Path (Split-Path -Parent $PSScriptRoot) 'Scripts\Runbooks\Eng401RecyclingOutcomeUpdate.ps1'
$db = 'Eng401Test_' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$cs = "Server=$Server;Database=$db;Integrated Security=true"
$o = 'RingingStoppedByDialler'
$noChanges = '*No recycling ruleset or catalogue changes are needed.*'
$script:passes = 0
$script:failures = 0

function Invoke-Sql([string]$Sql, [string]$Database = $db) {
    $connection = [System.Data.SqlClient.SqlConnection]::new("Server=$Server;Database=$Database;Integrated Security=true")
    $connection.Open()
    try {
        $command = $connection.CreateCommand()
        $command.CommandText = $Sql
        $table = [System.Data.DataTable]::new()
        $table.Load($command.ExecuteReader())
        , $table
    }
    finally {
        $connection.Dispose()
    }
}

function Invoke-Runbook([string]$Mode, [string]$Scenario = 'Normal') {
    # Runs the runbook in its own Windows PowerShell 5.1 process; returns its output and exit code.
    $output = & powershell.exe -NoProfile -Command {
        param($RunbookPath, $TestMode, $TestConnection, $Scenario)
        $ErrorActionPreference = 'Stop'
        $fixturePath = 'Software\Eng401Test_' + [guid]::NewGuid().ToString('N')
        $userHive = [Microsoft.Win32.RegistryKey]::OpenBaseKey('CurrentUser', 'Registry64')
        $PSDefaultParameterValues['Open-RecyclingRegistryKey:Hive'] = 'CurrentUser'
        $PSDefaultParameterValues['Open-RecyclingRegistryKey:ParentPath'] = $fixturePath
        $manager = @{ Tick = 0; StoppedAt = 0 }
        $recordPrefix = 'NewRecyclingService,Recycling, tenant worker,x,x,'
        function Start-Sleep($Milliseconds) {
            $manager.Tick++
            $request = $fixturePanel.GetValue('Request')
            if ($null -ne $request) {
                $fixturePanel.DeleteValue('Request')
                Write-Host "Test service request $request"
                switch ($request) {
                    'Stop:id1' {
                        if ($Scenario -eq 'SlowStop') {
                            $fixtureServices.SetValue('id1', ($recordPrefix + 'Stopping'))
                            Microsoft.PowerShell.Utility\Start-Sleep -Seconds 31
                            return
                        }
                        $fixtureServices.SetValue('id1', ($recordPrefix + 'Stopped'))
                        $manager.StoppedAt = $manager.Tick
                    }
                    'Start:id1' {
                        if ($Scenario -eq 'Normal') { $fixtureServices.SetValue('id1', ($recordPrefix + 'Running')) }
                    }
                    default { throw "Unexpected service request $request" }
                }
            }
            if ($Scenario -eq 'QueuedStart' -and $manager.StoppedAt) {
                switch ($manager.Tick - $manager.StoppedAt) {
                    2 { $fixturePanel.SetValue('Request', 'Start:id1') }
                    # The manager takes the queued Start, then publishes status and TOD later.
                    3 { return }
                    4 { return }
                    5 { $fixtureServices.SetValue('id1', ($recordPrefix + 'Starting')) }
                    7 { $fixtureServices.SetValue('id1', ($recordPrefix + 'Running')) }
                }
            }
            $fixturePanel.SetValue('TOD', $manager.Tick)
        }
        try {
            $fixtureServices = $userHive.CreateSubKey("$fixturePath\ServicesManager")
            $fixturePanel = $userHive.CreateSubKey("$fixturePath\ControlPanel")
            $fixtureServices.SetValue('id1', ($recordPrefix + 'Running'))
            $fixtureServices.SetValue('id2', 'NewRecyclingServiceBackup,x,x,x,Running')
            $fixturePanel.SetValue('TOD', 0)
            & $RunbookPath -Mode $TestMode -ConnectionString $TestConnection *>&1 | ForEach-Object { "$_" }
        }
        catch {
            Write-Output $_.Exception.Message
            exit 1
        }
        finally {
            if ($fixtureServices) { $fixtureServices.Dispose() }
            if ($fixturePanel) { $fixturePanel.Dispose() }
            $userHive.DeleteSubKeyTree($fixturePath, $false)
            $userHive.Dispose()
        }
    } -Args $runbook, $Mode, $cs, $Scenario 2>&1
    [pscustomobject]@{ Text = ($output | ForEach-Object { "$_" }) -join "`n"; ExitCode = $LASTEXITCODE }
}

function Assert-True([string]$Name, [bool]$Condition) {
    if ($Condition) {
        $script:passes++
        Write-Host "PASS  $Name"
    }
    else {
        $script:failures++
        Write-Host "FAIL  $Name" -ForegroundColor Red
    }
}

function New-Condition([string]$Value, [bool]$Negative = $false, [string]$ExtraValues = '') {
    $type = if ($Negative) { 'LastOutcomeWasNot' } else { 'LastOutcomeWas' }
    $attribute = if ($Negative) { 'outcomeNot' } else { 'outcome' }
    "<Condition><Type>$type</Type><Is>true</Is><Attributes><Attribute><Name>$attribute</Name>" +
        "<ValueList><Value>$Value</Value>$ExtraValues</ValueList></Attribute></Attributes></Condition>"
}
function New-ParentCondition([string[]]$Children) {
    "<Condition><Type>NumberOfAttempts</Type><Is>true</Is><Attributes /><Children>$($Children -join '')</Children></Condition>"
}
function Get-OutcomeCount([string]$Xml) { [regex]::Matches($Xml, [regex]::Escape($o)).Count }
function New-Ruleset([string[]]$Conditions) { '<Ruleset><Rules>' + ($Conditions -join '') + '</Rules></Ruleset>' }
function ConvertTo-SqlText([string]$Text) { $Text.Replace("'", "''") }

function Get-SavedXml($Id) { (Invoke-Sql "SELECT [XML] FROM dbo.Phoenix_RuleSet WHERE RulesetID = $Id").Rows[0].XML }
function Get-TopHistory($Id) {
    (Invoke-Sql "SELECT TOP 1 * FROM dbo.Phoenix_RuleSet_History WHERE RulesetID = $Id ORDER BY VersionNumber DESC").Rows[0]
}
function Get-TopSavedHistory($Id) {
    (Invoke-Sql ("SELECT TOP 1 * FROM dbo.Phoenix_RuleSet_History WHERE RulesetID = $Id AND PendingVersion IS NULL " +
        "ORDER BY VersionNumber DESC")).Rows[0]
}
function Get-HistoryCount($Id) { (Invoke-Sql "SELECT COUNT(*) AS N FROM dbo.Phoenix_RuleSet_History WHERE RulesetID = $Id").Rows[0].N }

try {
    Invoke-Sql "CREATE DATABASE [$db];" 'master' | Out-Null
}
catch {
    Write-Host "Cannot create a test database on $Server; pass -Server for another SQL Server. $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

try {
    # Table definitions follow Campaign Manager's TableCreator.
    Invoke-Sql @'
CREATE TABLE dbo.Phoenix_RuleSet (RulesetID int IDENTITY(1,1) PRIMARY KEY NOT NULL, [Name] nvarchar(150) NOT NULL,
    [XML] nvarchar(max) NOT NULL, Disabled int NOT NULL);
CREATE TABLE dbo.Phoenix_RuleSet_History (RulesetID int NOT NULL, VersionNumber int NOT NULL, [Name] nvarchar(150) NOT NULL,
    [XML] nvarchar(max) NOT NULL, VersionComment nvarchar(250) NOT NULL, [DateTime] datetime NOT NULL,
    Username nvarchar(200) NOT NULL, PendingVersion int NULL,
    CONSTRAINT PK_Phoenix_RuleSet_History PRIMARY KEY CLUSTERED (RulesetID, VersionNumber));
CREATE TABLE dbo.Phoenix_RecyclingResults (Result nvarchar(128) NOT NULL);
INSERT dbo.Phoenix_RecyclingResults VALUES (N'No Answer');
CREATE TABLE dbo.Accounts (AccountId int, Additional ntext NULL);
CREATE TABLE dbo.Phoenix_Campaign (Campaign_ID int, Additional ntext NULL);
CREATE TABLE dbo.Phoenix_OBCampaigns (ID int, Additional ntext NULL);
INSERT dbo.Phoenix_OBCampaigns VALUES (1, N'<Additional><Attribute RulesetID="1" /></Additional>');
INSERT dbo.Phoenix_OBCampaigns VALUES (2, N'<Additional><Attribute RulesetID="99" /></Additional>');
'@ | Out-Null

    $noAnswer = New-Condition 'No Answer'
    $busy = New-Condition 'Busy'
    $userEdit = New-Condition 'Busy' $false '<Value>Answer Machine</Value>'
    $negative = New-Condition 'No Answer' $true
    # No Answer one level down, a was-not No Answer two levels down, and an unrelated Busy condition.
    $nested = New-ParentCondition @($noAnswer, $busy, (New-ParentCondition @(, $negative)))
    # History rows are @(xml, pending version or $null, name), oldest first.
    $seed = @(
        @{ Id = 0; Disabled = 1; Saved = (New-Ruleset $noAnswer); History = @(, @((New-Ruleset $noAnswer), $null, '')) }
        @{ Id = 1; Disabled = 0; Saved = (New-Ruleset $noAnswer); History = @(, @((New-Ruleset $noAnswer), $null, '')) }
        @{ Id = 2; Disabled = 0; Saved = (New-Ruleset $noAnswer)
            History = @(@((New-Ruleset $noAnswer), $null, ''), @((New-Ruleset $noAnswer, $userEdit), 1, 'Renamed')) }
        @{ Id = 3; Disabled = 0; Saved = (New-Ruleset $busy)
            History = @(@((New-Ruleset $busy), $null, ''), @((New-Ruleset $busy, $noAnswer), 1, '')) }
        @{ Id = 4; Disabled = 0; Saved = (New-Ruleset $noAnswer)
            History = @(@((New-Ruleset $noAnswer), $null, ''), @((New-Ruleset $busy), 1, '')) }
        @{ Id = 5; Disabled = 0; Saved = '<Ruleset />'; History = @(, @((New-Ruleset $noAnswer), 1, '')) }
        @{ Id = 6; Disabled = 1; Saved = (New-Ruleset $noAnswer); History = @(, @((New-Ruleset $noAnswer), $null, '')) }
        @{ Id = 7; Disabled = 0; Saved = '<Ruleset><Rules>'; History = @(, @('<Ruleset><Rules>', $null, '')) }
        @{ Id = 8; Disabled = 0; Saved = (New-Ruleset $noAnswer)
            History = @(@((New-Ruleset $noAnswer), $null, ''), @('<broken', 1, '')) }
        @{ Id = 9; Disabled = 0; Saved = (New-Ruleset $negative); History = @(, @((New-Ruleset $negative), $null, '')) }
        @{ Id = 10; Disabled = 0; Saved = (New-Ruleset $nested)
            History = @(@((New-Ruleset $nested), $null, ''), @((New-Ruleset $nested, $userEdit), 1, '')) }
    )
    $sql = "SET IDENTITY_INSERT dbo.Phoenix_RuleSet ON;`n"
    foreach ($ruleset in $seed) {
        $sql += "INSERT dbo.Phoenix_RuleSet (RulesetID, [Name], [XML], Disabled) VALUES " +
            "($($ruleset.Id), N'', N'$(ConvertTo-SqlText $ruleset.Saved)', $($ruleset.Disabled));`n"
        $version = 0
        foreach ($history in $ruleset.History) {
            $version++
            $pending = if ($null -eq $history[1]) { 'NULL' } else { $history[1] }
            $sql += "INSERT dbo.Phoenix_RuleSet_History VALUES ($($ruleset.Id), $version, N'$(ConvertTo-SqlText $history[2])', " +
                "N'$(ConvertTo-SqlText $history[0])', N'seed', SYSDATETIME(), N'seed', $pending);`n"
        }
    }
    $sql += 'SET IDENTITY_INSERT dbo.Phoenix_RuleSet OFF;'
    Invoke-Sql $sql | Out-Null

    Write-Host '== Preview writes nothing'
    $historyBefore = (Invoke-Sql 'SELECT COUNT(*) AS N FROM dbo.Phoenix_RuleSet_History').Rows[0].N
    $preview = Invoke-Runbook Preview
    Assert-True 'Preview exits successfully' ($preview.ExitCode -eq 0)
    Assert-True 'Preview leaves Recycling running' ($preview.Text -notlike '*Test service request*')
    Assert-True 'Preview warns about invalid saved XML on ruleset 7' ($preview.Text -like '*Skipping ruleset 7*')
    Assert-True 'Preview warns about the missing assigned ruleset 99' ($preview.Text -like '*Assigned ruleset 99 is missing*')
    Assert-True 'Preview adds no history rows' ((Invoke-Sql 'SELECT COUNT(*) AS N FROM dbo.Phoenix_RuleSet_History').Rows[0].N -eq $historyBefore)
    Assert-True 'Preview leaves ruleset 1 unchanged' ((Get-SavedXml 1) -notlike "*$o*")

    Write-Host '== Apply'
    $apply = Invoke-Runbook Apply
    Assert-True 'Apply exits successfully' ($apply.ExitCode -eq 0)
    Assert-True 'Apply stops then starts Recycling after writing' (
        $apply.Text -like '*Catalogue rows inserted:*Test service request Stop:id1*Test service request Start:id1*NewRecyclingService is Running.*')
    # The assignment scan runs only in the first, untransacted pass, so the warning appears once.
    Assert-True 'Apply warns once about the missing assigned ruleset 99' (
        [regex]::Matches($apply.Text, 'Assigned ruleset 99 is missing').Count -eq 1)
    Assert-True '0 disabled default: saved ruleset updated' ((Get-SavedXml 0) -like "*$o*")
    Assert-True '0 disabled default: top history row is a saved version with the outcome' (
        (Get-TopHistory 0).XML -like "*$o*" -and (Get-TopHistory 0).PendingVersion -is [DBNull])
    Assert-True '1 no draft: saved updated with one new saved history row' (
        (Get-SavedXml 1) -like "*$o*" -and (Get-HistoryCount 1) -eq 2 -and (Get-TopHistory 1).PendingVersion -is [DBNull])
    Assert-True '2 saved and draft: saved updated without the draft edit' (
        (Get-SavedXml 2) -like "*$o*" -and (Get-SavedXml 2) -notlike '*Answer Machine*')
    Assert-True '2 saved and draft: top row is the pending draft with the outcome, the edit and the draft name' (
        (Get-TopHistory 2).PendingVersion -isnot [DBNull] -and (Get-TopHistory 2).XML -like "*$o*" -and
        (Get-TopHistory 2).XML -like '*Answer Machine*' -and (Get-TopHistory 2).Name -eq 'Renamed')
    Assert-True '2 saved and draft: saved row sits below the draft and matches Phoenix_RuleSet' (
        (Get-TopSavedHistory 2).XML -eq (Get-SavedXml 2) -and (Get-TopSavedHistory 2).VersionNumber -eq 3 -and
        (Get-TopHistory 2).VersionNumber -eq 4)
    Assert-True '2 saved and draft: new draft PendingVersion is the old maximum plus one' ((Get-TopHistory 2).PendingVersion -eq 2)
    Assert-True '3 draft only: saved ruleset untouched' ((Get-SavedXml 3) -notlike "*$o*")
    Assert-True '3 draft only: one pending draft row added with the outcome' (
        (Get-TopHistory 3).XML -like "*$o*" -and (Get-TopHistory 3).PendingVersion -isnot [DBNull] -and (Get-HistoryCount 3) -eq 3)
    Assert-True '4 saved only: saved ruleset updated' ((Get-SavedXml 4) -like "*$o*")
    Assert-True '4 saved only: draft copied back on top unchanged' (
        (Get-TopHistory 4).PendingVersion -isnot [DBNull] -and (Get-TopHistory 4).XML -eq (New-Ruleset $busy) -and
        (Get-HistoryCount 4) -eq 4)
    Assert-True '5 never published: saved stays empty, draft gets the outcome' (
        (Get-SavedXml 5) -eq '<Ruleset />' -and (Get-TopHistory 5).XML -like "*$o*" -and (Get-HistoryCount 5) -eq 2)
    Assert-True '6 disabled, not default: untouched' ((Get-SavedXml 6) -notlike "*$o*" -and (Get-HistoryCount 6) -eq 1)
    Assert-True '7 invalid saved XML: untouched' ((Get-HistoryCount 7) -eq 1)
    Assert-True '8 invalid draft XML: saved updated, broken draft copied back on top' (
        (Get-SavedXml 8) -like "*$o*" -and (Get-TopHistory 8).XML -eq '<broken' -and (Get-TopHistory 8).PendingVersion -isnot [DBNull])
    Assert-True '9 was-not condition: saved updated' ((Get-SavedXml 9) -like "*$o*")
    Assert-True '10 nested: both nested No Answer conditions in the saved ruleset get the outcome, Busy does not' (
        (Get-OutcomeCount (Get-SavedXml 10)) -eq 2)
    Assert-True '10 nested: both nested No Answer conditions in the draft get the outcome, and the draft edit is kept' (
        (Get-TopHistory 10).PendingVersion -isnot [DBNull] -and (Get-OutcomeCount (Get-TopHistory 10).XML) -eq 2 -and
        (Get-TopHistory 10).XML -like '*Answer Machine*')
    Assert-True 'Catalogue row inserted once' ((Invoke-Sql ("SELECT COUNT(*) AS N FROM dbo.Phoenix_RecyclingResults " +
        "WHERE Result COLLATE Latin1_General_100_BIN2 = N'$o'")).Rows[0].N -eq 1)
    Assert-True 'Three backup tables created' ((Invoke-Sql ("SELECT COUNT(*) AS N FROM sys.tables " +
        "WHERE name LIKE 'Phoenix[_]%[_]Backup[_]%'")).Rows[0].N -eq 3)

    Write-Host '== Rerun'
    $historyBefore = (Invoke-Sql 'SELECT COUNT(*) AS N FROM dbo.Phoenix_RuleSet_History').Rows[0].N
    $rerun = Invoke-Runbook Apply
    Assert-True 'Rerun reports no changes' ($rerun.Text -like $noChanges)
    Assert-True 'Rerun retries the restart' ($rerun.Text -like '*Test service request Stop:id1*Test service request Start:id1*')
    $queued = Invoke-Runbook Apply QueuedStart
    Assert-True 'An earlier queued Start reaches Running without a second Start' (
        $queued.ExitCode -eq 0 -and $queued.Text -like '*Test service request Start:id1*NewRecyclingService is Running.*' -and
        $queued.Text -notlike '*Requested Start for NewRecyclingService*' -and
        [regex]::Matches($queued.Text, 'Test service request Start:id1').Count -eq 1)
    $slowStop = Invoke-Runbook Apply SlowStop
    Assert-True 'A slow shutdown fails Apply and hands the restart to the operator' (
        $slowStop.ExitCode -ne 0 -and $slowStop.Text -like '*Test service request Stop:id1*' -and
        $slowStop.Text -like "*Timed out waiting for 'NewRecyclingService' to reach 'Stopped'*" -and
        $slowStop.Text -like '*If Stopped, start it manually. Confirm Running*' -and
        $slowStop.Text -notlike '*Requested Start for NewRecyclingService*')
    Assert-True 'Rerun adds no history rows' ((Invoke-Sql 'SELECT COUNT(*) AS N FROM dbo.Phoenix_RuleSet_History').Rows[0].N -eq $historyBefore)
    $preview = Invoke-Runbook Preview
    Assert-True 'Preview after migration lists no rulesets and reports no changes' (
        $preview.Text -notlike '*Ruleset: *' -and $preview.Text -like $noChanges)

    Write-Host '== Campaign Manager Discard on 2, Save on 3 and 4'
    # UndoRulesetChanges deletes the pending rows.
    Invoke-Sql 'DELETE FROM dbo.Phoenix_RuleSet_History WHERE RulesetID = 2 AND PendingVersion IS NOT NULL' | Out-Null
    Assert-True 'Discard 2: top history row equals Phoenix_RuleSet and has the outcome' (
        (Get-TopHistory 2).XML -eq (Get-SavedXml 2) -and (Get-SavedXml 2) -like "*$o*")
    foreach ($id in 3, 4) {
        # SaveRuleset: LoadRulesetFromHistory (top row), WriteToDatabase, ClearRulesetHistoryPendingVersions.
        Invoke-Sql @"
UPDATE r SET [Name] = t.[Name], [XML] = t.[XML] FROM dbo.Phoenix_RuleSet r
CROSS APPLY (SELECT TOP 1 [Name], [XML] FROM dbo.Phoenix_RuleSet_History h WHERE h.RulesetID = r.RulesetID ORDER BY VersionNumber DESC) t
WHERE r.RulesetID = $id;
UPDATE dbo.Phoenix_RuleSet_History SET VersionComment = N'save', PendingVersion = NULL WHERE RulesetID = $id AND PendingVersion IS NOT NULL;
"@ | Out-Null
    }
    Assert-True 'Save 3: published draft has the outcome' ((Get-SavedXml 3) -like "*$o*")
    Assert-True 'Save 4: published draft is the user draft' ((Get-SavedXml 4) -eq (New-Ruleset $busy))
    Assert-True 'Rerun after Save and Discard reports no changes' ((Invoke-Runbook Apply).Text -like $noChanges)

    Write-Host '== Catalogue rows'
    $scenarios = @(
        @{ Name = 'different capitals only'; Rows = @('ringingstoppedbydialler'); Warn = "*spells the outcome 'ringingstoppedbydialler'*"; Needed = $false; After = 1 }
        @{ Name = 'trailing space only'; Rows = @("$o "); Warn = "*spells the outcome '$o '*"; Needed = $false; After = 1 }
        @{ Name = 'leading space only'; Rows = @(" $o"); Warn = "*spells the outcome ' $o'*"; Needed = $false; After = 1 }
        @{ Name = 'correct and trailing space'; Rows = @($o, "$o "); Warn = '*has multiple entries*'; Needed = $false; After = 2 }
        @{ Name = 'correct and different capitals'; Rows = @($o, 'RINGINGSTOPPEDBYDIALLER'); Warn = '*has multiple entries*'; Needed = $false; After = 2 }
        @{ Name = 'exact duplicate'; Rows = @($o, $o); Warn = '*has multiple entries*'; Needed = $false; After = 2 }
        @{ Name = 'correct only'; Rows = @($o); Warn = $null; Needed = $false; After = 1 }
        @{ Name = 'missing'; Rows = @(); Warn = $null; Needed = $true; After = 1 }
        @{ Name = 'similar but different value'; Rows = @("${o}X"); Warn = $null; Needed = $true; After = 2 }
    )
    foreach ($scenario in $scenarios) {
        $inserts = ($scenario.Rows | ForEach-Object { "INSERT dbo.Phoenix_RecyclingResults VALUES (N'$(ConvertTo-SqlText $_)');" }) -join ' '
        Invoke-Sql "DELETE dbo.Phoenix_RecyclingResults WHERE Result <> N'No Answer'; $inserts" | Out-Null
        $preview = Invoke-Runbook Preview
        $warningOk = if ($scenario.Warn) { $preview.Text -like $scenario.Warn } else { $preview.Text -notlike '*Phoenix_RecyclingResults*' }
        Assert-True "$($scenario.Name): Preview warns as expected" $warningOk
        Assert-True "$($scenario.Name): CatalogueRowNeeded is $($scenario.Needed)" (
            $preview.Text -like "*`"CatalogueRowNeeded`":$($scenario.Needed.ToString().ToLower())*")
        Invoke-Runbook Apply | Out-Null
        $rows = (Invoke-Sql "SELECT COUNT(*) AS N FROM dbo.Phoenix_RecyclingResults WHERE Result <> N'No Answer'").Rows[0].N
        Assert-True "$($scenario.Name): $($scenario.After) outcome row(s) after Apply" ($rows -eq $scenario.After)
        Assert-True "$($scenario.Name): rerun reports no changes" ((Invoke-Runbook Apply).Text -like $noChanges)
    }

    Write-Host '== Different capitals with a ruleset to migrate'
    Invoke-Sql ("DELETE dbo.Phoenix_RecyclingResults WHERE Result <> N'No Answer'; " +
        "INSERT dbo.Phoenix_RecyclingResults VALUES (N'ringingstoppedbydialler'); " +
        "UPDATE dbo.Phoenix_RuleSet SET [XML] = N'$(ConvertTo-SqlText (New-Ruleset $noAnswer))' WHERE RulesetID = 1;") | Out-Null
    $apply = Invoke-Runbook Apply
    Assert-True 'Apply still migrates the ruleset and adds no catalogue row' (
        $apply.ExitCode -eq 0 -and (Get-SavedXml 1) -like "*$o*" -and
        (Invoke-Sql "SELECT COUNT(*) AS N FROM dbo.Phoenix_RecyclingResults WHERE Result <> N'No Answer'").Rows[0].N -eq 1)
}
finally {
    Invoke-Sql "IF DB_ID('$db') IS NOT NULL BEGIN ALTER DATABASE [$db] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$db]; END" 'master' | Out-Null
}

Write-Host ''
Write-Host "$script:passes passed, $script:failures failed"
if ($script:failures -gt 0) { exit 1 }
exit 0
