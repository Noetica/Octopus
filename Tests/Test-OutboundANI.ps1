#Requires -Version 5.1
# Offline checks. All service, network and Octopus boundaries are replaced with local fakes.
$ErrorActionPreference = 'Stop'
$folder = "$PSScriptRoot\..\Scripts\Runbooks\OutboundANI"
$dir = Join-Path $env:TEMP ("OBANI-tests-" + [guid]::NewGuid())
& "$folder\Build.ps1" -OutputDirectory $dir
$script:passed = 0
function Assert-True($Condition,$Label) {
    if (!$Condition) { throw "FAILED $Label" }
    $script:passed++
}
function Assert-Rejected([scriptblock]$Run,$Pattern) {
    try { & $Run | Out-Null } catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw }
        $script:passed++
        return
    }
    throw "Expected rejection matching $Pattern"
}
$OctopusParameters = @{
    'Noetica.ServerBinRoot'='C:\Synthesys\Server\Bin'
    'Noetica.Inf'='C:\Synthesys\Etc\synthesys.inf'; 'Noetica.AppRoot'='C:\Synthesys\NoeticaAPIs'
    'OutboundANI.ServiceURL'='https://api.outboundiq.cloud/assignment/batch'
    'OutboundANI.ApiKey'='TestSecretOnly'; 'Octopus.Deployment.Tenant.Name'='Sample'
    'Octopus.Deployment.Tenant.Id'='Tenants-11'; 'Octopus.Space.Id'='Spaces-1'
    'Octopus.Environment.Id'='Environments-3'; 'Octopus.Deployment.Machines'='Machines-7'
    'Octopus.Machine.Id'='Machines-7'; 'Octopus.Project.Id'='Projects-402'
    'Tenant.Partner'='talkdesk'; 'Tenant.Tenant'='sample'; 'Octopus.Deployment.Tenant.Tags'='Region/US,Operation/Production'
    'OutboundANI.CheckerRelease'='2611.1376.01'; 'OutboundANI.AniRelease'='2611.13109.01'
}
$vars=$OctopusParameters
$path=Join-Path $dir 'synthesys.inf'
$source=Get-Content "$dir\Configure.ps1" -Raw -Encoding UTF8
. ([scriptblock]::Create($source.Substring(0,$source.LastIndexOf('Invoke-AniTarget Configure'))))
function Test-Worker {
    param($OctopusParameters)
    & "$dir\Check Talkdesk tenant.ps1"
}
foreach ($tag in 'Production','Test','Sandbox') {
    $allowed=$vars.Clone()
    $allowed['Octopus.Deployment.Tenant.Tags']="Region/UK,Operation/$tag"
    Test-Worker $allowed
}
foreach ($bad in 'Tenant.Partner','Octopus.Project.Id','Octopus.Space.Id','Octopus.Environment.Id','Octopus.Deployment.Tenant.Id','Octopus.Deployment.Tenant.Name','Octopus.Deployment.Tenant.Tags','Octopus.Deployment.Machines') {
    $wrong=$vars.Clone()
    $wrong.Remove($bad)
    Assert-Rejected { Test-Worker $wrong } 'Use Deploy|Select a Talkdesk|Expected one tenant'
}
$wrong=$vars.Clone()
$wrong['Tenant.Partner']='other'
Assert-Rejected { Test-Worker $wrong } 'Talkdesk'
$wrong=$vars.Clone()
$wrong['Octopus.Deployment.Tenant.Tags']='Region/US,Operation/Template'
Assert-Rejected { Test-Worker $wrong } 'Talkdesk'
$wrong=$vars.Clone()
$wrong['Octopus.Machine.Id']='Machines-99'
Assert-Rejected { Confirm-AniScope $wrong -Target } 'Expected one tenant'
foreach ($step in 'Preflight','Configure') {
    $scriptText = Get-Content "$dir\$step.ps1" -Raw -Encoding UTF8
    Assert-True ($scriptText -notmatch 'Invoke-DeploymentApi|Invoke-AniDeployment|OutboundANI.DeployKey|Restart-ManagedApi \$pdService') 'configuration only'
    $wrong=$vars.Clone()
    $wrong['Tenant.Partner']='other'
    Assert-Rejected { $OctopusParameters=$wrong; & "$dir\$step.ps1" } 'Talkdesk'
}
$fixture = @'
[System]
TenantName=Sample
[DB]
DBServer=test-sql
DBNAME=TestTenant
[Predictive]
OrchestratorUrl=http://localhost:8120/predial/decide
[PredialCheck]
Service1=DoNotCall,http://localhost:8108/noetica/api/DNC/predialcheck
DefaultPipeline=[{"name":"DoNotCall","enabled":true,"essential":true}]
[Other]
Untouched=ABC
'@
$latin = [Text.Encoding]::GetEncoding(28591)
$fixture += [char]233
$fixtureDb = Get-AniDatabase (Get-Settings ($latin.GetBytes($fixture)))
$script:registrySql = 'Server=TEST-SQL;Database=TestTenant;Integrated Security=True'
$script:connectedDb = 'TestTenant'
$script:sqlOpens = 0
function Get-TestPlan($Text) { New-AniPlan $vars ($latin.GetBytes($Text)) }
$script:lists = [Data.DataTable]::new()
[void]$script:lists.Columns.Add('Additional',[string])
$script:campaigns = $script:lists.Clone()
$script:liveNames = @('DoNotCall')
function Invoke-RestMethod($Uri) {
    if ($Uri -ne "$checker/plugins/names") { throw 'Unexpected URL' }
    return ,$script:liveNames
}
function New-AniSqlConnection {
    if ($script:sqlUnavailable) { throw 'Fake SQL error' }
    $db = [pscustomobject]@{CommandText='';CommandTimeout=0;ConnectionString=$script:registrySql
        DataSource='test-sql';Database=$script:connectedDb}
    $db | Add-Member ScriptMethod Open { $script:sqlOpens++ }
    $db | Add-Member ScriptMethod Dispose {}
    $db | Add-Member ScriptMethod CreateCommand { return $this }
    $db | Add-Member ScriptMethod ExecuteReader {
        switch -CaseSensitive ($this.CommandText) {
            'SELECT Additional FROM Phoenix_OBCampaigns WHERE Additional IS NOT NULL' { return ,$script:lists.CreateDataReader() }
            'SELECT ob.Additional FROM Phoenix_OBCampaigns ob JOIN Phoenix_Campaign c ON c.Campaign_ID=ob.Campaign_ID WHERE c.Type=0 AND ob.Additional IS NOT NULL' { return ,$script:lists.CreateDataReader() }
            'SELECT Additional FROM Phoenix_Campaign WHERE Type=0 AND Additional IS NOT NULL' { return ,$script:campaigns.CreateDataReader() }
            default { throw 'Unexpected SQL' }
        }
    }
    return $db
}
$xmlFile = Join-Path $dir 'Properties\UseGlobalDNC.xml'
[void][IO.Directory]::CreateDirectory((Split-Path $xmlFile))
Assert-Rejected { Confirm-PredialMigration $path $fixtureDb } 'Cannot verify'
foreach ($class in 'Campaign','OutboundList') {
    [IO.File]::WriteAllText($xmlFile,"<Classes><Class>$class</Class></Classes>")
    Assert-Rejected { Confirm-PredialMigration $path $fixtureDb } 'Partial DNC migration'
}
[IO.File]::WriteAllText($xmlFile,'<Property/>')
Assert-Rejected { Confirm-PredialMigration $path $fixtureDb } 'no recognised Classes'
[IO.File]::WriteAllText($xmlFile,'<Classes><Class>Campaign</Class><Class>OutboundList</Class></Classes>')
Assert-Rejected { Confirm-PredialMigration $path $fixtureDb } 'both present'
[IO.File]::WriteAllText($xmlFile,'<Classes/>')
# Only the database boundary is faked. Exercise the actual XML lookup in
# both queries, including a match after unrelated records.
foreach ($table in $script:campaigns,$script:lists) {
    [void]$table.Rows.Add('  ')
    [void]$table.Rows.Add('<Additional><Attribute Note="UseGlobalDNC=True" OtherUseGlobalDNC="False"/></Additional>')
    Assert-True (!(Test-LegacyDncRows $fixtureDb)) 'text and unrelated attribute names are not legacy settings'
    foreach ($attribute in 'UseGlobalDNC="True"', "UseGlobalDNC = 'False'", "UseGlobalDNC`t`r`n = `t`"True`"") {
        $row = $table.Rows.Add("<Additional><Attribute Other='x' $attribute/></Additional>")
        Assert-Rejected { Confirm-PredialMigration $path $fixtureDb } 'Legacy UseGlobalDNC'
        $table.Rows.Remove($row)
    }
    [void]$table.Rows.Add('<Additional><Attribute')
    Assert-Rejected { Confirm-PredialMigration $path $fixtureDb } 'Unable to verify the DNC migration'
    $table.Clear()
}
$script:sqlUnavailable = $true
Assert-Rejected { Confirm-PredialMigration $path $fixtureDb } 'Unable to verify the DNC migration'
$script:sqlUnavailable = $false
Confirm-PredialMigration $path $fixtureDb
$goodConnection = $script:registrySql
$opensBefore = $script:sqlOpens
foreach ($wrong in 'Server=other;Database=TestTenant','Server=test-sql;Database=OtherTenant',
        'Server=test-sql','Server=test-sql;Database=TestTenant;ApplicationIntent=ReadOnly',
        'Server=test-sql;Database=TestTenant;Failover Partner=other') {
    $script:registrySql = $wrong
    Assert-Rejected { Confirm-PredialMigration $path $fixtureDb } 'DBServer and DBNAME'
    Assert-Rejected { Get-TestPlan $fixture } 'Cannot verify stored.*DBServer and DBNAME'
}
Assert-True ($script:sqlOpens -eq $opensBefore) 'reject conflicting SQL connection before opening either query path'
$script:registrySql = $goodConnection
$script:connectedDb = 'Unexpected'
Assert-Rejected { Confirm-PredialMigration $path $fixtureDb } 'DBServer and DBNAME'
Assert-Rejected { Get-TestPlan $fixture } 'Cannot verify stored.*DBServer and DBNAME'
$script:connectedDb = 'TestTenant'
Assert-Rejected { Get-TestPlan $fixture.Replace('DBNAME=TestTenant','DBNAME=OtherTenant') } 'Cannot verify stored.*DBServer and DBNAME'
Assert-Rejected { Get-TestPlan $fixture.Replace('DBServer=test-sql','DBServer=') } 'explicit.*DBServer'
Assert-Rejected { Get-TestPlan $fixture.Replace('DBNAME=TestTenant','') } 'explicit.*DBNAME'
$dncUrl = 'http://localhost:8108/noetica/api/DNC/predialcheck'
foreach ($wrongUrl in 'http://localhost:8110/noetica/api/CLIRotation/predialcheck',"$dncUrl/other",'http://elsewhere.invalid:8108/noetica/api/DNC/predialcheck') {
    Assert-Rejected { Get-TestPlan $fixture.Replace($dncUrl,$wrongUrl) } 'Unexpected DNC endpoint'
}
Assert-Rejected { Get-TestPlan $fixture.Replace('Service1=DoNotCall,','Service1="DoNotCall,') } 'Ambiguous CSV'
foreach ($entry in ('"DoNotCall","'+$dncUrl+'"'),('"DoNotCall",'+$dncUrl+',"Phone Home"'),
        ('"DoNotCall",'+$dncUrl),(' "DoNotCall" ,'+$dncUrl+',extra'),("'DoNotCall',"+$dncUrl)) {
    Assert-Rejected { Get-TestPlan $fixture.Replace("DoNotCall,$dncUrl",$entry) } 'Ambiguous CSV'
}
Assert-Rejected { Get-TestPlan $fixture.Replace('DoNotCall','DncAPI').Replace('Service1=DncAPI,','Service1="DncAPI",') } 'Ambiguous CSV'
Assert-True ((Get-TestPlan $fixture.Replace($dncUrl,('"'+$dncUrl+'","Phone Home"'))).Register) 'quoted DNC URL with extra parameter'
$hidden = '<CampaignAdditional><Attribute PredialPipeline="[{&quot;Name&quot;:&quot;Outbound\u0041NI&quot;,&quot;Enabled&quot;:true}]" /></CampaignAdditional>'
foreach ($row in '<CampaignAdditional/>','<Additional><Attribute PredialPipeline="[]" /></Additional>',$hidden.Replace('true','false'),$hidden.Replace('Outbound','Other')) {
    [void]$script:lists.Rows.Add($row)
}
Assert-True ((Get-TestPlan $fixture).Register) 'no enabled OB ANI reference'
[void]$script:lists.Rows.Add($hidden)
Assert-Rejected { Get-TestPlan $fixture } 'activate a stored OB ANI'
$script:lists.Clear()
$template = $hidden.Replace('CampaignAdditional','Additional').Replace('[{','[&#13;&#10;{')
[void]$script:campaigns.Rows.Add($template.Replace('true','false'))
Assert-True ((Get-TestPlan $fixture).Register) 'disabled campaign ANI is inert'
[void]$script:campaigns.Rows.Add($template)
Assert-Rejected { Get-TestPlan $fixture } 'activate a stored OB ANI campaign'
$script:campaigns.Clear()
[void]$script:campaigns.Rows.Add('<Additional><Attribute PredialPipeline="bad" /></Additional>')
Assert-Rejected { Get-TestPlan $fixture } 'Cannot verify stored campaign'
$script:campaigns.Clear()
foreach ($badRow in '<broken','<Additional><Attribute PredialPipeline="bad" /></Additional>') {
    [void]$script:lists.Rows.Add($badRow)
    Assert-Rejected { Get-TestPlan $fixture } 'Cannot verify stored list'
    $script:lists.Clear()
}
$script:sqlUnavailable = $true
Assert-Rejected { Get-TestPlan $fixture } 'Cannot verify stored list'
$script:sqlUnavailable = $false
$bothDnc = $fixture.Replace('DefaultPipeline=',"Service2=DncAPI,$dncUrl`r`nDefaultPipeline=")
$script:liveNames = @('DncAPI','DoNotCall')
[void]$script:lists.Rows.Add($hidden.Replace('Outbound\u0041NI','DncAPI'))
Assert-Rejected { Get-TestPlan $fixture } 'registrations differ'
Assert-True ((Get-TestPlan $bothDnc).Register) 'preserve both DNC aliases regardless of order'
$script:lists.Clear()
foreach ($other in 'Dncapi','DoNotCall','Replacement',123) {
    $script:liveNames = @('DoNotCall',$other)
    Assert-Rejected { Get-TestPlan $bothDnc } 'registrations differ'
}
$script:liveNames = @('DoNotCall')
Assert-Rejected { Get-TestPlan $bothDnc } 'registrations differ'
function Test-NamesUnavailable {
    function Invoke-RestMethod { throw 'Offline' }
    Assert-Rejected { Get-TestPlan $fixture } 'Cannot read running'
}
Test-NamesUnavailable
$script:liveNames = @('DncAPI')
$v5 = $fixture.Replace('DoNotCall','DncAPI').Replace(',"essential":true',',"extraParameter":""')
$legacyPlan = Get-TestPlan $v5
$script:liveNames = @('DoNotCall')
Assert-True ($legacyPlan.Dnc -ceq 'DncAPI' -and !$legacyPlan.Values.ContainsKey("Predictive|OrchestratorUrl") -and !$legacyPlan.Values.ContainsKey('PredialCheck|DefaultPipeline')) 'v5 pipeline retained'
Assert-Rejected { Get-TestPlan $v5.Replace('"enabled":true','"enabled":"true"') } 'JSON booleans'
foreach ($invalid in '"essential":null','"extraParameter":123','"extraParameter":{}') {
    Assert-Rejected { Get-TestPlan $fixture.Replace('"essential":true',$invalid) } 'Invalid predial default step'
}
Assert-Rejected { Get-TestPlan $fixture.Replace('}]','},{"name":123,"enabled":false}]') } 'Invalid predial default step'
Assert-True ((Get-TestPlan $fixture.Replace('"essential":true','"extraParameter":null')).Dnc -eq 'DoNotCall') 'nullable extraParameter'
$dncJson = '[{"name":"DoNotCall","enabled":true,"essential":true}]'
foreach ($unsafe in @(
    '[{"name":"DoNotCall","enabled":true,}]'
    '[{"name":"DoNotCall","enabled":true},]'
    "[{'name':'DoNotCall','enabled':true}]"
    '[{"name":"DoNotCall",/*comment*/"enabled":true}]'
    '[{"name":"DoNotCall","enabled":"bad","enabled":true}]'
    '[{"name":"DoNotCall","enabled":true,"essential":null,"essential":false}]'
    '[{"name":"DoNotCall","enabled":false,"Enabled":true}]'
    '[{"name":"DoNotCall","enabled":false,"\u0065nabled":true}]'
    '[{"name":"DoNotCall","enabled":true,"extraParameter":"\uD800"}]'
    '[{"name":"DoNotCall","enabled":true,"extraParameter":"\uDC00"}]'
    '[{"name":"DoNotCall","enabled":true,"extraParameter":"\x20"}]'
    '[{"name":"DoNotCall","enabled":TRUE}]'
    '[{"name":"DoNotCall","enabled":true,"other":false}]'
    '[{"name":"DoNotCall","enabled":true}]junk'
    '[{"name":"DoNotCall","enabled":true},{"name":"Other","enabled":false,}]'
    ($dncJson + [char]160)
)) {
    Assert-Rejected { Get-TestPlan $fixture.Replace($dncJson,$unsafe) } 'Invalid predial default step'
}
$validJson = '[ { "Enabled" : true, "Name" : "Do\u004eotCall" }, {"name":"Other","enabled":false,"extraParameter":"\",}\\\/\uD83D\uDE00"} ]'
Assert-True ((Get-TestPlan $fixture.Replace($dncJson,$validJson)).Dnc -ceq 'DoNotCall') 'strict JSON escapes, casing and multiple steps'
Assert-Rejected { Get-TestPlan $fixture.Replace('"DoNotCall"','"Do\u0000NotCall"') } 'enabled DNC'
Assert-Rejected { Get-TestPlan $fixture.Replace('[PredialCheck]','[OtherCheck]') } 'Missing PredialCheck'
function Test-ManagerRoot {
    $script:aniServerBin = 'C:\Synthesys\Server\Bin'
    $manager = @{ExecutablePath='C:\Synthesys\Server\Bin\SynthesysCoreServices.exe';CreationDate=[datetime]::UtcNow.AddHours(-1)}
    $drives = @('C:')
    function Get-CimInstance($ClassName) {
        if ($ClassName -eq 'Win32_Process') { return $manager }
        foreach ($drive in $drives) { [pscustomobject]@{DeviceID=$drive;DriveType=3} }
    }
    function Invoke-CimMethod { return @{ReturnValue=0;Sid='S-1-5-18'} }
    function Confirm-AniInfIdentity($Path,$Service,$Sid,$Before) {
        if ($Sid -ne 'S-1-5-18' -or $Before -ne $manager.CreationDate.ToFileTimeUtc() -or
            $Path -ne $vars['Noetica.Inf']) { throw 'Wrong manager profile check.' }
        if ($stale) { throw 'Another Server root.' }
    }
    $stale = $false
    Confirm-AniManagerRoot
    $stale = $true
    Assert-Rejected { Confirm-AniManagerRoot } 'Another Server root'
    $drives += 'D:'
    Assert-Rejected { Confirm-AniManagerRoot } 'single C drive'
    $manager.ExecutablePath = 'C:\Previous\SynthesysCoreServices.exe'
    Assert-Rejected { Confirm-AniManagerRoot } 'one SynthesysCoreServices'
}
Test-ManagerRoot
function Test-TargetedRestart {
    function Confirm-AniManagerRoot {}
    $script:aniServerBin = Join-Path $dir 'LauncherBin'
    [void][IO.Directory]::CreateDirectory($script:aniServerBin)
    $script:aniVerifiedFiles = @{}
    foreach ($service in 'OutboundANIAPI','PredialCheckApi') {
        $app = Join-Path $dir $service
        [void][IO.Directory]::CreateDirectory($app)
        $dll = Join-Path $app "$service.dll"
        [IO.File]::WriteAllText($dll,'fixture')
        $script:aniVerifiedFiles[$service] = @{Path=$dll;Hash=(Get-FileHash -LiteralPath $dll).Hash}
        $port = if ($service -eq 'OutboundANIAPI') {8122} else {8120}
        $batch = Join-Path $script:aniServerBin "Start$service.bat"
        $good = 'cd "' + $app.Substring(2) + '"' + [Environment]::NewLine + 'start "' + $service + '" dotnet ' + $service + '.dll --urls "http://+:' + $port + '"'
        foreach ($bad in $good.Replace($app.Substring(2),'\Previous'),$good.Replace('.dll','Old.dll'),$good.Replace('http://+:','http://+:9'),($good + [Environment]::NewLine + 'exit')) {
            [IO.File]::WriteAllText($batch,$bad)
            Assert-Rejected { Confirm-AniLauncher $service $batch } 'Cannot verify Start'
        }
        [IO.File]::WriteAllText($batch,$good)
        Confirm-AniLauncher $service $batch
        $shim = Join-Path $app 'dotnet.cmd'
        [IO.File]::WriteAllText($shim,'fixture')
        Assert-Rejected { Confirm-AniLauncher $service $batch } 'Cannot verify Start'
        [IO.File]::Delete($shim)
        Assert-Rejected { Confirm-AniLauncher $service "C:\Previous\Start$service.bat" } 'Cannot verify Start'
    }
    $mockState = @{ Status='Running'; Requests=@(); Starts=0; Beat=0; Mode='healthy' }
    $launcher = 'C:\Synthesys\Bin\StartOther.bat'
    $title = 'OutboundANIAPI'
    function Get-ItemPropertyValue { return "$title,ANI,$launcher,30,Running" }
    function Start-Sleep {}
    function Get-ItemProperty {
        if ($mockState.Mode -eq 'missing') { return [pscustomobject]@{} }
        if ($mockState.Mode -ne 'frozen') { $mockState.Beat++ }
        if ($mockState.Mode -eq 'busy' -or ($mockState.Mode -eq 'late' -and $mockState.Beat -gt 2)) {
            return [pscustomobject]@{TOD=$mockState.Beat;Request='Another request'}
        }
        if ($mockState.Requests.Count -and $mockState.Mode -eq 'pending') {
            return [pscustomobject]@{TOD=42;Request=$mockState.Requests[-1]}
        }
        if ($mockState.Requests.Count -and $mockState.Mode -eq 'taken') { return [pscustomobject]@{TOD=42} }
        return [pscustomobject]@{TOD=$mockState.Beat}
    }
    function New-ItemProperty($Path,$Name,$Value) {
        if ($Name -ne 'Request') { throw 'Wrong control request.' }
        $mockState.Requests += $Value
        $mockState.Status = 'Stopped'
    }
    function Resolve-Targets($targets) {
        if ($targets.Count -eq 1 -and $targets[0] -eq 'PredialCheckApi') {
            return [pscustomobject]@{ Status=$mockState.Status; UUID='FAKE-CHECKER'; Name='PredialCheckApi' }
        }
        if ($targets.Count -ne 1 -or $targets[0] -ne 'OutboundANIAPI') { throw 'Wrong service target.' }
        [pscustomobject]@{ Status=$mockState.Status; UUID='FAKE-ANI'; Name='OutboundANIAPI' }
    }
    function Start-Target($target) {
        if ($target.UUID -ne 'FAKE-ANI' -or $target.Status -ne 'Stopped') { throw 'Unexpected start.' }
        $mockState.Starts++
    }
    function Get-CimInstance($ClassName,$Filter) {
        if ($Filter -ne 'ProcessId = 42') { throw 'Wrong process query.' }
        if ($mockState.Stuck) { return @{ProcessId=42} }
    }
    function Get-NetTCPConnection($State,$ErrorAction) {
        if ($State -or $ErrorAction -ne 'Stop') { throw 'Expected unfiltered query with terminating errors.' }
        if ($mockState.QueryFailed) { throw 'Listener enumeration failed.' }
        if (!$mockState.Empty) { [pscustomobject]@{LocalPort=8120;State='Listen'} }
    }
    Assert-Rejected { Restart-ManagedApi 'OutboundANIAPI' 42 } 'Conflicting Control Program launcher'
    Assert-Rejected { Restart-ManagedApi 'PredialCheckApi' 42 } 'Conflicting Control Program launcher'
    Assert-True ($mockState.Requests.Count -eq 0 -and !$mockState.Starts) 'reject wrong launcher before any control request'
    $launcher = 'C:\Previous\StartOutboundANIAPI.bat'
    Assert-Rejected { Restart-ManagedApi 'OutboundANIAPI' 42 } 'Cannot verify Start'
    Assert-True (!$mockState.Requests.Count) 'wrong launcher directory blocked before stop'
    $launcher = Join-Path $script:aniServerBin 'StartOutboundANIAPI.bat'
    Assert-True ((Get-ManagedApi 'OutboundANIAPI').UUID -eq 'FAKE-ANI') 'full path to the registered launcher'
    $launcher = 'StartOutboundANIAPI.bat'
    $title = 'OtherService'
    Assert-Rejected { Restart-ManagedApi 'OutboundANIAPI' 42 } 'Conflicting Control Program launcher'
    Assert-True (!$mockState.Requests.Count) 'alias conflicting with the batch window title is rejected before stop'
    $title = 'OutboundANIAPI'
    foreach ($mode in 'missing','frozen','busy','late') {
        $mockState.Mode = $mode
        $mockState.Beat = 0
        Assert-Rejected { Restart-ManagedApi 'OutboundANIAPI' 42 } 'heartbeat|request slot'
        Assert-True (!$mockState.Requests.Count -and !$mockState.Starts) "no stop with $mode Control Program"
    }
    foreach ($mode in 'pending','taken') {
        $mockState.Mode = $mode
        Assert-Rejected { Restart-ManagedApi 'OutboundANIAPI' 42 } 'Unconfirmed Stop:FAKE-ANI.*Control Program'
        Assert-Rejected { Restart-AniComponent 'OutboundANIAPI' @() $path @{} -Recovery } 'Unconfirmed Stop:FAKE-ANI'
        Assert-True ($mockState.Requests.Count -eq 1 -and !$mockState.Starts) "no duplicate stop or start while $mode"
        $script:aniOutstandingStop = $null
        $mockState.Requests = @()
        $mockState.Status = 'Running'
    }
    $mockState.Mode = 'healthy'
    Restart-ManagedApi 'OutboundANIAPI' 42
    Assert-True (($mockState.Requests -join ',') -eq 'Stop:FAKE-ANI' -and $mockState.Starts -eq 1) 'targeted restart'
    $mockState.Stuck = $true
    Assert-Rejected { Restart-ManagedApi 'OutboundANIAPI' 42 } 'Cannot confirm process exit'
    Assert-True ($mockState.Starts -eq 1) 'no duplicate start while the old process is still exiting'
    $mockState.Stuck = $false
    $mockState.QueryFailed = $true
    Assert-Rejected { Restart-ManagedApi 'OutboundANIAPI' 42 } 'Listener enumeration failed'
    Assert-True ($mockState.Starts -eq 1) 'no start on failed listener query'
    $mockState.QueryFailed = $false
    $mockState.Empty = $true
    Restart-ManagedApi 'OutboundANIAPI' 42
    Assert-True ($mockState.Starts -eq 2) 'successful empty listener query permits ANI startup'
    $mockState.Status = 'Starting'
    Assert-Rejected { Restart-ManagedApi 'OutboundANIAPI' } 'transitioning'
}
Test-TargetedRestart
$script:testBeat = 0
function Get-ItemProperty($Path) {
    if ($Path -ne $script:controlPanel) { throw 'Unexpected Control Program query.' }
    $script:testBeat++
    [pscustomobject]@{TOD=$script:testBeat}
}
function Test-AniInstallation {
    $good = "$dir\approved\OutboundANIAPI.dll"
    $old = "$dir\previous\OutboundANIAPI.dll"
    foreach ($file in $good,$old) {
        [void][IO.Directory]::CreateDirectory((Split-Path $file))
        [IO.File]::WriteAllText($file,'same contents')
    }
    $script:aniVerifiedFiles = @{OutboundANIAPI=@{Path=$good;Hash=(Get-FileHash -LiteralPath $good).Hash}}
    $loaded = $old
    $moduleName = 'OutboundANIAPI.dll'
    function Get-Process($Id,[switch]$Module) {
        if (!$Module -or $Id -ne 42) { throw 'Unexpected module query' }
        [pscustomobject]@{ModuleName=$moduleName;FileName=$loaded}
    }
    $hostProcess = @{ProcessId=42;Name='dotnet.exe'}
    Assert-Rejected { Confirm-AniLoadedFile OutboundANIAPI $hostProcess } 'does not match the verified installation'
    $loaded = $good
    Confirm-AniLoadedFile OutboundANIAPI $hostProcess
    [IO.File]::WriteAllText($good,'changed')
    Assert-Rejected { Confirm-AniLoadedFile OutboundANIAPI $hostProcess } 'does not match the verified installation'
    $moduleName = 'PredialCheckApi.dll'
    $loaded = "$dir\approved\$moduleName"
    $exe = "$dir\approved\PredialCheckApi.exe"
    $other = "$dir\previous\PredialCheckApi.exe"
    foreach ($file in $loaded,$exe,$other) { [IO.File]::WriteAllText($file,'fixture') }
    $script:aniVerifiedFiles.PredialCheckApi = @{Path=$loaded;Hash=(Get-FileHash -LiteralPath $loaded).Hash}
    $apphost = @{ProcessId=42;Name='PredialCheckApi.exe';ExecutablePath=$exe}
    Confirm-AniLoadedFile PredialCheckApi $apphost
    foreach ($invalidPath in @($null,$other)) {
        $apphost.ExecutablePath = $invalidPath
        Assert-Rejected { Confirm-AniLoadedFile PredialCheckApi $apphost } 'Unexpected PredialCheckApi executable path'
    }
}
Test-AniInstallation
function Test-ServerSelection {
    # Exercise the actual Windows timestamp API without modifying any key.
    $software = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software')
    try {
        $time = Get-AniRegistryWriteTime $software
        Assert-True ($time -gt 0 -and $time -le [datetime]::UtcNow.ToFileTimeUtc()) 'native registry timestamp in FILETIME units'
    } finally { $software.Dispose() }
    $rootKey = [pscustomobject]@{Changed=1;Children=@{};Server=$null}
    $node = $rootKey
    foreach ($part in 'SOFTWARE','Noetica','Synthesys',$null) {
        $node | Add-Member ScriptMethod Dispose {}
        $node | Add-Member ScriptMethod OpenSubKey { param($name) return $this.Children[$name] }
        $node | Add-Member ScriptMethod GetValue { return $this.Server }
        if ($part) {
            $node.Children[$part] = [pscustomobject]@{Changed=1;Children=@{};Server=$null}
            $node = $node.Children[$part]
        }
    }
    function Get-AniRegistryWriteTime($Key) { return $Key.Changed }
    $node.Server = 'C:\Synthesys\'
    Assert-True ((Read-AniServerValue $rootKey 10) -ceq $node.Server) 'unchanged registry path before startup'
    foreach ($nodeTime in 0,10,11) {
        $node.Changed = $nodeTime
        Assert-Rejected { Read-AniServerValue $rootKey 10 } 'startup Server selection'
    }
    $node.Server = $null
    Assert-Rejected { Read-AniServerValue $rootKey 10 } 'startup Server selection'
    $parentKey = $rootKey.Children.SOFTWARE.Children.Noetica
    $parentKey.Children.Clear()
    $parentKey.Changed = 11
    Assert-Rejected { Read-AniServerValue $rootKey 10 } 'startup Server selection'
    $parentKey.Changed = 1
    Assert-True ($null -eq (Read-AniServerValue $rootKey 10)) 'long absent user override permits machine fallback'
}
Test-ServerSelection
function Test-PhUtilIdentity {
    # Real Windows file IDs, fake API owners and registry values.
    $primary = "$dir\primary\"
    $copy = "$dir\copy\"
    foreach ($root in $primary,$copy) {
        [void][IO.Directory]::CreateDirectory($root+'etc')
        [IO.File]::WriteAllText($root+'etc\synthesys.inf','identical')
    }
    $local = $primary+'etc\synthesys.inf'
    $shareState = [pscustomobject]@{Changed=1;Path=$primary;Live=$primary}
    $shareState | Add-Member ScriptMethod GetValue { return ,([string[]]@('Type=0',("Path="+$this.Path))) }
    $shareState | Add-Member ScriptMethod Dispose {}
    function Get-AniShareKey { return $shareState }
    function Get-AniRegistryWriteTime($Key) { return $Key.Changed }
    function Get-SmbShare($Name) {
        if ($Name -ne 'Synthesys') { throw 'Unexpected share' }
        [pscustomobject]@{Path=$shareState.Live}
    }
    $unc = '\\localhost\Synthesys\'
    Confirm-AniStartupPath $local $unc 10
    $shareState.Changed = 11
    Assert-Rejected { Confirm-AniStartupPath $local $unc 10 } 'share history'
    $shareState.Changed = 1
    $shareState.Live = $copy
    Assert-Rejected { Confirm-AniStartupPath $local $unc 10 } 'share mapping'
    $shareState.Path = $copy
    Assert-Rejected { Confirm-AniStartupPath $local $unc 10 } 'startup location'
    Assert-Rejected { Confirm-AniStartupPath $local '\\remote-host\Synthesys\' 10 } 'share host'
    $userPaths = @{}
    $machine = $primary
    function Get-NetTCPConnection($LocalPort,$State) {
        if ($LocalPort -notin 8120,8122 -or $State -ne 'Listen') { throw 'Wrong listener query' }
        [pscustomobject]@{OwningProcess=$LocalPort}
    }
    function Get-CimInstance($ClassName,$Filter) {
        if ($Filter -eq 'ProcessId = 8122') { return @{Name='dotnet.exe';CommandLine='dotnet OutboundANIAPI.dll';Id=22;ProcessId=8122} }
        if ($Filter -eq 'ProcessId = 8120') { return @{Name='PredialCheckApi.exe';Id=20;ProcessId=8120} }
        throw 'Wrong process query'
    }
    function Confirm-AniLoadedFile {}
    function Invoke-CimMethod($InputObject,$MethodName) {
        if ($MethodName -ne 'GetOwnerSid') { throw 'Wrong owner query' }
        return @{ReturnValue=0;Sid="S-1-5-$($InputObject.Id)"}
    }
    $selection = @{User=1;Machine=1}
    function Get-AniRegistryServer($Sid,$Before) {
        $time = if ($Sid) { $selection.User } else { $selection.Machine }
        if ($Before -and $time -ge $Before) { throw 'Registry selection changed' }
        if (!$Sid) { return $machine }
        return $userPaths[$Sid]
    }
    $selection.Machine = 11
    Assert-Rejected { Confirm-AniInfIdentity $local $checkService -Before 10 } 'startup registry selection'
    $userPaths['S-1-5-20'] = $primary
    Assert-True ((Confirm-AniInfIdentity $local $checkService -Before 10) -eq 'S-1-5-20') 'stable user override ignores unused machine path'
    $selection.User = 11
    Assert-Rejected { Confirm-AniInfIdentity $local $checkService -Before 10 } 'startup registry selection'
    $userPaths.Clear()
    $selection.Machine = 1
    Assert-Rejected { Confirm-AniInfIdentity $local $checkService -Before 10 } 'startup registry selection'
    $selection.User = 1
    $accounts = Get-AniInfOwners $local
    Assert-True ($accounts.OutboundANIAPI -eq 'S-1-5-22' -and $accounts.PredialCheckApi -eq 'S-1-5-20') 'both API owners use machine fallback'
    foreach ($service in $aniService,$checkService) {
        $userPaths[$accounts[$service]] = $copy
        Assert-Rejected { Get-AniInfOwners $local } "PhUtil INF for $service"
        $userPaths.Clear()
    }
    $machine = $copy
    $userPaths['S-1-5-22'] = $primary
    $userPaths['S-1-5-20'] = $primary
    Assert-True ((Get-AniInfOwners $local).Count -eq 2) 'per-user settings take precedence'
    foreach ($bad in '',$primary.TrimEnd('\'),"$dir\missing\") {
        $userPaths['S-1-5-22'] = $bad
        Assert-Rejected { Get-AniInfOwners $local } 'PhUtil INF for OutboundANIAPI'
    }
    [void][IO.Directory]::CreateDirectory("$dir\alias\etc")
    $aliasFile = "$dir\alias\etc\synthesys.inf"
    [void](New-Item -ItemType HardLink -Path $aliasFile -Target $local)
    $userPaths['S-1-5-22'] = "$dir\alias\"
    Assert-True ((Get-AniInfOwners $local).Count -eq 2) 'file identity permits alternate path to same file'
    # Simulate a path alias going stale across a swap (the shared writer itself rejects hard links).
    [IO.File]::WriteAllText("$dir\stage.inf",'identical')
    [IO.File]::Replace("$dir\stage.inf",$local,"$dir\previous.inf")
    Assert-Rejected { Get-AniInfOwners $local } 'PhUtil INF for OutboundANIAPI'
}
Test-PhUtilIdentity
$script:fakePid = 42
function Get-AniApiProcess($Service) {
    [pscustomobject]@{Sid='S-1-5-18';ProcessId=$script:fakePid}
}
function Confirm-AniInfIdentity($Path,$Service,$Sid) { return 'S-1-5-18' }
[IO.File]::WriteAllBytes($path,$latin.GetBytes($fixture))
Assert-True ([Linq.Enumerable]::SequenceEqual((Read-AniTargetInf $path),$latin.GetBytes($fixture))) 'Windows profile agrees on DB settings'
function Test-AniTenantHeader {
    $inputs = $vars.Clone()
    $headerPath = Join-Path $dir 'tenant-header.inf'
    foreach ($invalid in 'Sample Tenant','sample/tenant',('T' + [char]233),('a' * 129)) {
        $inputs['Octopus.Deployment.Tenant.Name'] = $invalid
        $bytes = $latin.GetBytes($fixture.Replace('TenantName=Sample',"TenantName=$invalid"))
        Assert-Rejected { New-AniPlan $inputs $bytes } 'Invalid TenantName for x-tenant-id'
    }
    $inputs['Octopus.Deployment.Tenant.Name'] = 'Sample Tenant'
    $inputs['Tenant.Tenant'] = 'sample/tenant'
    Assert-Rejected { New-AniPlan $inputs ($latin.GetBytes($fixture.Replace('Sample','sample/tenant'))) } 'Invalid TenantName for x-tenant-id'
    foreach ($valid in 'Z',('Tenant-1._' + ('a' * 118)),'','   ',$null) {
        $inputs['Tenant.Tenant'] = $valid
        $line = if ($null -eq $valid) { '' } else { "TenantName=$valid" }
        [IO.File]::WriteAllBytes($headerPath,$latin.GetBytes($fixture.Replace('TenantName=Sample',$line)))
        $plan = New-AniPlan $inputs (Read-AniTargetInf $headerPath)
        Assert-True ($plan.Register -and $plan.RestartAni) 'valid tenant identifier or blank-name fallback'
    }
    [IO.File]::WriteAllBytes($headerPath,$latin.GetBytes($fixture.Replace('TenantName=Sample','TenantName="Sample"')))
    Assert-Rejected { Read-AniTargetInf $headerPath } 'effective .*TenantName'
}
Test-AniTenantHeader
function Get-ManagedApi($Name) { @{Status='Running'} }
$script:owners = @(42,42)
$script:hostNameForTest = 'PredialCheckApi'
$script:checkerStart = [datetime]::UtcNow.AddHours(1)
function Get-NetTCPConnection($LocalPort,$State) {
    if ($LocalPort -ne 8120 -or $State -ne 'Listen') { throw 'Unexpected listener query' }
    foreach ($owner in $script:owners) { [pscustomobject]@{OwningProcess=$owner} }
}
function Get-Process($Id) {
    if ($Id -ne 42) { throw 'Unknown process' }
    [pscustomobject]@{ProcessName=$script:hostNameForTest;StartTime=$script:checkerStart}
}
Assert-True ((Get-CheckerStartTime) -eq $script:checkerStart.ToFileTimeUtc()) 'single listener owner on IPv4 and IPv6'
$script:owners = @()
Assert-Rejected { Get-CheckerStartTime } 'process start time'
$script:owners = @(42,43)
Assert-Rejected { Get-CheckerStartTime } 'process start time'
$script:owners = @(42)
$script:hostNameForTest = 'Unexpected'
Assert-Rejected { Get-CheckerStartTime } 'process start time'
$script:hostNameForTest = 'dotnet'
Assert-Rejected { Confirm-CheckerBaseline "$dir\missing.inf" } 'INF change time'
function Restart-ManagedApi($Name) {
    $script:fakePid++
    $script:restarts += $Name
    if ($Name -eq 'PredialCheckApi') { $script:liveNames = @('DoNotCall','OutboundANI') }
}
function Test-NetConnection { return $true }
function Test-Install {
    param($Inputs,$Phase)
    # Direct all filesystem access to fixtures or use an isolated mocked file check.
    function Test-Path($LiteralPath,$PathType) { return $LiteralPath -notlike "*\$missingFile" }
    function Get-FileHash($LiteralPath,$Algorithm) {
        $leaf = [IO.Path]::GetFileName($LiteralPath)
        if ($leaf -eq $badFile) { return @{Hash='invalid'} }
        return @{Hash=$hashes[$leaf]}
    }
    function Read-AniTargetInf { return ,$latin.GetBytes($fixture) }
    function Confirm-PredialMigration { throw 'Reached migration check' }
    Invoke-AniTarget $Phase $Inputs $approvedPackages
}
$hashes=@{
    'OutboundANIAPI.dll'='327E886716F5F9CD4362821538CC175C81773F1030AD26074CD8E02BE3098EA8'
    'PredialCheckApi.dll'='265D05D84EB0B951772738BFC0D2583DC638775E5E8148B66C9F16851C4E8A1A'
    'PredictiveDialler.exe'='C5AB53EB6DFF7E19863DA12151AF1335B1F5E1DF70E8EA9F2FE66D37B8FFAE05'
}
foreach ($phase in 'Preflight','Configure') {
    $missingFile=$badFile=''
    $wrong = $vars.Clone()
    $wrong['Noetica.ServerBinRoot'] = 'C:\Previous\Bin'
    Assert-Rejected { Test-Install $wrong $phase } 'Noetica.ServerBinRoot'
    Assert-Rejected { Test-Install $vars $phase } 'Reached migration check'
    foreach($fileName in $hashes.Keys) {
        $badFile=$fileName
        Assert-Rejected { Test-Install $vars $phase } 'Version check failed'
        $badFile=''
        $missingFile=$fileName
        Assert-Rejected { Test-Install $vars $phase } 'Missing .*Use the separate'
        $missingFile=''
    }
    $hashes['PredictiveDialler.exe']='C40CC9CFE823B6664058BF00FEFAB299F14682CC3BD4C7AB7A106C86DEDA4F9B'
    Assert-Rejected { Test-Install $vars $phase } 'Reached migration check'
    $hashes['PredictiveDialler.exe']='C5AB53EB6DFF7E19863DA12151AF1335B1F5E1DF70E8EA9F2FE66D37B8FFAE05'
    $wrong=$vars.Clone()
    $wrong['OutboundANI.AniRelease']='2611.13109.01,9999.9.9'
    Assert-Rejected { Test-Install $wrong $phase } 'Only reviewed'
}
# A second reviewed release can be added in the catalogue and scoped Octopus list together.
$approvedPackages.OutboundANIAPI | Add-Member -MemberType NoteProperty -Name '2612.0001.01' -Value ('A'*64)
$hashes['OutboundANIAPI.dll']='A'*64
Assert-Rejected { Test-Install $vars Configure } 'Version check failed'
$extra=$vars.Clone()
$extra['OutboundANI.AniRelease']='2611.13109.01, 2612.0001.01'
Assert-Rejected { Test-Install $extra Configure } 'Reached migration check'
function Start-Sleep {}
function Invoke-RestMethod($Uri) {
    switch -Regex ($Uri) {
        '/ping$' { return @{payload=@{version='1';name='OutboundANIAPI'}} }
        '/names$' { return ,$script:liveNames }
        '/health/services$' {
            $services = @(@{name='OutboundANI';available=$script:healthy},@{name='DoNotCall';available=$true})
            if ($script:liveNames -ccontains 'DncAPI') { $services += @{name='DncAPI';available=$script:aliasHealthy} }
            return @{services=$services}
        }
        default { throw 'Unexpected URL' }
    }
}
function Test-DncResponses {
    function Invoke-RestMethod { return @{services=$responses} }
    $responses=@()
    Assert-Rejected { Confirm-DncAvailability DncAPI } 'registration'
    foreach ($state in $false,'true',$null) {
        $responses=@(@{name='DncAPI';available=$state})
        Assert-Rejected { Confirm-DncAvailability DncAPI } 'unavailable'
    }
    $responses=@(@{name='DncAPI';available=$true})
    Confirm-DncAvailability DncAPI
    $responses+=$responses
    Assert-Rejected { Confirm-DncAvailability DncAPI } 'registration'
}
Test-DncResponses
$script:healthy = $true
$script:restarts = @()
[IO.File]::WriteAllBytes($path,$latin.GetBytes($fixture))
$priorBytes=[IO.File]::ReadAllBytes($path)
$previewPlan=New-AniPlan $vars $priorBytes
$plannedBytes=Get-AniUpdate $previewPlan $path $priorBytes
Assert-True ([IO.File]::ReadAllText($path,$latin) -ceq $fixture -and $plannedBytes.Length -gt $priorBytes.Length) 'preflight only plans in memory'
[IO.File]::AppendAllText($path,'concurrent')
Assert-Rejected { Get-AniUpdate $previewPlan $path $priorBytes } 'changed during planning'
Assert-True ([IO.File]::ReadAllText($path,$latin).EndsWith('concurrent')) 'preserve concurrent edit'
[IO.File]::WriteAllBytes($path,$priorBytes)
function Invoke-TestConfiguration {
    $before = [IO.File]::ReadAllBytes($path)
    $plan = New-AniPlan $vars $before
    Invoke-AniConfiguration $path $plan $before
}
function Test-IdleBeforeWrite {
    $state = @{Writes=0;Stops=0}
    function Get-ItemProperty { [pscustomobject]@{TOD=1} }
    function Save-AniBackup { $state.Writes++ }
    function Restart-ManagedApi { $state.Stops++ }
    Assert-Rejected { Invoke-TestConfiguration } 'heartbeat'
    Assert-True (!$state.Writes -and !$state.Stops -and
        [Linq.Enumerable]::SequenceEqual($priorBytes,[IO.File]::ReadAllBytes($path))) 'no mutation or service stop on a stale Control Program'
}
Test-IdleBeforeWrite
# The live service names and health stay the same after a pending DNC policy edit.
$pending = $fixture.Replace('"essential":true','"essential":false')
[IO.File]::WriteAllBytes($path,$latin.GetBytes($pending))
$script:checkerStart = [datetime]::UtcNow.AddHours(-1)
Assert-Rejected { Confirm-CheckerBaseline $path } 'INF changed since'
Assert-Rejected { Invoke-TestConfiguration } 'INF changed since'
Assert-True ($script:restarts.Count -eq 0 -and [IO.File]::ReadAllText($path,$latin) -ceq $pending) 'pending DNC change blocks before mutation'
# Simulate a replacement that preserves both ordinary timestamps. Check real NTFS metadata.
[IO.File]::SetCreationTimeUtc($path,$script:checkerStart.AddDays(-1))
[IO.File]::SetLastWriteTimeUtc($path,$script:checkerStart.AddDays(-1))
Assert-Rejected { Confirm-CheckerBaseline $path } 'INF changed since'
$script:checkerStart = [datetime]::UtcNow.AddHours(1)
Assert-True ((Confirm-CheckerBaseline $path) -eq $script:checkerStart.ToFileTimeUtc()) 'established nonessential policy is supported'
[IO.File]::WriteAllBytes($path,$priorBytes)
function Test-CheckerReplacement {
    $script:startQueries = 0
    function Get-CheckerStartTime {
        $script:startQueries++
        return $script:checkerStart.AddSeconds($script:startQueries).ToFileTimeUtc()
    }
    Assert-Rejected { Invoke-TestConfiguration } 'Checker process changed'
    Assert-True ($script:restarts -notcontains 'PredialCheckApi' -and [IO.File]::ReadAllText($path,$latin) -ceq $fixture) 'checker replacement stops restart and restores INF'
}
Test-CheckerReplacement
function Test-IndependentChecker($Scenario) {
    $testPath = Join-Path $dir "independent-$Scenario.inf"
    [IO.File]::WriteAllBytes($testPath,$priorBytes)
    $state = @{Names=@('DoNotCall');Calls=@();Probes=0}
    function Restart-ManagedApi($Name) {
        $script:fakePid++
        $state.Calls += $Name
        if ($state.Calls.Count -eq 1 -and $Scenario -eq 'reloaded') {
            # An external restart reads the temporary INF before ANI is ready.
            $settings = Get-Settings ([IO.File]::ReadAllBytes($testPath))
            $state.Names += $settings.PredialCheck.Service2.Split(',')[0]
        }
    }
    function Invoke-RestMethod($Uri) {
        if ($Uri -eq "$aniPath/ping") {
            if ($state.Calls.Count -eq 1) { throw 'ANI starting' }
            return @{payload=@{version='1';name='OutboundANIAPI'}}
        }
        if ($Uri -eq "$checker/plugins/names") {
            $state.Probes++
            if ($Scenario -eq 'offline') { throw 'No checker response' }
            return ,$state.Names
        }
        throw 'Unexpected request.'
    }
    $message = ''
    try { Invoke-AniConfiguration $testPath $previewPlan $priorBytes }
    catch { $message = $_.Exception.Message }
    Assert-True ($message -match 'ping validation failed.*Original INF verified' -and
        [Linq.Enumerable]::SequenceEqual($priorBytes,[IO.File]::ReadAllBytes($testPath))) "restore disk after failed ANI startup for $Scenario"
    Assert-True ($state.Probes -eq 1 -and ($state.Calls -join ',') -ceq 'OutboundANIAPI,OutboundANIAPI') "verify checker without restarting it for $Scenario"
    if ($Scenario -eq 'unchanged') {
        Assert-True ($message -notmatch 'manual recovery') 'original registration set verified'
    } else {
        Assert-True ($message -match 'temporary ANI registration.*manual recovery of PredialCheckApi\.') "flag independent checker for $Scenario"
    }
}
foreach ($scenario in 'reloaded','offline','unchanged') { Test-IndependentChecker $scenario }
$realAniHealth = (Get-Command Confirm-AniHealth).ScriptBlock
function Test-AniRecovery($Scenario) {
    $testPath = Join-Path $dir "rollback-$Scenario.inf"
    [IO.File]::WriteAllBytes($testPath,$priorBytes)
    $competing = $latin.GetBytes($fixture + 'competing-edit')
    $calls = [Collections.Generic.List[string]]::new()
    function Restart-ManagedApi($Name) {
        $script:fakePid++
        $calls.Add($Name)
        if ($calls.Count -le 2) {
            # A competing editor must not change the INF while either API reloads it.
            try { [IO.File]::Open($testPath,'Open','Write','ReadWrite').Dispose() }
            catch [IO.IOException] { return }
            throw "INF was writable during $Name restart."
        }
        if (![Linq.Enumerable]::SequenceEqual($priorBytes,[IO.File]::ReadAllBytes($testPath))) {
            throw 'Recovery used the wrong settings.'
        }
        if ($Scenario -eq 'restartFailure' -and $Name -eq 'OutboundANIAPI') { throw 'Fake control timeout.' }
        if ($Scenario -eq 'restored') {
            # A writer cannot replace verified settings between recovery restarts.
            try { [IO.File]::WriteAllBytes($testPath,$competing) } catch [IO.IOException] { return }
            throw 'Recovery allowed an edit.'
        }
    }
    function Confirm-AniRegistration {
        # This edit occurs after the guarded ANI ping and before the checker restart.
        if ($Scenario -eq 'beforeChecker') { [IO.File]::WriteAllBytes($testPath,$competing) }
    }
    $checkerProbes = [Collections.Generic.List[int]]::new()
    $pingProbes = [Collections.Generic.List[int]]::new()
    function Invoke-RestMethod($Uri) {
        if ($Uri -eq "$checker/plugins/names" -and $Scenario -eq 'beforeChecker') { return ,@('DoNotCall') }
        try { [IO.File]::Open($testPath,'Open','Write','ReadWrite').Dispose() }
        catch [IO.IOException] {
            if ($Uri -eq "$aniPath/ping") {
                $pingProbes.Add($calls.Count)
                if ($Scenario -eq 'unconfigured' -and $calls.Count -eq 3) { throw 'Original settings lack a provider key.' }
                return @{payload=@{version='1';name='OutboundANIAPI'}}
            }
            if ($Uri -ne "$checker/plugins/names") { throw 'Unexpected checker probe.' }
            $checkerProbes.Add($calls.Count)
            if ($Scenario -eq 'wrongNames' -and $calls.Count -eq 2) { return ,@('DoNotCall') }
            if ($calls.Count -eq 2) { return ,@('DoNotCall','OutboundANI') }
            return ,@('DoNotCall')
        }
        throw 'API loaded settings without the INF lock.'
    }
    function Confirm-AniHealth($Plan,[switch]$DirectOnly) {
        if ($DirectOnly) { & $realAniHealth -DirectOnly; return }
        switch ($Scenario) {
            'afterChecker' { [IO.File]::WriteAllBytes($testPath,$competing) }
            'lateEdit' { [IO.File]::WriteAllBytes($testPath,$competing); return }
            'restored' { [IO.File]::WriteAllBytes($testPath,$priorBytes) }
            'missing' { [IO.File]::Delete($testPath) }
        }
        throw 'Original health failure.'
    }
    $message = ''
    try { Invoke-AniConfiguration $testPath $previewPlan $priorBytes }
    catch { $message = $_.Exception.Message }
    Assert-True ($message -and $message -notmatch 'TestSecretOnly|competing-edit') "safe error for $Scenario"
    $both = 'OutboundANIAPI,PredialCheckApi'
    if ($Scenario -in 'beforeChecker','afterChecker','lateEdit') {
        $expected = if ($Scenario -eq 'beforeChecker') { 'OutboundANIAPI' } else { $both }
        $failure = switch ($Scenario) {
            'beforeChecker' { 'INF changed before checker restart' }
            'afterChecker' { 'Original health failure' }
            'lateEdit' { 'INF changed during service validation' }
        }
        Assert-True ($message.Contains($failure) -and $message.Contains('Rollback conflict')) "preserve both failures for $Scenario"
        Assert-True ($message.Contains("manual recovery of $($expected.Replace(',',', ')).") -and ($calls -join ',') -ceq $expected) "only touched services for $Scenario"
        Assert-True ([Linq.Enumerable]::SequenceEqual($competing,[IO.File]::ReadAllBytes($testPath))) "preserve competing bytes for $Scenario"
        return
    }
    if ($Scenario -eq 'wrongNames') {
        Assert-True ($message.Contains('expected registrations after restart') -and $checkerProbes.Count -eq 13 -and $checkerProbes[-1] -eq 4) 'checker readiness timeout and recovery'
    } else {
        Assert-True ($message.Contains('Original health failure')) "preserve original error for $Scenario"
    }
    if ($Scenario -eq 'missing') {
        Assert-True ($message -match 'Rollback write failed.*Cannot verify.*manual recovery of OutboundANIAPI, PredialCheckApi' -and ($calls -join ',') -ceq $both) 'no restart on unreadable INF'
        return
    }
    Assert-True (($calls -join ',') -ceq "$both,$both" -and [Linq.Enumerable]::SequenceEqual($priorBytes,[IO.File]::ReadAllBytes($testPath))) "recover both services against original bytes for $Scenario"
    if ($Scenario -ne 'wrongNames') {
        Assert-True (($checkerProbes -join ',') -eq '2,4') "checker confirms registrations under lock for $Scenario"
    }
    if ($Scenario -eq 'restartFailure') {
        Assert-True ($message -match 'Recovery restart failed for OutboundANIAPI.*Fake control timeout.*manual recovery of OutboundANIAPI\.') 'name only failed recovery and continue with checker'
    } elseif ($Scenario -eq 'unconfigured') {
        Assert-True ($pingProbes.Count -eq 13 -and $message -match 'ping validation failed.*manual recovery of OutboundANIAPI\.') 'failed ANI recovery ping does not skip checker recovery'
    } else {
        Assert-True (($pingProbes -join ',') -eq '1,3') "direct pings under lock on registration and recovery for $Scenario"
        Assert-True ($message.Contains('Original INF verified') -and !$message.Contains('manual recovery')) "verified recovery for $Scenario"
    }
}
foreach ($scenario in 'beforeChecker','afterChecker','lateEdit','missing','restored','restartFailure','normal','wrongNames','unconfigured') {
    Test-AniRecovery $scenario
}
# Simulate drift after planning but before the checker restart.
$script:liveNames = @('DoNotCall','DncAPI')
Assert-Rejected { Invoke-AniConfiguration $path $previewPlan $priorBytes } 'registrations differ'
Assert-True ($script:restarts -notcontains 'PredialCheckApi' -and [IO.File]::ReadAllText($path,$latin) -ceq $fixture) 'registration drift restores INF without checker restart'
$script:liveNames = @('DoNotCall')
[void]$script:campaigns.Rows.Add($template)
Assert-Rejected { Invoke-AniConfiguration $path $previewPlan $priorBytes } 'activate a stored OB ANI campaign'
Assert-True ($script:restarts -notcontains 'PredialCheckApi' -and [IO.File]::ReadAllText($path,$latin) -ceq $fixture) 'late campaign edit blocks checker restart'
$script:campaigns.Clear()
$script:restarts = @()
Invoke-TestConfiguration
$written = [IO.File]::ReadAllText($path,$latin)
function Test-UnchangedAniProcess {
    $testPath = Join-Path $dir 'unchanged-process.inf'
    $original = $latin.GetBytes($written)
    [IO.File]::WriteAllBytes($testPath,$original)
    $inputs = $vars.Clone()
    $inputs['OutboundANI.ApiKey'] = 'DummyRotation'
    $rotation = New-AniPlan $inputs $original
    $state = @{Attempts=0}
    function Restart-ManagedApi($Name) { $state.Attempts++ }
    Assert-Rejected { Invoke-AniConfiguration $testPath $rotation $original } 'listener process did not change.*Original INF verified.*listener process did not change.*manual recovery of OutboundANIAPI'
    Assert-True ($state.Attempts -eq 2 -and [Linq.Enumerable]::SequenceEqual($original,[IO.File]::ReadAllBytes($testPath))) 'unchanged listener fails key rotation and recovery with original bytes restored'
    Assert-Rejected { Restart-AniComponent 'PredialCheckApi' @('DoNotCall') $testPath @{PredialCheckApi='S-1-5-18'} } 'listener process did not change'
    Assert-Rejected { Restart-AniComponent 'PredialCheckApi' @('DoNotCall') $testPath @{PredialCheckApi='S-1-5-18'} -Recovery } 'listener process did not change'
}
Test-UnchangedAniProcess
function Test-StoppedAniRecovery {
    $fixtureState = @{Port=8120;Starts=0;Reads=0}
    function Get-ManagedApi($Name) { @{Status='Stopped';UUID='FAKE-CHECKER'} }
    function Get-NetTCPConnection($State,$ErrorAction) {
        if ($State -or $ErrorAction -ne 'Stop') { throw 'Expected unfiltered query with terminating errors.' }
        if ($fixtureState.QueryFailed) { throw 'Listener enumeration failed.' }
        if ($fixtureState.Port) { [pscustomobject]@{LocalPort=$fixtureState.Port;State='Listen'} }
        [pscustomobject]@{LocalPort=8120;State='TimeWait'}
    }
    function Get-AniApiProcess($Service) {
        if (!$fixtureState.Starts) { throw 'No process running.' }
        $fixtureState.Reads++
        if ($fixtureState.Reads -le 45) { throw 'Preloading pipelines.' }
        [pscustomobject]@{Sid='S-1-5-18';ProcessId=55}
    }
    function Start-Target($target) {
        if ($target.UUID -ne 'FAKE-CHECKER') { throw 'Unexpected start.' }
        $fixtureState.Starts++
    }
    function Confirm-CheckerRegistrations($Expected) {
        if ($Expected -ne 'DoNotCall') { throw 'Incorrect recovery registrations.' }
    }
    $original = [IO.File]::ReadAllBytes($path)
    $accounts = @{PredialCheckApi='S-1-5-18'}
    $plan = @{ExistingNames=@('DoNotCall')}
    $report = Restore-AniConfiguration $path $original $original @('PredialCheckApi') $plan $accounts
    Assert-True (!$fixtureState.Starts -and $report -match 'manual recovery of PredialCheckApi') 'blocked stopped checker recovery with an occupied port'
    $fixtureState.QueryFailed = $true
    $report = Restore-AniConfiguration $path $original $original @('PredialCheckApi') $plan $accounts
    Assert-True (!$fixtureState.Starts -and $report -match 'Listener enumeration failed.*manual recovery') 'failed listener query blocks recovery'
    $fixtureState.QueryFailed = $false
    $fixtureState.Port = $null
    $report = Restore-AniConfiguration $path $original $original @('PredialCheckApi') $plan $accounts
    Assert-True ($fixtureState.Starts -eq 1 -and $fixtureState.Reads -eq 47 -and $report -notmatch 'manual recovery') 'empty listener query allows recovery and slow checker preload'
}
Test-StoppedAniRecovery
function Test-StaleApiShare($Phase) {
    $testPath = Join-Path $dir "stale-$Phase.inf"
    $original = $latin.GetBytes($written)
    [IO.File]::WriteAllBytes($testPath,$original)
    $inputs = $vars.Clone()
    $inputs['OutboundANI.ApiKey'] = 'DummyRotation'
    $rotation = New-AniPlan $inputs $original
    $state = @{Restarts=0}
    function Restart-ManagedApi { $state.Restarts++ }
    function Confirm-AniInfIdentity($Path,$Service,$Sid) {
        if ($Service -eq 'OutboundANIAPI' -and ($Phase -eq 'before' -or
            ![Linq.Enumerable]::SequenceEqual($original,[IO.File]::ReadAllBytes($Path)))) {
            throw 'Different PhUtil INF'
        }
        return 'S-1-5-18'
    }
    $reason = if ($Phase -eq 'after') { 'Different PhUtil INF.*manual recovery of OutboundANIAPI' } else { 'Different PhUtil INF' }
    Assert-Rejected { Invoke-AniConfiguration $testPath $rotation $original } $reason
    Assert-True ($state.Restarts -eq 0 -and [Linq.Enumerable]::SequenceEqual($original,[IO.File]::ReadAllBytes($testPath))) "no service restart on identity mismatch $Phase replacement"
}
Test-StaleApiShare before
Test-StaleApiShare after
function Test-PendingProviderUrl {
    # Simulate an already-enabled tenant with the approved URL still cached.
    # A key rotation followed by failed validation must never reach a restart
    # that would load an unapproved URL from the old bytes during rollback.
    $testPath = Join-Path $dir 'pending-provider.inf'
    $approved = $vars['OutboundANI.ServiceURL']
    $inputs = $vars.Clone()
    $inputs['OutboundANI.ApiKey'] = 'DummyRotation'
    $state = @{Cached=$approved;Restarts=0;Writes=0}
    function Restart-ManagedApi($Name) {
        $script:fakePid++
        $state.Restarts++
        $state.Cached = (Get-Settings ([IO.File]::ReadAllBytes($testPath))).OutboundANI.ServiceURL
    }
    function Save-AniBackup { $state.Writes++ }
    function Confirm-AniHealth($Plan,[switch]$DirectOnly) {
        if (!$DirectOnly) { throw 'Forced final validation failure.' }
    }
    foreach ($pendingUrl in 'https://staging.invalid/assignment/batch',"${approved}?different=1",$approved.ToUpperInvariant()) {
        $original = $latin.GetBytes($written.Replace($approved,$pendingUrl))
        [IO.File]::WriteAllBytes($testPath,$original)
        Assert-Rejected {
            $rotation = New-AniPlan $inputs $original
            Invoke-AniConfiguration $testPath $rotation $original
        } 'Unapproved existing OutboundANI ServiceURL'
        Assert-True ($state.Writes -eq 0 -and $state.Restarts -eq 0 -and $state.Cached -ceq $approved -and
            [Linq.Enumerable]::SequenceEqual($original,[IO.File]::ReadAllBytes($testPath))) 'pending provider URL blocks before backup, write and restart'
    }
    $blankUrl = New-AniPlan $inputs ($latin.GetBytes($written.Replace($approved,'')))
    Assert-True ($blankUrl.Values['OutboundANI|ServiceURL'] -ceq $approved) 'blank provider URL can be initialized'
}
Test-PendingProviderUrl
function Test-AniFirstPing([switch]$FailRecovery) {
    # Rotate an existing key. Exercise the real ping retry loop on both the
    # forward restart and the recovery restart after a final health failure.
    $testPath = Join-Path $dir "first-ping-$FailRecovery.inf"
    $original = $latin.GetBytes($written)
    [IO.File]::WriteAllBytes($testPath,$original)
    $inputs = $vars.Clone()
    $inputs['OutboundANI.ApiKey'] = 'NewDummyKey'
    $rotation = New-AniPlan $inputs $original
    $probes = @{Restarts=0;Attempts=0;Blocked=0;Cached=@()}
    function Restart-ManagedApi($Name) {
        $script:fakePid++
        if ($Name -ne 'OutboundANIAPI') { throw 'Unexpected checker restart.' }
        $probes.Restarts++
        $probes.Attempts = 0
    }
    function Invoke-RestMethod($Uri) {
        if ($Uri -ne "$aniPath/ping") { throw 'Force final health failure.' }
        $probes.Attempts++
        if ($probes.Attempts -le 2 -or $probes.Restarts -eq 2) {
            try { [IO.File]::WriteAllText($testPath,'competing edit') }
            catch [IO.IOException] { $probes.Blocked++ }
            if ($probes.Attempts -eq 1 -or ($FailRecovery -and $probes.Restarts -eq 2)) { throw 'API is starting.' }
            $settings = Get-Settings ([IO.File]::ReadAllBytes($testPath))
            $probes.Cached += $settings.OutboundANI.ApiKey
        }
        return @{payload=@{version='1';name='OutboundANIAPI'}}
    }
    $message = ''
    try { Invoke-AniConfiguration $testPath $rotation $original }
    catch { $message = $_.Exception.Message }
    Assert-True ($message -match 'checker health validation failed' -and $probes.Restarts -eq 2) 'both ANI restarts attempted'
    Assert-True ([Linq.Enumerable]::SequenceEqual($original,[IO.File]::ReadAllBytes($testPath))) 'competing first-request writes blocked'
    if ($FailRecovery) {
        Assert-True ($probes.Blocked -eq 14 -and $message -match 'ping validation failed.*manual recovery of OutboundANIAPI') 'recovery timeout stays guarded and names service'
    } else {
        Assert-True ($probes.Blocked -eq 4 -and ($probes.Cached -join ',') -ceq 'NewDummyKey,TestSecretOnly') 'first successful pings load verified settings'
        Assert-True ($message -notmatch 'manual recovery') 'successful recovery ping'
    }
    [IO.File]::Open($testPath,'Open','Write','None').Dispose()
}
Test-AniFirstPing
Test-AniFirstPing -FailRecovery
function Test-RegistrationOnlyPing {
    $testPath = Join-Path $dir 'registration-only.inf'
    $original = $latin.GetBytes(($written -replace '(?m)^Service2=OutboundANI,[^\r\n]*\r?\n?', ''))
    [IO.File]::WriteAllBytes($testPath,$original)
    # A healthy running instance may still cache the previous endpoint and key.
    $state = @{Checked=$false; Names=@('DoNotCall'); Restarts=@()
        Cached=@{ServiceURL='https://old.invalid'; ApiKey='PreviousDummyKey'}}
    function Restart-ManagedApi($Name) {
        $script:fakePid++
        $state.Restarts += $Name
        if ($Name -eq 'OutboundANIAPI') {
            $state.Cached = $null
            return
        }
        if ($Name -ne 'PredialCheckApi' -or !$state.Checked -or
            $state.Cached.ServiceURL -cne $vars['OutboundANI.ServiceURL'] -or
            $state.Cached.ApiKey -cne $vars['OutboundANI.ApiKey']) {
            throw 'Registration attempted before loading verified provider settings.'
        }
        $state.Names += 'OutboundANI'
    }
    function Invoke-RestMethod($Uri) {
        if ($Uri -eq "$checker/plugins/names") { return ,$state.Names }
        if ($Uri -eq "$aniPath/ping") {
            if (!$state.Checked) {
                try { [IO.File]::Open($testPath,'Open','Write','ReadWrite').Dispose() }
                catch [IO.IOException] { $state.Checked = $true }
                if ($null -eq $state.Cached) {
                    $state.Cached = (Get-Settings ([IO.File]::ReadAllBytes($testPath))).OutboundANI
                }
            }
            return @{payload=@{version='1';name='OutboundANIAPI'}}
        }
        if ($Uri -eq "$checker/health/services") {
            return @{services=@(@{name='OutboundANI';available=$true},@{name='DoNotCall';available=$true})}
        }
        throw 'Unexpected request.'
    }
    $registration = New-AniPlan $vars $original
    Invoke-AniConfiguration $testPath $registration $original
    Assert-True ($registration.Register -and !$registration.Ani -and $state.Checked) 'registration-only first ping is guarded'
    Assert-True ($registration.RestartAni -and ($state.Restarts -join ',') -ceq 'OutboundANIAPI,PredialCheckApi') 'refresh stale ANI cache before registering'
    $noChange = New-AniPlan $vars ([IO.File]::ReadAllBytes($testPath))
    Assert-True (!$noChange.RestartAni -and !$noChange.Register) 'no restart after registration when unchanged'
    Assert-Rejected { Invoke-AniConfiguration $testPath $noChange $original } 'INF changed before OutboundANIAPI ping'
}
Test-RegistrationOnlyPing
Assert-True ($written.Contains('Service2=OutboundANI,') -and $written.Contains('ApiKey=TestSecretOnly')) 'registration'
Assert-True ($written.Contains('Untouched=ABC'+[char]233) -and $written.Contains('DefaultPipeline=[{"name":"DoNotCall","enabled":true,"essential":true}]')) 'encoding and pipeline'
Assert-True (($script:restarts -join ',') -eq 'OutboundANIAPI,PredialCheckApi') 'service order'
$script:liveNames = @('DoNotCall','OutboundANI')
$bothPlan = $previewPlan.PSObject.Copy()
$bothPlan.ExistingNames = @('DoNotCall','DncAPI')
Assert-Rejected { Confirm-AniHealth $bothPlan } 'validation failed'
$script:liveNames += 'DncAPI'
$script:aliasHealthy = $false
Assert-Rejected { Confirm-AniHealth $bothPlan } 'validation failed'
$script:aliasHealthy = $true
Confirm-AniHealth $bothPlan
$script:liveNames = @('DoNotCall','OutboundANI')
$script:restarts=@()
function Test-FirstProviderSettings {
    $testPath = Join-Path $dir 'first-key.inf'
    $absent = $written.Replace('ApiKey=TestSecretOnly','')
    $bytes = $latin.GetBytes($absent)
    [IO.File]::WriteAllBytes($testPath,$bytes)
    foreach ($text in $absent,$written.Replace('ApiKey=TestSecretOnly','ApiKey=   '),
            $written.Replace('ApiKey=TestSecretOnly','ApiKey=""'),$written.Replace($vars['OutboundANI.ServiceURL'],'')) {
        $initial = Get-TestPlan $text
        Assert-True ($initial.Activate -and !$initial.Register -and $initial.RestartAni) 'first key or URL activates existing registration'
        $enabled = $text.Replace('DefaultPipeline=[','DefaultPipeline=[{"name":"OutboundANI","enabled":true},')
        Assert-Rejected { Get-TestPlan $enabled } 'Default pipeline would activate'
    }
    $candidate = Get-TestPlan $absent
    foreach ($table in $script:lists,$script:campaigns) {
        [void]$table.Rows.Add($hidden)
        Assert-Rejected { Get-TestPlan $absent } 'activate a stored OB ANI'
        Assert-Rejected { Invoke-AniConfiguration $testPath $candidate $bytes } 'activate a stored OB ANI'
        $table.Clear()
    }
    $script:checkerStart = [datetime]::UtcNow.AddHours(-1)
    Assert-Rejected { Invoke-AniConfiguration $testPath $candidate $bytes } 'INF changed since'
    $script:checkerStart = [datetime]::UtcNow.AddHours(1)
    $state = @{Stale=$true}
    function Confirm-AniInfIdentity($Path,$Service,$Sid,$Before) {
        if ($Before -and $state.Stale) { throw 'Unknown startup registry selection' }
        return 'S-1-5-18'
    }
    Assert-Rejected { Invoke-AniConfiguration $testPath $candidate $bytes } 'startup registry selection'
    Assert-True (!$script:restarts.Count -and !(Test-Path "$testPath.*.dpapi") -and
        [Linq.Enumerable]::SequenceEqual($bytes,[IO.File]::ReadAllBytes($testPath))) 'no write, restart or backup on unsafe initialization'
    $state.Stale = $false
    $state.Pending = $true
    $state.CacheEnabled = $true
    function Restart-ManagedApi($Name) {
        $script:fakePid++
        $script:restarts += $Name
        $original = [Linq.Enumerable]::SequenceEqual($bytes,[IO.File]::ReadAllBytes($testPath))
        if ($Name -eq 'PredialCheckApi') {
            if (!$original) { throw 'Checker restarted after exposing the first key.' }
            if ($state.Failures -gt 0) {
                $state.Failures--
                throw 'Simulated checker refresh failure.'
            }
            $state.CacheEnabled = $false
            if ($state.Pending) { [void]$script:lists.Rows.Add($hidden) }
        } elseif ($state.CacheEnabled -or $original) { throw 'ANI started before the cache was cleared and key written.' }
    }
    Assert-Rejected { Invoke-AniConfiguration $testPath $candidate $bytes } 'activate a stored OB ANI'
    Assert-True (($script:restarts -join ',') -ceq 'PredialCheckApi' -and
        [Linq.Enumerable]::SequenceEqual($bytes,[IO.File]::ReadAllBytes($testPath))) 'recheck stored policy after refresh before key write'
    $script:lists.Clear()
    $state.Pending = $false
    foreach ($failures in 1,2) {
        $script:restarts = @()
        $state.Failures = $failures
        $reason = if ($failures -eq 1) { 'Checker restarted on the original INF' } else { 'Manually verify PredialCheckApi' }
        Assert-Rejected { Invoke-AniConfiguration $testPath $candidate $bytes } $reason
        Assert-True (($script:restarts -join ',') -ceq 'PredialCheckApi,PredialCheckApi' -and
            [Linq.Enumerable]::SequenceEqual($bytes,[IO.File]::ReadAllBytes($testPath))) 'failed refresh leaves first key unwritten even after successful recovery'
    }
    $state.CacheEnabled = $true
    $script:restarts = @()
    Invoke-AniConfiguration $testPath $candidate $bytes
    Assert-True (($script:restarts -join ',') -ceq 'PredialCheckApi,OutboundANIAPI' -and !$state.CacheEnabled) 'first key clears cached list steps before ANI startup'
    $script:restarts = @()
}
Test-FirstProviderSettings
$script:owners = @()
[void]$script:lists.Rows.Add($hidden)
function Test-ExistingRegistrationDrift {
    $rotation = $vars.Clone()
    $rotation['OutboundANI.ApiKey'] = 'DummyRotation'
    $backups = @(Get-ChildItem -LiteralPath $dir -Filter '*.dpapi').Count
    foreach ($names in @('DoNotCall'),@('DoNotCall','OutboundANI','Unexpected'),@('DoNotCall','outboundani')) {
        $script:liveNames = $names
        Assert-Rejected { Invoke-TestConfiguration } 'registrations differ'
        Assert-Rejected {
            $before = [IO.File]::ReadAllBytes($path)
            $candidate = New-AniPlan $rotation $before
            Invoke-AniConfiguration $path $candidate $before
        } 'registrations differ'
        Assert-True ($script:restarts.Count -eq 0 -and [IO.File]::ReadAllText($path,$latin) -ceq $written -and
            @(Get-ChildItem -LiteralPath $dir -Filter '*.dpapi').Count -eq $backups) 'existing registration drift stops before backup, write or restart'
    }
    $script:liveNames = @('OutboundANI','DoNotCall')
    $matched = New-AniPlan $rotation ($latin.GetBytes($written))
    $script:liveNames += 'Unexpected'
    Assert-Rejected { Confirm-AniHealth $matched } 'validation failed'
    $script:liveNames = @('DoNotCall','OutboundANI')
}
Test-ExistingRegistrationDrift
Invoke-TestConfiguration
Assert-True ($script:restarts.Count -eq 0 -and [IO.File]::ReadAllText($path,$latin) -ceq $written) 'idempotence'
$vars['OutboundANI.ApiKey']='rotated'
Assert-Rejected { Invoke-TestConfiguration } 'process start time'
$script:owners = @(42)
$script:checkerStart = [datetime]::UtcNow.AddHours(-1)
Assert-Rejected { Invoke-TestConfiguration } 'INF changed since'
Assert-True (!$script:restarts.Count -and [IO.File]::ReadAllText($path,$latin) -ceq $written) 'rotation refuses a pending endpoint correction despite matching live names'
$script:checkerStart = [datetime]::UtcNow.AddHours(1)
Invoke-TestConfiguration
Assert-True (($script:restarts -join ',') -eq 'OutboundANIAPI') 'key rotation'
$script:owners = @(42)
$script:lists.Clear()
$prior = [IO.File]::ReadAllText($path,$latin)
$vars['OutboundANI.ApiKey']='bad'
$script:healthy=$false
Assert-Rejected { Invoke-TestConfiguration } 'validation failed'
Assert-True ([IO.File]::ReadAllText($path,$latin) -ceq $prior) 'rollback'
$script:healthy=$true
Assert-Rejected { Get-TestPlan $fixture.Replace('Service1','Service3') } 'Gap'
Assert-Rejected { Get-TestPlan $fixture.Replace('"DoNotCall"','"OutboundANI"') } 'would activate'
Assert-Rejected { Get-TestPlan $fixture.Replace('http://localhost:8120','https://other.invalid') } 'OrchestratorUrl'
$vars['OutboundANI.ServiceURL']='http://provider.invalid/path'
Assert-Rejected { Get-TestPlan $fixture } 'HTTPS'
$vars['OutboundANI.ServiceURL']='https://api.outboundiq.cloud/assignment/batch'
Assert-Rejected { Get-TestPlan $fixture.Replace('DoNotCall','OutboundANI') } 'Conflicting'
Assert-Rejected { Get-TestPlan $fixture.Replace('Sample','Other') } 'TenantName'
Assert-Rejected { Get-TestPlan ($fixture + [Environment]::NewLine + '[System]') } 'Duplicate'
$vars['OutboundANI.ApiKey']="test"+[char]10+"x=1"
Assert-Rejected { Get-TestPlan $fixture } 'invalid tenant API'
$padded = @{'OutboundANI.ApiKey'="  TEST.abc/1+=-   " + [char]13 + [char]10}
Assert-True ((Get-AniProviderKey $padded) -ceq 'TEST.abc/1+=-') 'trim outside whitespace only'
Assert-Rejected { Get-AniProviderKey @{} } 'supplied no'
foreach ($prefix in 'Bearer ', 'ApiKey=', 'Subscription key: ', 'Ocp-Apim-Subscription-Key: ') {
    Assert-Rejected { Get-AniProviderKey @{'OutboundANI.ApiKey'=$prefix+'dummy'} } 'label or authentication header'
}
Assert-Rejected { Get-AniProviderKey @{'OutboundANI.ApiKey'='dummy'+[char]0x200b} } 'non-ASCII'
Assert-Rejected { Get-AniProviderKey @{'OutboundANI.ApiKey'='fake#value'} } 'quote, semicolon'
Assert-Rejected { Get-AniProviderKey @{'OutboundANI.ApiKey'=('x'*1001)} } 'exceeds'
$vars['OutboundANI.ApiKey']='rotated'
$script:liveNames = @('DoNotCall','CustomANI')
$aliasPlan = Get-TestPlan $prior.Replace('Service2=OutboundANI,','Service2=CustomANI,')
$script:liveNames = @('DoNotCall','OutboundANI')
Assert-True (!$aliasPlan.Register -and $aliasPlan.Name -ceq 'CustomANI') 'reuse service name'
$blank = $fixture.Replace('http://localhost:8120/predial/decide','')
Assert-Rejected { Get-TestPlan $blank } 'OrchestratorUrl'
Assert-Rejected { Get-TestPlan $fixture.Replace('true','false') } 'enabled DNC'
$vars['Octopus.Deployment.Machines']='Machines-7,Machines-8'
Assert-Rejected { Test-Worker $vars } 'one tenant VM'
$backup = Get-ChildItem -LiteralPath $dir -Filter '*.dpapi' | Select-Object -First 1
$plain = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($backup.FullName),$null,'CurrentUser')
Assert-True ($plain.Length -gt 0) 'encrypted backup recovery'
Write-Host "PASS $script:passed offline checks on PowerShell $($PSVersionTable.PSVersion)"
