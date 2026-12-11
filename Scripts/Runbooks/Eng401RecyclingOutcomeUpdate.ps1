#Requires -Version 5.1
<#
.SYNOPSIS
Applies the ENG-401 recycling outcome update to this tenant's database.

.DESCRIPTION
Run this standalone script on the tenant VM in an Octopus runbook Run a Script step.
Apply is the default. It uses the VM's Synthesys registry connection and backs up all three
affected tables before writing. Pass -Mode Preview, or set the Octopus variable ENG401.Mode
to Preview, to report what would change without writing. After Apply, reload the migrated
rulesets on each receiving Recycling instance, for example by restarting Recycling during
the cutover. Verify the ruleset IDs in its load log before resuming the affected campaigns.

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
            $binding.Value = $parameter.Value
        }

        $reader = $command.ExecuteReader()
        try {
            while ($reader.Read()) {
                $row = [ordered]@{}
                for ($i = 0; $i -lt $reader.FieldCount; $i++) {
                    $row[$reader.GetName($i)] = if (!$reader.IsDBNull($i)) { $reader.GetValue($i) }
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
    $assignments = Get-AssignedRulesetIds $Connection $Transaction
    $rulesets = Invoke-TenantSql $Connection $Transaction @'
SELECT r.RulesetID, r.Name, r.Disabled, r.[XML],
       CONVERT(bit, CASE WHEN EXISTS (
           SELECT 1 FROM dbo.Phoenix_RuleSet_History h WHERE h.RulesetID = r.RulesetID AND h.PendingVersion IS NOT NULL
       ) THEN 1 ELSE 0 END) AS HasPendingEdits
FROM dbo.Phoenix_RuleSet r
ORDER BY r.RulesetID;
'@
    $matches = [System.Collections.Generic.List[object]]::new()
    $blocked = $assignments.Invalid
    foreach ($ruleset in $rulesets) {
        # Recycling loads every enabled ruleset, so an unassigned one goes live as soon as a list points to it.
        [void]$assignments.Ids.Remove($ruleset.RulesetID)
        # The default ruleset 0 is migrated even when disabled.
        if ($ruleset.Disabled -ne 0 -and $ruleset.RulesetID -ne 0) { continue }
        try {
            $edit = Add-OutcomeToRuleset $ruleset.XML $Outcome
        }
        catch {
            Write-Warning "Invalid recycling ruleset XML for ruleset $($ruleset.RulesetID)."
            $blocked++
            continue
        }
        if ($edit.Matching -eq 0) { continue }
        $matches.Add([pscustomobject]@{
            Id = $ruleset.RulesetID
            Name = $ruleset.Name
            Matching = $edit.Matching
            Changed = $edit.Changed
            Xml = $edit.Xml
            Pending = $ruleset.HasPendingEdits -and $edit.Changed -gt 0
        })
    }
    foreach ($id in $assignments.Ids) { Write-Warning "Assigned ruleset $id is missing." }

    $registered = Invoke-TenantSql $Connection $Transaction @'
SELECT CONVERT(bit, CASE WHEN EXISTS (
    SELECT 1 FROM dbo.Phoenix_RecyclingResults
    WHERE Result COLLATE Latin1_General_100_CI_AS = @Outcome
      AND DATALENGTH(CONVERT(nvarchar(128), Result)) = DATALENGTH(@Outcome)
) THEN 1 ELSE 0 END) AS Registered;
'@ @{ '@Outcome' = $Outcome }
    return @{
        Counts = $assignments.Counts
        Matches = $matches
        Blocked = $blocked
        NeedsCatalogueRow = !$registered.Registered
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

function Assert-PlanCanBeApplied($Plan) {
    if ($Plan.Blocked -gt 0) { throw 'Resolve the invalid recycling XML or assignments reported above before applying.' }
    $pendingIds = @($Plan.Matches | Where-Object Pending | ForEach-Object Id)
    if ($pendingIds.Count -gt 0) {
        throw ('Resolve pending Campaign Manager edits for ruleset IDs ' + ($pendingIds -join ', ') + ' before applying.')
    }
}

function Apply-OutcomeUpdate($Connection, $Transaction, $Plan, [string]$Outcome) {
    $results = @(foreach ($edit in $Plan.Matches | Where-Object { $_.Changed -gt 0 }) {
        $version = Invoke-TenantSql $Connection $Transaction @'
SET NOCOUNT ON;
DECLARE @Version int;
SELECT @Version = COALESCE(MAX(VersionNumber), 0) + 1
FROM dbo.Phoenix_RuleSet_History WITH (UPDLOCK, HOLDLOCK)
WHERE RulesetID = @RulesetId;

UPDATE dbo.Phoenix_RuleSet SET [XML] = @Xml WHERE RulesetID = @RulesetId AND (Disabled = 0 OR RulesetID = 0);
IF @@ROWCOUNT <> 1 THROW 50001, 'Expected to update exactly one enabled or default ruleset.', 1;

INSERT dbo.Phoenix_RuleSet_History
    (RulesetID, VersionNumber, [Name], [XML], VersionComment, [DateTime], Username, PendingVersion)
VALUES (@RulesetId, @Version, @Name, @Xml,
    N'ENG-401: Add RingingStoppedByDialler to No Answer conditions', SYSDATETIME(), ORIGINAL_LOGIN(), NULL);
SELECT @Version AS VersionNumber;
'@ @{'@RulesetId' = [int]$edit.Id; '@Name' = [string]$edit.Name; '@Xml' = $edit.Xml }
        [pscustomobject]@{ RulesetId = $edit.Id; ConditionsChanged = $edit.Changed; HistoryVersion = $version.VersionNumber }
    })

    $catalogueRows = 0
    if ($Plan.NeedsCatalogueRow) {
        $catalogue = Invoke-TenantSql $Connection $Transaction @'
SET NOCOUNT ON;
INSERT dbo.Phoenix_RecyclingResults (Result)
SELECT @Outcome
WHERE NOT EXISTS (
    SELECT 1 FROM dbo.Phoenix_RecyclingResults WITH (UPDLOCK, HOLDLOCK)
    WHERE Result COLLATE Latin1_General_100_CI_AS = @Outcome
      AND DATALENGTH(CONVERT(nvarchar(128), Result)) = DATALENGTH(@Outcome)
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
        CatalogueRowNeeded = $plan.NeedsCatalogueRow; InvalidConfigurations = $plan.Blocked
    } | ConvertTo-Json -Compress))
    foreach ($match in $plan.Matches) {
        Write-Host ('Ruleset: ' + ($match | Select-Object Id, Name, Matching, Changed, Pending | ConvertTo-Json -Compress))
    }

    if ($Mode -eq 'Apply') {
        Write-Host 'Before resuming campaigns, verify each receiving Recycling instance has reloaded the migrated rulesets.'
        Assert-PlanCanBeApplied $plan
        $changes = @($plan.Matches | Where-Object { $_.Changed -gt 0 })
        if ($changes.Count -eq 0 -and !$plan.NeedsCatalogueRow) {
            Write-Host 'No recycling ruleset or catalogue changes are needed.'
            return
        }

        # Re-read under serializable isolation so assignments, rulesets, and drafts stay stable through commit.
        $transaction = $connection.BeginTransaction([System.Data.IsolationLevel]::Serializable)
        try {
            $plan = Get-OutcomeUpdatePlan $connection $transaction $outcome
            Assert-PlanCanBeApplied $plan
            if (!$plan.NeedsCatalogueRow -and !($plan.Matches | Where-Object { $_.Changed -gt 0 })) {
                Write-Host 'No recycling ruleset or catalogue changes are needed.'
                return
            }
            $backups = Backup-RecyclingTables $connection $transaction
            $applied = Apply-OutcomeUpdate $connection $transaction $plan $outcome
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
        Write-Host "Catalogue rows inserted: $($applied.CatalogueRowsInserted)"
    }
}
finally {
    $connection.Dispose()
}
