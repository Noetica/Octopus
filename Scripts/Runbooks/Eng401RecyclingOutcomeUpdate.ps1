#Requires -Version 5.1

<#
.SYNOPSIS
Applies the ENG-401 recycling outcome update to this tenant's database.

.DESCRIPTION
Run this standalone script on the tenant VM in an Octopus runbook Run a Script step.
Apply is the default. It uses the VM's Synthesys registry connection and backs up all three
affected tables before writing. Pass -Mode Preview, or set the Octopus variable ENG401.Mode
to Preview, to report what would change without writing. Campaign Manager drafts are carried
forward with the outcome added where they have No Answer, so Save and Discard both keep it.
Invalid XML is reported as a warning and skipped; nothing stops Apply. A catalogue row that
differs from the outcome only in capitals or surrounding spaces, or a duplicate row, is also
reported and no row is added, since Campaign Manager shows and saves the stored values.

Cutover:
1. Pause ruleset editing in Campaign Manager and wait for any save in progress to finish.
   An editor or save that read a ruleset before Apply can write it back without the outcome.
2. Run Apply on its own. The Control Program has one shared request slot for all services
   on the VM. Let any earlier service command finish before starting Apply. Until Apply
   exits, operators leave the Core Services Control Panel idle and other runbooks and
   deployments that issue service commands wait. Use this same sequence for each retry.
   After the database update, Apply stops and starts the local NewRecyclingService.
   An Apply with no pending changes also restarts it, so a restart can be retried.
   The operator running Apply checks the service in Synthesys Services Manager. If the
   automatic restart fails, monitor any pending request and let Starting or Stopping finish.
   If the service settles at Stopped, start it manually. Confirm Running before resuming campaigns.
3. While editing is paused, run Preview. If it lists a ruleset or needs a catalogue row,
   run Apply and repeat Preview before continuing. Resolve any cutover warnings.
4. Once the runbook and any manual recovery are complete, deploy the new projects.
   Their deployments perform their own service stops and starts.
5. Reload the migrated rulesets on any other receiving Recycling instances. Verify the
   ruleset IDs in each instance's load log before resuming the affected campaigns.
6. Have users reopen Campaign Manager before editing rulesets again.

.EXAMPLE
.\Eng401RecyclingOutcomeUpdate.ps1

.EXAMPLE
.\Eng401RecyclingOutcomeUpdate.ps1 -Mode Preview
#>
[CmdletBinding()]
param(
    [ValidateSet('Preview', 'Apply')]
    [string]$Mode = 'Apply',

    [ValidateNotNullOrEmpty()]
    [string]$ConnectionString
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Xml.Linq

function Open-RecyclingRegistryKey {
    [CmdletBinding()]
    param(
        [string]$KeyName,
        [switch]$Writable,
        [Microsoft.Win32.RegistryHive]$Hive = 'LocalMachine',
        [string]$ParentPath = 'SOFTWARE\Noetica\Synthesys\Services'
    )
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($Hive, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $key = $base.OpenSubKey("$ParentPath\$KeyName", $Writable.IsPresent)
        if ($null -eq $key) { throw "Missing Synthesys registry key '$ParentPath\$KeyName'." }
        return $key
    }
    finally { $base.Dispose() }
}

function Invoke-RecyclingRestart($servicesKey, $controlKey) {
    $name = 'NewRecyclingService'
    $serviceIds = @(foreach ($id in $servicesKey.GetValueNames()) {
        $record = $servicesKey.GetValue($id)
        if ($record -is [string]) {
            $fields = $record.Split(',')
            if ($fields.Count -ge 5 -and $fields[0].Trim() -eq $name) { $id }
        }
    })
    if ($serviceIds.Count -ne 1) {
        throw "Expected one local Synthesys service named '$name'. Found $($serviceIds.Count)."
    }

    $serviceId = $serviceIds[0]
    foreach ($operation in 'Stop', 'Start') {
        $desired = if ($operation -eq 'Stop') { 'Stopped' } else { 'Running' }
        $transition = if ($operation -eq 'Stop') { 'Stopping' } else { 'Starting' }
        $timer = [System.Diagnostics.Stopwatch]::StartNew()
        $requested = $false
        $idleHeartbeat = $null
        while ($true) {
            if ($timer.Elapsed.TotalSeconds -ge 30) {
                throw "Timed out waiting for '$name' to reach '$desired'. Check its status and the Control Program heartbeat."
            }
            Start-Sleep -Milliseconds 250
            # Request is cleared before the manager acts. A new TOD after an empty slot
            # means a processing cycle has finished and the service status can be read.
            if ($null -ne $controlKey.GetValue('Request')) {
                $idleHeartbeat = $null
                continue
            }
            $heartbeat = $controlKey.GetValue('TOD')
            if ($null -eq $heartbeat) { throw "Missing Control Program heartbeat (TOD) while waiting for $name to reach $desired." }
            if ($null -eq $idleHeartbeat) { $idleHeartbeat = $heartbeat }
            if ($heartbeat -eq $idleHeartbeat) { continue }

            $record = $servicesKey.GetValue($serviceId)
            $status = $record.Split(',')[-1].Trim()
            if ($null -ne $controlKey.GetValue('Request')) {
                $idleHeartbeat = $null
                continue
            }
            if ($status -eq $desired) {
                Write-Host "$name is $desired."
                break
            }
            if (!$requested -and $status -ne $transition) {
                $request = '{0}:{1}' -f $operation, $serviceId
                $controlKey.SetValue('Request', $request, [Microsoft.Win32.RegistryValueKind]::String)
                $timer.Restart()
                Write-Host "Requested $operation for $name."
                $requested = $true
            }
            $idleHeartbeat = $null
        }
    }
}

function Invoke-TenantSql($Connection, $Transaction, [string]$Sql, [hashtable]$Parameters = @{}) {
    $command = $Connection.CreateCommand()
    try {
        $command.Transaction = $Transaction
        $command.CommandText = $Sql
        $command.CommandTimeout = 120
        foreach ($parameter in $Parameters.GetEnumerator()) {
            $binding = if ($parameter.Value -is [int]) {
                $command.Parameters.Add($parameter.Key, [System.Data.SqlDbType]::Int)
            }
            else {
                $command.Parameters.Add($parameter.Key, [System.Data.SqlDbType]::NVarChar, -1)
            }
            $binding.Value = if ($null -eq $parameter.Value) { [DBNull]::Value } else { $parameter.Value }
        }

        $reader = $command.ExecuteReader()
        try {
            while ($reader.Read()) {
                $row = [ordered]@{}
                for ($i = 0; $i -lt $reader.FieldCount; $i++) {
                    $row[$reader.GetName($i)] = if (!$reader.IsDBNull($i)) { $reader.GetValue($i) } else { $null }
                }
                [pscustomobject]$row
            }
        }
        finally {
            $reader.Dispose()
        }
    }
    finally {
        $command.Dispose()
    }
}

function Get-AssignedRulesetIds($Connection, $Transaction) {
    $assignments = Invoke-TenantSql $Connection $Transaction @'
SELECT 'Workspace' AS Scope, AccountId AS Id, CONVERT(nvarchar(max), Additional) AS Additional FROM dbo.Accounts
UNION ALL
SELECT 'Campaign', Campaign_ID, CONVERT(nvarchar(max), Additional) FROM dbo.Phoenix_Campaign
UNION ALL
SELECT 'List', ID, CONVERT(nvarchar(max), Additional) FROM dbo.Phoenix_OBCampaigns;
'@
    $counts = [ordered]@{ Workspace = 0; Campaign = 0; List = 0 }
    $ids = [System.Collections.Generic.HashSet[int]]::new()
    $invalid = 0
    foreach ($assignment in $assignments) {
        $counts[$assignment.Scope]++
        if ([string]::IsNullOrEmpty($assignment.Additional)) {
            continue
        }

        try {
            $document = [System.Xml.Linq.XDocument]::Parse($assignment.Additional)
            # This follows AdditionalProperties, which reads the first attribute of each Attribute element.
            $properties = @($document.Descendants('Attribute') | ForEach-Object { $_.FirstAttribute } |
                Where-Object { $_ -and $_.Name.ToString() -ceq 'RulesetID' })
            $id = 0
            if ($properties.Count -gt 1 -or ($properties.Count -eq 1 -and $properties[0].Value -ne '' -and
                ![int]::TryParse($properties[0].Value, [ref]$id))) {
                throw 'Invalid RulesetID.'
            }
            if ($properties.Count -eq 1 -and $properties[0].Value -ne '') {
                [void]$ids.Add($id)
            }
        }
        catch {
            Write-Warning "Invalid recycling assignment on $($assignment.Scope) $($assignment.Id)."
            $invalid++
        }
    }

    return @{ Ids = $ids; Counts = $counts; Invalid = $invalid }
}

function Add-OutcomeToRuleset([string]$OriginalXml, [string]$Outcome) {
    $document = [System.Xml.Linq.XDocument]::Parse($OriginalXml, [System.Xml.Linq.LoadOptions]::PreserveWhitespace)
    $ruleset = $document.Descendants('Ruleset') | Select-Object -First 1
    if ($null -eq $ruleset) {
        throw 'Missing Ruleset element.'
    }

    $matching = 0
    $changed = 0
    $pending = [System.Collections.Generic.Stack[System.Xml.Linq.XElement]]::new()
    $rules = $ruleset.Element('Rules')
    if ($null -ne $rules) {
        foreach ($condition in $rules.Elements('Condition')) { $pending.Push($condition) }
    }
    while ($pending.Count -gt 0) {
        $condition = $pending.Pop()
        $children = $condition.Element('Children')
        if ($null -ne $children) {
            foreach ($child in $children.Elements('Condition')) { $pending.Push($child) }
        }
        $type = $condition.Element('Type').Value
        if ($type -cnotin @('LastOutcomeWas', 'LastOutcomeWasNot')) {
            continue
        }
        $positive = [bool]::Parse($condition.Element('Is').Value) -and $type -ceq 'LastOutcomeWas'
        $attributeName = if ($positive) { 'outcome' } else { 'outcomeNot' }

        $attributes = $condition.Element('Attributes')
        if ($null -eq $attributes) { continue }
        foreach ($attribute in $attributes.Elements('Attribute')) {
            if ($attribute.Element('Name').Value -cne $attributeName) { continue }
            $values = $attribute.Element('ValueList')
            if ($null -eq $values) { continue }
            $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($value in $values.Elements('Value')) { [void]$names.Add($value.Value) }
            if ($names.Contains('No Answer')) {
                $matching++
                if (!$names.Contains($Outcome)) {
                    $values.Add([System.Xml.Linq.XElement]::new('Value', $Outcome))
                    $changed++
                }
            }
            break
        }
    }

    return @{
        Matching = $matching
        Changed = $changed
        Xml = $(if ($changed -gt 0) { $document.ToString([System.Xml.Linq.SaveOptions]::DisableFormatting) })
    }
}

function Get-OutcomeUpdatePlan($Connection, $Transaction, [string]$Outcome) {
    # The assignment scan only feeds warnings and the scan line, which the first, untransacted pass
    # reports. Skipping it inside the transaction keeps Accounts, Phoenix_Campaign and
    # Phoenix_OBCampaigns out of the serializable locks, which busy writers such as List Filter
    # would otherwise wait on until commit.
    $assignments = if ($null -eq $Transaction) {
        Get-AssignedRulesetIds $Connection $Transaction
    }
    else {
        @{ Ids = [System.Collections.Generic.HashSet[int]]::new(); Counts = $null; Invalid = 0 }
    }
    # Campaign Manager edits, saves and discards from the highest history version, so with a
    # pending draft that row is the working copy.
    $rulesets = Invoke-TenantSql $Connection $Transaction @'
SELECT r.RulesetID, r.Name, r.Disabled, r.[XML],
       CONVERT(bit, CASE WHEN EXISTS (
           SELECT 1 FROM dbo.Phoenix_RuleSet_History h WHERE h.RulesetID = r.RulesetID AND h.PendingVersion IS NOT NULL
       ) THEN 1 ELSE 0 END) AS HasDraft,
       latest.[Name] AS DraftName, latest.[XML] AS DraftXml
FROM dbo.Phoenix_RuleSet r
OUTER APPLY (
    SELECT TOP (1) h.[Name], h.[XML] FROM dbo.Phoenix_RuleSet_History h
    WHERE h.RulesetID = r.RulesetID ORDER BY h.VersionNumber DESC
) latest
ORDER BY r.RulesetID;
'@
    $plannedEdits = [System.Collections.Generic.List[object]]::new()
    $skipped = $assignments.Invalid
    foreach ($ruleset in $rulesets) {
        # Recycling loads every enabled ruleset, so an unassigned one goes live as soon as a list points to it.
        [void]$assignments.Ids.Remove($ruleset.RulesetID)
        # The default ruleset 0 is migrated even when disabled: Campaign Manager copies it into new lists.
        if ($ruleset.Disabled -ne 0 -and $ruleset.RulesetID -ne 0) { continue }
        try {
            $saved = Add-OutcomeToRuleset $ruleset.XML $Outcome
        }
        catch {
            Write-Warning "Skipping ruleset $($ruleset.RulesetID): its saved XML is invalid."
            $skipped++
            continue
        }

        $hasDraft = [bool]$ruleset.HasDraft -and $null -ne $ruleset.DraftXml
        $draft = @{ Matching = 0; Changed = 0; Xml = $null }
        if ($hasDraft) {
            try {
                $draft = Add-OutcomeToRuleset $ruleset.DraftXml $Outcome
            }
            catch {
                Write-Warning "Ruleset $($ruleset.RulesetID) has a draft with invalid XML; the draft is kept unchanged."
                $skipped++
            }
        }
        if ($saved.Matching -eq 0 -and $draft.Matching -eq 0) { continue }

        # A new saved version would sit above the draft, so the draft is copied back on top
        # (with the outcome added where it has No Answer) for the next Save or Discard.
        $draftXml = $null
        if ($hasDraft -and ($saved.Changed -gt 0 -or $draft.Changed -gt 0)) {
            $draftXml = $(if ($draft.Changed -gt 0) { $draft.Xml } else { [string]$ruleset.DraftXml })
        }
        $plannedEdits.Add([pscustomobject]@{
            Id = $ruleset.RulesetID
            Name = $ruleset.Name
            Matching = $saved.Matching
            Changed = $saved.Changed
            Xml = $saved.Xml
            HasDraft = $hasDraft
            DraftMatching = $draft.Matching
            DraftChanged = $draft.Changed
            DraftName = $(if ($hasDraft) { [string]$ruleset.DraftName })
            DraftXml = $draftXml
        })
    }
    foreach ($id in $assignments.Ids) { Write-Warning "Assigned ruleset $id is missing." }

    # Campaign Manager lists and saves every row as stored, so rows that differ only in capitals
    # or surrounding spaces count as conflicts, even when the canonical spelling is present.
    $registered = @(Invoke-TenantSql $Connection $Transaction @'
SELECT CONVERT(nvarchar(128), Result) AS Result
FROM dbo.Phoenix_RecyclingResults
WHERE LTRIM(RTRIM(CONVERT(nvarchar(128), Result))) COLLATE Latin1_General_100_CI_AS = @Outcome;
'@ @{ '@Outcome' = $Outcome })
    if ($registered.Count -gt 1) {
        Write-Warning ("Phoenix_RecyclingResults has multiple entries for '$Outcome': $($registered.Result -join ', '). " +
            "Campaign Manager shows each entry. Keep one canonical '$Outcome' entry before cutover; no row is added.")
    }
    elseif ($registered.Count -eq 1 -and [string]$registered[0].Result -cne $Outcome) {
        Write-Warning ("Phoenix_RecyclingResults spells the outcome '$($registered[0].Result)'; Campaign Manager " +
            "will show and save that spelling. Correct it to '$Outcome' before cutover; no row is added.")
    }
    return @{
        Counts = $assignments.Counts
        Edits = $plannedEdits
        Skipped = $skipped
        NeedsCatalogueRow = $registered.Count -eq 0
    }
}

function Backup-RecyclingTables($Connection, $Transaction) {
    $suffix = [DateTime]::UtcNow.ToString('yyyyMMdd_HHmmssfff') + '_' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $copies = foreach ($table in 'Phoenix_RuleSet', 'Phoenix_RuleSet_History', 'Phoenix_RecyclingResults') {
        $backup = "${table}_Backup_$suffix"
        # Both identifiers are built from fixed table names and a generated suffix.
        Invoke-TenantSql $Connection $transaction @"
SET NOCOUNT ON;
SELECT * INTO dbo.[$backup] FROM dbo.[$table];
SELECT N'dbo.$backup' AS BackupTable, ROWCOUNT_BIG() AS RowsCopied;
"@
    }
    return $copies
}

function Get-EditsToWrite($Plan) {
    @($Plan.Edits | Where-Object { $_.Changed -gt 0 -or $null -ne $_.DraftXml })
}

function Apply-OutcomeUpdate($Connection, $Transaction, $Plan, [string]$Outcome) {
    $results = @(foreach ($edit in Get-EditsToWrite $Plan) {
        $versions = Invoke-TenantSql $Connection $Transaction @'
SET NOCOUNT ON;
DECLARE @Version int, @SavedVersion int, @DraftVersion int, @Pending int;
SELECT @Version = COALESCE(MAX(VersionNumber), 0), @Pending = COALESCE(MAX(PendingVersion), 0) + 1
FROM dbo.Phoenix_RuleSet_History WITH (UPDLOCK, HOLDLOCK)
WHERE RulesetID = @RulesetId;

IF @Xml IS NOT NULL
BEGIN
    UPDATE dbo.Phoenix_RuleSet SET [XML] = @Xml WHERE RulesetID = @RulesetId AND (Disabled = 0 OR RulesetID = 0);
    IF @@ROWCOUNT <> 1 THROW 50001, 'Expected to update exactly one enabled or default ruleset.', 1;

    SET @Version += 1;
    SET @SavedVersion = @Version;
    INSERT dbo.Phoenix_RuleSet_History
        (RulesetID, VersionNumber, [Name], [XML], VersionComment, [DateTime], Username, PendingVersion)
    VALUES (@RulesetId, @Version, @Name, @Xml,
        N'ENG-401: Add RingingStoppedByDialler to No Answer conditions', SYSDATETIME(), ORIGINAL_LOGIN(), NULL);
END

-- Keep the Campaign Manager draft as the highest version, so Save publishes it and Discard
-- falls back to the saved version above.
IF @DraftXml IS NOT NULL
BEGIN
    SET @Version += 1;
    SET @DraftVersion = @Version;
    INSERT dbo.Phoenix_RuleSet_History
        (RulesetID, VersionNumber, [Name], [XML], VersionComment, [DateTime], Username, PendingVersion)
    VALUES (@RulesetId, @Version, @DraftName, @DraftXml,
        N'ENG-401: Draft carried forward with RingingStoppedByDialler added to No Answer conditions', SYSDATETIME(), ORIGINAL_LOGIN(), @Pending);
END
SELECT @SavedVersion AS SavedVersion, @DraftVersion AS DraftVersion;
'@ @{
            '@RulesetId' = [int]$edit.Id; '@Name' = [string]$edit.Name; '@Xml' = $edit.Xml
            '@DraftName' = $edit.DraftName; '@DraftXml' = $edit.DraftXml
        }
        [pscustomobject]@{
            RulesetId = $edit.Id
            ConditionsChanged = $edit.Changed; HistoryVersion = $versions.SavedVersion
            DraftConditionsChanged = $edit.DraftChanged; DraftHistoryVersion = $versions.DraftVersion
        }
    })

    $catalogueRows = 0
    if ($Plan.NeedsCatalogueRow) {
        $catalogue = Invoke-TenantSql $Connection $Transaction @'
SET NOCOUNT ON;
INSERT dbo.Phoenix_RecyclingResults (Result)
SELECT @Outcome
WHERE NOT EXISTS (
    SELECT 1 FROM dbo.Phoenix_RecyclingResults WITH (UPDLOCK, HOLDLOCK)
    WHERE LTRIM(RTRIM(CONVERT(nvarchar(128), Result))) COLLATE Latin1_General_100_CI_AS = @Outcome
);
SELECT @@ROWCOUNT AS RowsInserted;
'@ @{ '@Outcome' = $Outcome }
        $catalogueRows = $catalogue.RowsInserted
    }

    return @{ Rulesets = $results; CatalogueRowsInserted = $catalogueRows }
}

$octopus = Get-Variable -Name OctopusParameters -ValueOnly -ErrorAction SilentlyContinue
if ($null -ne $octopus -and !$PSBoundParameters.ContainsKey('Mode') -and $octopus.ContainsKey('ENG401.Mode')) {
    $Mode = $octopus['ENG401.Mode']
}
if ($Mode -notin @('Preview', 'Apply')) { throw 'ENG401.Mode must be Preview or Apply.' }

$hasOverride = $PSBoundParameters.ContainsKey('ConnectionString')
if (!$hasOverride -and $null -ne $octopus -and $octopus.ContainsKey('ENG401.ConnectionString')) {
    $ConnectionString = $octopus['ENG401.ConnectionString']
    $hasOverride = $true
}
if (!$hasOverride) {
    $registry = 'HKLM:\SOFTWARE\Noetica\Synthesys.NET\v2.2.0.0\Server\Database'
    $ConnectionString = (Get-ItemProperty -LiteralPath $registry -Name ConnectionString).ConnectionString
}
if ([string]::IsNullOrWhiteSpace($ConnectionString)) { throw 'The tenant database connection string is empty.' }

try {
    $connection = [System.Data.SqlClient.SqlConnection]::new($ConnectionString)
}
catch {
    throw 'The tenant database connection string is invalid.'
}

try {
    $connection.Open()
    $outcome = 'RingingStoppedByDialler'
    $plan = Get-OutcomeUpdatePlan $connection $null $outcome
    Write-Host ('Tenant scan: ' + ([ordered]@{
        Database = $connection.Database; Mode = $Mode; Scanned = $plan.Counts
        CatalogueRowNeeded = $plan.NeedsCatalogueRow; SkippedConfigurations = $plan.Skipped
    } | ConvertTo-Json -Compress))
    $editsToWrite = @(Get-EditsToWrite $plan)
    foreach ($edit in $editsToWrite) {
        Write-Host ('Ruleset: ' + ($edit | Select-Object Id, Name, Matching, Changed, HasDraft, DraftMatching, DraftChanged |
            ConvertTo-Json -Compress))
    }

    if ($Mode -eq 'Apply') {
        Write-Host 'Before resuming campaigns, verify each receiving Recycling instance has reloaded the migrated rulesets.'
    }
    if ($editsToWrite.Count -eq 0 -and !$plan.NeedsCatalogueRow) {
        Write-Host 'No recycling ruleset or catalogue changes are needed.'
    }
    elseif ($Mode -eq 'Apply') {
        # Re-read rulesets, drafts and the catalogue under serializable isolation so they stay stable through commit.
        $transaction = $connection.BeginTransaction([System.Data.IsolationLevel]::Serializable)
        try {
            $plan = Get-OutcomeUpdatePlan $connection $transaction $outcome
            if ((Get-EditsToWrite $plan).Count -eq 0 -and !$plan.NeedsCatalogueRow) {
                Write-Host 'No recycling ruleset or catalogue changes are needed.'
            }
            else {
                $backups = Backup-RecyclingTables $connection $transaction
                $applied = Apply-OutcomeUpdate $connection $transaction $plan $outcome
            }
            $transaction.Commit()
        }
        finally {
            $transaction.Dispose()
        }

        foreach ($backup in $backups) {
            Write-Host ('Backup: ' + ($backup | ConvertTo-Json -Compress))
        }
        foreach ($ruleset in $applied.Rulesets) {
            Write-Host ('Updated ruleset: ' + ($ruleset | ConvertTo-Json -Compress))
        }
        if ($null -ne $applied) {
            Write-Host "Catalogue rows inserted: $($applied.CatalogueRowsInserted)"
        }
    }
}
finally {
    $connection.Dispose()
}

if ($Mode -eq 'Apply') {
    try {
        $servicesKey = Open-RecyclingRegistryKey -KeyName ServicesManager
        try {
            $controlKey = Open-RecyclingRegistryKey -KeyName ControlPanel -Writable
            try { Invoke-RecyclingRestart $servicesKey $controlKey }
            finally { $controlKey.Dispose() }
        }
        finally { $servicesKey.Dispose() }
    }
    catch {
        Write-Warning ('The database step completed. Check NewRecyclingService in Synthesys Services Manager on this VM. ' +
            'Wait for any pending request and any Starting or Stopping transition to finish. ' +
            'If Stopped, start it manually. Confirm Running before resuming campaigns.')
        throw
    }
}
