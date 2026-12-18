# Script body for the two Windows target actions. Build.ps1 embeds the repository helpers.
$ErrorActionPreference = 'Stop'
$aniPath = 'http://localhost:8122/noetica/api/OutboundANI'
$checker = 'http://localhost:8120'
$aniService = 'OutboundANIAPI'
$checkService = 'PredialCheckApi'
$pdService = 'PredictiveDialler'

function Get-Settings([byte[]]$Bytes) {
    # Match ASCII key names without transcoding the INF. The writer preserves the original bytes.
    $text = [Text.Encoding]::GetEncoding(28591).GetString($Bytes)
    if ($text.Contains([char]0)) { throw 'Use a byte-oriented Synthesys INF.' }
    if ($text.StartsWith([Text.Encoding]::GetEncoding(28591).GetString([byte[]](239,187,191)))) {
        $text = $text.Substring(3)
    }
    $result = @{}
    $section = ''
    foreach ($line in ($text -split '\r\n|\n|\r')) {
        if ($line -match '^\s*(;|$)') { continue }
        if ($line -match '^\s*\[([^\]]+)\]\s*$') {
            $section = $Matches[1]
            if ($section -ne $section.Trim()) { throw 'Ambiguous INF section header.' }
            if ($section -in 'System','Predictive','PredialCheck','OutboundANI') {
                if ($result.ContainsKey($section)) { throw "Duplicate [$section] section." }
                $result[$section] = @{}
            }
            continue
        }
        if ($line -match '^\s*\[') { throw 'Unrecognised INF section header.' }
        if (!$result.ContainsKey($section)) { continue }
        if ($line -notmatch '^\s*([^=]+?)\s*=(.*)$') {
            if ($section -in 'PredialCheck','OutboundANI') { throw "Malformed entry in [$section]." }
            continue
        }
        $key = $Matches[1]
        $value = $Matches[2].Trim()
        if ($section -eq 'System' -and $key -ne 'TenantName') { continue }
        if ($section -eq 'Predictive' -and $key -ne 'OrchestratorUrl') { continue }
        if ($result[$section].ContainsKey($key)) { throw "Duplicate setting in [$section]." }
        $result[$section][$key] = $value
    }
    return $result
}

function Test-LegacyDncRows {
    # Same outbound campaign and list population as DeployPredialCheck. No record data leaves SQL.
    $connection = $null
    try {
        $reg = 'HKLM:\SOFTWARE\Noetica\Synthesys.NET\v2.2.0.0\Server\Database'
        $cs = (Get-ItemProperty -LiteralPath $reg -Name ConnectionString -ErrorAction Stop).ConnectionString
        $connection = [Data.SqlClient.SqlConnection]::new($cs)
        $connection.Open()
        $query = $connection.CreateCommand()
        $query.CommandTimeout = 30
        $query.CommandText = @'
SELECT CASE WHEN EXISTS (
    SELECT 1 FROM Phoenix_Campaign
    WHERE Type=0 AND CONVERT(nvarchar(max),Additional) LIKE N'%UseGlobalDNC=%'
) OR EXISTS (
    SELECT 1 FROM Phoenix_OBCampaigns ob JOIN Phoenix_Campaign c ON c.Campaign_ID=ob.Campaign_ID
    WHERE c.Type=0 AND CONVERT(nvarchar(max),ob.Additional) LIKE N'%UseGlobalDNC=%'
) THEN 1 ELSE 0 END
'@
        return ([int]$query.ExecuteScalar() -eq 1)
    } catch { throw 'Unable to verify the DNC migration in SQL. Check local database access.' }
    finally { if ($connection) { $connection.Dispose() } }
}

function Confirm-PredialMigration($Path) {
    $xmlPath = Join-Path (Split-Path -Parent $Path) 'Properties\UseGlobalDNC.xml'
    $xml = [xml]::new()
    $xml.XmlResolver = $null
    try { $xml.Load($xmlPath) } catch { throw 'Cannot verify Properties\UseGlobalDNC.xml. Review DeployPredialCheck first.' }
    if (!$xml.SelectSingleNode('//Classes')) {
        throw 'UseGlobalDNC.xml has no recognised Classes element. Check the XML format before considering migration.'
    }
    $campaign = $null -ne $xml.SelectSingleNode("//Classes/Class[normalize-space(.)='Campaign']")
    $list = $null -ne $xml.SelectSingleNode("//Classes/Class[normalize-space(.)='OutboundList']")
    if ($campaign -or $list) {
        $rows = Test-LegacyDncRows
        if ($campaign -and $list) {
            throw "Legacy DNC classes Campaign and OutboundList both present. Legacy SQL attributes found: $rows. Review DeployPredialCheck before enabling OB ANI."
        }
        throw "Partial DNC migration. Campaign present: $campaign. OutboundList present: $list. Legacy SQL attributes found: $rows. Review XML and database together."
    }
    if (Test-LegacyDncRows) { throw 'Legacy UseGlobalDNC remains in campaign or list data. Review migration before continuing.' }
}

function Get-AniProviderKey($Vars) {
    # Return only to an assigned variable. Never print the credential or a substring.
    $value = [string]$Vars['OutboundANI.ApiKey']
    if ([string]::IsNullOrWhiteSpace($value)) {
        throw 'Octopus supplied no OutboundANI.ApiKey. Check the scoped prompt on the new draft run.'
    }
    $value = $value.Trim()
    if ($value -match '^(Bearer\s+|(?:ApiKey|Subscription[ _-]?key|Authorization|Ocp-Apim-Subscription-Key)\s*[:=])') {
        throw 'The key field contains a label or authentication header. Paste only the raw OutboundIQ key.'
    }
    if ($value -match '\s') { throw 'Invalid tenant API key input. Embedded whitespace or line break detected.' }
    if ($value -match '[^!-~]') { throw 'The key contains a control or non-ASCII character. Check for invisible formatting.' }
    if ($value -match '[;"#]') { throw 'The key contains a quote, semicolon or hash. Check the provider format before storing it in the INF.' }
    if ($value.Length -gt 1000) { throw 'Key exceeds the 1000-character INF safeguard. Verify the credential format.' }
    return $value
}

function New-AniPlan($Vars, [byte[]]$Bytes) {
    $name = $Vars['Octopus.Deployment.Tenant.Name']
    $url = $Vars['OutboundANI.ServiceURL']
    if ($url -cne 'https://api.outboundiq.cloud/assignment/batch') { throw 'Require the approved HTTPS OutboundIQ batch endpoint.' }
    $key = Get-AniProviderKey $Vars
    $inf = Get-Settings $Bytes
    if (!$inf.System -or !$inf.Predictive) { throw 'Missing [System] or [Predictive] in the target INF.' }
    # Octopus display names and tenant identifiers need not be the same.
    if ($inf.System.TenantName -and $inf.System.TenantName -notin @($name,$Vars['Tenant.Tenant'])) {
        throw 'TenantName mismatch. Check the selected VM.'
    }
    if ($inf.Predictive.OrchestratorUrl -cne "$checker/predial/decide") {
        throw 'Expected an active local OrchestratorUrl. Review DeployPredialCheck and DNC routing first.'
    }
    $svc = @{}
    $names = @()
    $registered = ''
    $check = $inf.PredialCheck
    if (!$check) { throw 'Missing PredialCheck section. Review DeployPredialCheck first.' }
    foreach ($k in $check.Keys) {
        if ($k -notmatch '^Service\d+$') { continue }
        if ($k -notmatch '^Service([1-9]\d?|100)$') { throw 'Service index outside 1..100.' }
        $index = [int]$Matches[1]
        $fields = $check[$k].Split(',')
        if ($fields.Count -lt 2) { throw "Malformed $k." }
        $n = $fields[0].Trim().Trim('"')
        $endpoint = $fields[1].Trim().Trim('"')
        if (!$n -or $names -contains $n -or $endpoint -notmatch '^https?://' -or
            ![Uri]::IsWellFormedUriString($endpoint,[UriKind]::Absolute)) { throw "Invalid or duplicate service at $k." }
        if ($endpoint.TrimEnd('/') -eq "$aniPath/predialcheck") {
            if ($registered -or $n -match '^timezone') { throw 'Ambiguous OB ANI registration.' }
            $registered = $n
        } elseif ($n -eq 'OutboundANI' -or $endpoint -match ':8122/|/OutboundANI/') {
            throw 'Conflicting OB ANI name or endpoint.'
        }
        $svc[$index] = $n
        $names += $n
    }
    for ($i = 1; $i -le $svc.Count; $i++) {
        if (!$svc.ContainsKey($i)) { throw "Gap at Service$i. Resolve before deploying." }
    }
    $raw = $check.DefaultPipeline
    if (!$raw -or $raw.Length -ge 1024 -or $raw -notmatch '^\s*\[') { throw 'Unsafe default pipeline.' }
    try { $defaultSteps = @(ConvertFrom-Json -InputObject $raw -ErrorAction Stop) }
    catch { throw 'Review malformed default pipeline before registration.' }
    foreach ($step in $defaultSteps) {
        # The checker discards the whole pipeline on a type error. Essential can be omitted but cannot be null.
        # ConvertFrom-Json can materialise ISO date strings as DateTime.
        if ($step -isnot [pscustomobject] -or !$step.name -or
            ($step.name -isnot [string] -and $step.name -isnot [datetime]) -or
            $step.enabled -isnot [bool] -or
            ($step.psobject.Properties['essential'] -and $step.essential -isnot [bool]) -or
            ($null -ne $step.extraParameter -and $step.extraParameter -isnot [string] -and $step.extraParameter -isnot [datetime])) {
            throw 'Invalid predial default step. Use JSON booleans for enabled and essential, a string name and an optional string extraParameter.'
        }
    }
    $values = @{}
    if (!$registered) {
        if ($svc.Count -ge 100) { throw 'No free ServiceN entry.' }
        $registered = 'OutboundANI'
        # Making a previously unresolved enabled step available could start sending numbers.
        foreach ($step in $defaultSteps) {
            if ($step.name -eq $registered -and $step.enabled) {
                throw 'Default pipeline would activate OB ANI. Review before registration.'
            }
        }
        $values["PredialCheck|Service$($svc.Count+1)"] = "$registered,$aniPath/predialcheck"
    }
    $register = $values.Count -gt 0
    # Migrated sites can omit Essential. Preserve their current screening policy.
    $dncs = @($defaultSteps | Where-Object { $_.name -cin 'DncAPI','DoNotCall' -and $_.enabled })
    if ($dncs.Count -ne 1 -or $names -cnotcontains $dncs[0].name -or $dncs[0].name -eq $registered) {
        throw 'Expected one registered, enabled DNC step in the default. Review DeployPredialCheck.'
    }
    $dnc = $dncs[0].name
    $ani = $false
    $defaults = @{ServiceURL=$url; ApiKey=$key; RealTime='false'; E164='true'; TransientErrorCodes='408,429,500,502,503,504'}
    foreach ($k in $defaults.Keys) {
        if (!$inf.OutboundANI -or !$inf.OutboundANI.ContainsKey($k) -or
            ($k -in 'ServiceURL','ApiKey' -and $inf.OutboundANI[$k] -cne $defaults[$k])) {
            $values["OutboundANI|$k"] = $defaults[$k]
            $ani = $true
        }
    }
    [pscustomobject]@{ Values=$values; Register=$register; Name=$registered; Ani=$ani; Dnc=$dnc }
}

function Get-AniUpdate($Plan,$Path,$Before) {
    # The writer receives an isolated set of variables. Never print this mapping or its result.
    $OctopusParameters = @{}
    $mappings = foreach ($k in $Plan.Values.Keys) {
        $id = 'value' + $OctopusParameters.Count
        $OctopusParameters[$id] = $Plan.Values[$k]
        "$k|$id"
    }
    $result = Invoke-InfWriter -InfPath $Path -Mappings $mappings -CreateMissingSections -PlanOnly
    if (![Linq.Enumerable]::SequenceEqual([byte[]]$Before,[byte[]]$result.Original)) { throw 'INF changed during planning.' }
    return ,$result.Updated
}

function Save-AniBackup($Path,[byte[]]$Bytes) {
    Add-Type -AssemblyName System.Security
    $encrypted = [Security.Cryptography.ProtectedData]::Protect($Bytes,$null,'CurrentUser')
    $file = "$Path.obani.$(Get-Date -Format yyyyMMdd-HHmmss).$([guid]::NewGuid()).dpapi"
    $stream = [IO.File]::Open($file,'CreateNew','Write','None')
    try {
        $acl = Get-Acl -LiteralPath $file
        $acl.SetAccessRuleProtection($true,$false)
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl.SetAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,'FullControl','Allow'))
        Set-Acl -LiteralPath $file -AclObject $acl
        $stream.Write($encrypted,0,$encrypted.Length)
    } finally { $stream.Dispose() }
    $checkBytes = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($file),$null,'CurrentUser')
    if (![Linq.Enumerable]::SequenceEqual([byte[]]$Bytes,[byte[]]$checkBytes)) { throw 'Backup verification failed.' }
    Write-Host "Encrypted backup for this Windows identity at $file"
}

function Get-ManagedApi($Name) {
    $targets = @(Resolve-Targets -targets @($Name))
    if ($targets.Count -ne 1) { throw "Control Program must list exactly one $Name." }
    return $targets[0]
}

function Restart-ManagedApi($Name) {
    $target = Get-ManagedApi $Name
    if ($target.Status -eq 'Running') {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $requested = $false
        do {
            if ($timer.Elapsed.TotalSeconds -gt 90) { throw "Timed out stopping $Name." }
            $control = (Get-ItemProperty -Path $script:controlPanel).PSObject.Properties
            if (!$requested -and !$control['Request']) {
                New-ItemProperty -Path $script:controlPanel -Name Request -Value "Stop:$($target.UUID)" -ErrorAction Stop | Out-Null
                $requested = $true
            }
            Start-Sleep -Seconds 1
            $current = Get-ManagedApi $Name
            if ($current.UUID -ne $target.UUID) { throw "Registration changed for $Name." }
        } until ($current.Status -eq 'Stopped')
        $target = $current
    }
    if ($target.Status -ne 'Stopped') { throw "$Name is transitioning. Review Control Program." }
    Start-Target -target $target
}

function Confirm-AniHealth($Plan,[switch]$DirectOnly) {
    for ($attempt=1; $attempt -le 12; $attempt++) {
        try {
            $ping = Invoke-RestMethod "$aniPath/ping" -TimeoutSec 4 -MaximumRedirection 0
            if (!$ping.payload.version -or $ping.payload.name -ne $aniService) { throw 'Missing or unexpected API identity.' }
            if ($DirectOnly) { return }
            $names = Invoke-RestMethod "$checker/plugins/names" -TimeoutSec 4 -MaximumRedirection 0
            $health = Invoke-RestMethod "$checker/health/services" -TimeoutSec 5 -MaximumRedirection 0
            foreach ($n in @($Plan.Name,$Plan.Dnc)) {
                if (!$n) { continue }
                $ok = @($health.services | Where-Object { $_.name -ceq $n -and $_.available -is [bool] -and $_.available })
                if ($names -cnotcontains $n -or $ok.Count -ne 1) { throw 'Missing or unhealthy registration.' }
            }
            return
        } catch {
            if ($attempt -eq 12) { throw 'Local OB ANI or checker health validation failed.' }
            Start-Sleep -Seconds 3
        }
    }
}

function Invoke-AniConfiguration($Path,$Plan,[byte[]]$Before) {
    $touched = @()
    $written = $false
    try {
        if ($plan.Values.Count) {
            $after = Get-AniUpdate $plan $Path $before
            Save-AniBackup $Path $before
            Write-InfFileSafely -Path $Path -Bytes $after -ExpectedBytes $before
            $written = $true
        }
        if ($plan.Ani) { $touched += $aniService; Restart-ManagedApi $aniService }
        Confirm-AniHealth $plan -DirectOnly
        if ($plan.Register) { $touched += $checkService; Restart-ManagedApi $checkService }
        Confirm-AniHealth $plan

    } catch {
        $reason = $_.Exception.Message
        if ($written) {
            Write-Warning 'Post-change validation failed. Restoring previous INF if unchanged.'
            Write-InfFileSafely -Path $Path -Bytes $before -ExpectedBytes $after
            $failed = @()
            foreach ($service in $touched) {
                try { Restart-ManagedApi $service } catch { $failed += $service }
            }
            if ($failed.Count) { throw "Restored INF. Check recovery of $($failed -join ', ') immediately." }
        }
        throw "OB ANI configuration failed. $reason"
    }
    Write-Host "Local OB ANI and checker healthy. API settings changed: $($plan.Ani). Registration added: $($plan.Register)."
    Write-Host 'No provider lookup performed. Verify credentials and list activation separately.'
}
