# Script body for the two Windows target actions. Build.ps1 embeds the repository helpers.
$ErrorActionPreference = 'Stop'
$aniPath = 'http://localhost:8122/noetica/api/OutboundANI'
$checker = 'http://localhost:8120'
$aniService = 'OutboundANIAPI'
$checkService = 'PredialCheckApi'
$pdService = 'PredictiveDialler'
$script:aniOutstandingStop = $null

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
            if ($section -in 'System','Predictive','PredialCheck','OutboundANI','DB') {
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
        # Preserve non-JSON whitespace at the edges of DefaultPipeline for validation.
        $value = if ($section -eq 'PredialCheck' -and $key -eq 'DefaultPipeline') {
            $Matches[2].Trim([char[]]" `t")
        } else { $Matches[2].Trim() }
        if ($section -eq 'System' -and $key -ne 'TenantName') { continue }
        if ($section -eq 'DB' -and $key -notin 'DBServer','DBNAME') { continue }
        if ($section -eq 'Predictive' -and $key -ne 'OrchestratorUrl') { continue }
        if ($result[$section].ContainsKey($key)) { throw "Duplicate setting in [$section]." }
        $result[$section][$key] = $value
    }
    return $result
}

function Get-AniDatabase($Settings) {
    # Require explicit unambiguous settings instead of guessing PhoenixDB
    # defaults from a machine name or the login's default catalogue.
    $db = $Settings.DB
    foreach ($key in 'DBServer','DBNAME') {
        if (!$db -or !$db[$key] -or $db[$key].Length -ge 1023 -or $db[$key] -match '[^\x20-\x7E]|[;''"]') {
            throw "Require an explicit, unquoted [DB] $key to verify the checker database."
        }
    }
    return $db
}

function Read-AniTargetInf($Path) {
    $null = Get-AniInfOwners $Path
    $before = [IO.File]::ReadAllBytes($Path)
    $settings = Get-Settings $before
    $db = Get-AniDatabase $settings
    # PhUtil's InfCache reads these keys via the Windows ANSI profile API.
    if (!('AniDbProfile' -as [type])) {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System.Runtime.InteropServices;
using System.Text;
public static class AniDbProfile {
    [DllImport("kernel32.dll", CharSet = CharSet.Ansi)]
    public static extern uint GetPrivateProfileString(string section, string key,
        string fallback, StringBuilder buffer, int capacity, string path);
}
'@
    }
    foreach ($key in 'DBServer','DBNAME') {
        $value = [Text.StringBuilder]::new(1024)
        $count = [AniDbProfile]::GetPrivateProfileString('DB',$key,'',$value,$value.Capacity,$Path)
        if (!$count -or $count -ge 1023 -or ![string]::Equals($value.ToString(),$db[$key],[StringComparison]::Ordinal)) {
            throw "Cannot verify the effective [DB] $key read by PhUtil."
        }
    }
    # PredictiveDialler trims PhoenixInf's value before sending x-tenant-id.
    $tenant = [Text.StringBuilder]::new(1024)
    $count = [AniDbProfile]::GetPrivateProfileString('System','TenantName','',$tenant,$tenant.Capacity,$Path)
    if ($count -ge 1023 -or ![string]::Equals($tenant.ToString().Trim(),[string]$settings.System.TenantName,[StringComparison]::Ordinal)) {
        throw 'Cannot verify the effective [System] TenantName read by PhUtil.'
    }
    return ,$before
}

function New-AniSqlConnection {
    $reg = 'HKLM:\SOFTWARE\Noetica\Synthesys.NET\v2.2.0.0\Server\Database'
    $cs = (Get-ItemProperty -LiteralPath $reg -Name ConnectionString -ErrorAction Stop).ConnectionString
    return [Data.SqlClient.SqlConnection]::new($cs)
}

function Open-AniSqlConnection($Database) {
    # Never redirect registry credentials to an INF-supplied server. Validate
    # the actual connection used for each read, including the pre-restart scan.
    $connection = $null
    try {
        $connection = New-AniSqlConnection
        $settings = [Data.SqlClient.SqlConnectionStringBuilder]::new($connection.ConnectionString)
        if (!$Database.DBServer -or !$Database.DBNAME -or
            ![string]::Equals($settings.DataSource,$Database.DBServer,[StringComparison]::OrdinalIgnoreCase) -or
            ![string]::Equals($settings.InitialCatalog,$Database.DBNAME,[StringComparison]::Ordinal) -or
            $settings.FailoverPartner -or $settings.AttachDBFilename -or $settings.UserInstance -or
            $settings.ApplicationIntent -ne 'ReadWrite') { throw 'Database configuration mismatch.' }
        $connection.Open()
        if (![string]::Equals($connection.DataSource,$Database.DBServer,[StringComparison]::OrdinalIgnoreCase) -or
            ![string]::Equals($connection.Database,$Database.DBNAME,[StringComparison]::Ordinal)) {
            throw 'Connected database mismatch.'
        }
        return $connection
    } catch {
        if ($null -ne $connection) { $connection.Dispose() }
        throw 'Cannot verify the SQL connection against the checker DBServer and DBNAME. Check database access and configuration.'
    }
}

function Test-LegacyDncRows($Database) {
    # Match the dialler's XML attribute lookup, regardless of whitespace or
    # quoting. Keep the same outbound population as DeployPredialCheck.
    $connection = $query = $reader = $null
    try {
        $connection = Open-AniSqlConnection $Database
        $query = $connection.CreateCommand()
        $query.CommandTimeout = 30
        foreach ($sql in @(
            'SELECT Additional FROM Phoenix_Campaign WHERE Type=0 AND Additional IS NOT NULL'
            'SELECT ob.Additional FROM Phoenix_OBCampaigns ob JOIN Phoenix_Campaign c ON c.Campaign_ID=ob.Campaign_ID WHERE c.Type=0 AND ob.Additional IS NOT NULL'
        )) {
            $query.CommandText = $sql
            $reader = $query.ExecuteReader()
            while ($reader.Read()) {
                $additional = $reader.GetString(0)
                if ([string]::IsNullOrWhiteSpace($additional)) { continue }
                $xml = [xml]::new()
                $xml.XmlResolver = $null
                $xml.LoadXml($additional)
                if ($null -ne $xml.SelectSingleNode('//@UseGlobalDNC')) { return $true }
            }
            $reader.Dispose()
            $reader = $null
        }
        return $false
    } catch {
        throw 'Unable to verify the DNC migration. Check SQL access, DBServer and DBNAME, and campaign and list Additional XML.'
    } finally {
        if ($null -ne $reader) { $reader.Dispose() }
        if ($null -ne $query) { $query.Dispose() }
        if ($null -ne $connection) { $connection.Dispose() }
    }
}

function Confirm-PredialMigration($Path,$Database) {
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
        $rows = Test-LegacyDncRows $Database
        if ($campaign -and $list) {
            throw "Legacy DNC classes Campaign and OutboundList both present. Legacy SQL attributes found: $rows. Review DeployPredialCheck before enabling OB ANI."
        }
        throw "Partial DNC migration. Campaign present: $campaign. OutboundList present: $list. Legacy SQL attributes found: $rows. Review XML and database together."
    }
    if (Test-LegacyDncRows $Database) { throw 'Legacy UseGlobalDNC remains in campaign or list data. Review migration before continuing.' }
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

function Read-PredialSteps([string]$Raw) {
    # The checker falls back to an empty pipeline on any System.Text.Json error.
    # Windows PowerShell lacks that library. Parse only the flat PredialPipelineStep
    # schema, retaining every field instead of letting ConvertFrom-Json hide duplicates.
    if ($Raw -cmatch '\A\[[ \t\r\n]*\]\z') { return }
    if (!$Raw -or $Raw[0] -ne '[') { throw 'Unsafe predial pipeline.' }
    $invalid = 'Invalid predial default step. Use strict JSON, unique fields, JSON booleans for enabled and essential, a string name and an optional string extraParameter.'
    $quoted = '"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"'
    $ws = '[ \t\r\n]*'
    $field = "(?<key>$quoted)${ws}:$ws(?<value>$quoted|true|false|null)"
    # \G requires the next object to start exactly where the previous match ended.
    $object = [regex]::new("\G$ws\{$ws$field(?:$ws,$ws$field)*$ws\}$ws(,|(?<end>\]\z))")
    $utf8 = [Text.UTF8Encoding]::new($false,$true)
    $offset = 1
    do {
        $match = $object.Match($Raw,$offset)
        if (!$match.Success) { throw $invalid }
        $step = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)
        $keys = $match.Groups['key'].Captures
        $values = $match.Groups['value'].Captures
        for ($i = 0; $i -lt $keys.Count; $i++) {
            # Only JSON escapes were admitted above. Decode before comparing field names.
            $key = [regex]::Unescape($keys[$i].Value.Substring(1,$keys[$i].Length-2))
            if ($step.ContainsKey($key) -or $key -cnotmatch '\A[a-zA-Z]+\z' -or
                $key -notin 'name','enabled','essential','extraParameter') { throw $invalid }
            $token = $values[$i].Value
            if ($key -in 'enabled','essential') {
                if ($token -notin 'true','false') { throw $invalid }
                $step[$key] = $token -eq 'true'
            } elseif ($key -eq 'extraParameter' -and $token -eq 'null') {
                $step[$key] = $null
            } else {
                if ($token[0] -ne '"') { throw $invalid }
                $value = [regex]::Unescape($token.Substring(1,$token.Length-2))
                # Reject unpaired Unicode surrogates without logging field contents.
                try { [void]$utf8.GetByteCount($value) } catch { throw $invalid }
                $step[$key] = $value
            }
        }
        if ([string]::IsNullOrWhiteSpace($step.name) -or !$step.ContainsKey('enabled')) { throw $invalid }
        $step
        $offset += $match.Length
    } until ($match.Groups['end'].Success)
}

function Test-StoredAniStep([string]$Additional, [string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Additional)) { return $false }
    # Match the checker's AdditionalProperties XML, including entity-encoded JSON.
    $xml = [xml]::new()
    $xml.XmlResolver = $null
    $xml.LoadXml($Additional)
    foreach ($attribute in $xml.SelectNodes('//Attribute/@PredialPipeline')) {
        $raw = $attribute.Value.Trim([char[]]" `t`r`n")
        if (!$raw) { continue }
        foreach ($step in (Read-PredialSteps $raw)) {
            if ($step.enabled -and $step.name -eq $Name) { return $true }
        }
    }
    return $false
}

function Confirm-StoredAniPipelines([string]$Name,$Database) {
    # Campaign Manager can hide unregistered services. New lists inherit the
    # campaign's raw Additional XML, even when no list yet uses the step.
    $sources = [ordered]@{
        list = 'SELECT Additional FROM Phoenix_OBCampaigns WHERE Additional IS NOT NULL'
        campaign = 'SELECT Additional FROM Phoenix_Campaign WHERE Type=0 AND Additional IS NOT NULL'
    }
    $connection = $reader = $query = $null
    $source = 'list and campaign'
    try {
        $connection = Open-AniSqlConnection $Database
        $query = $connection.CreateCommand()
        $query.CommandTimeout = 30
        $enabled = $false
        foreach ($source in $sources.Keys) {
            $query.CommandText = $sources[$source]
            $reader = $query.ExecuteReader()
            while ($reader.Read()) {
                if (Test-StoredAniStep ($reader.GetString(0)) $Name) { $enabled = $true; break }
            }
            if ($enabled) { break }
            $reader.Dispose()
            $reader = $null
        }
    } catch {
        throw "Cannot verify stored $source pipelines. Review SQL access, DBServer and DBNAME, Additional XML and pipeline JSON."
    } finally {
        if ($null -ne $reader) { $reader.Dispose() }
        if ($null -ne $query) { $query.Dispose() }
        if ($null -ne $connection) { $connection.Dispose() }
    }
    if ($enabled) { throw "Registration would activate a stored OB ANI $source step. Review stored pipelines first." }
}

function Confirm-CheckerRegistrations([string[]]$Expected) {
    # The checker uses case-sensitive keys. Preserve every existing registration,
    # including aliases and nonessential steps that disappear when unresolved.
    try {
        $live = Invoke-RestMethod "$checker/plugins/names" -TimeoutSec 5 -MaximumRedirection 0
    } catch { throw 'Cannot read running PredialCheckApi registrations. Check /plugins/names.' }
    $remaining = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($name in $Expected) { [void]$remaining.Add($name) }
    $mismatch = 'PredialCheckApi registrations differ from the INF. Reconcile pending changes before retrying.'
    if ($live -isnot [array] -or $live.Count -ne $Expected.Count) { throw $mismatch }
    foreach ($name in $live) {
        if ($name -isnot [string] -or !$remaining.Remove($name)) { throw $mismatch }
    }
    if ($remaining.Count) { throw $mismatch }
}

function Confirm-AniLoadedFile($Service,$Process) {
    # setup-api.ps1 launches dotnet with a relative DLL. Inspect the actual
    # loaded module for both dotnet and apphost rather than guessing its cwd.
    $reviewed = $script:aniVerifiedFiles[$Service]
    if (!$reviewed.Path -or !$reviewed.Hash) { throw "Missing verified package for $Service." }
    $modules = @(Get-Process -Id $Process.ProcessId -Module -ErrorAction Stop |
        Where-Object { $_.ModuleName -eq "$Service.dll" })
    if ($modules.Count -ne 1 -or !$modules[0].FileName) { throw "Cannot identify the loaded $Service DLL." }
    $loaded = $modules[0].FileName
    $identity = Get-FileIdentity $reviewed.Path
    if (!$identity -or $identity -match ':0+$' -or $identity -cne (Get-FileIdentity $loaded) -or
        (Get-FileHash -LiteralPath $loaded -Algorithm SHA256 -ErrorAction Stop).Hash -cne $reviewed.Hash) {
        throw "The loaded $Service DLL does not match the verified installation."
    }
    if ($Process.Name -eq "$Service.exe") {
        $expectedExe = [IO.Path]::ChangeExtension($reviewed.Path,'exe')
        if (!$Process.ExecutablePath -or (Get-FileIdentity $expectedExe) -cne (Get-FileIdentity $Process.ExecutablePath)) {
            throw "Unexpected $Service executable path."
        }
    }
}

function Get-AniApiProcess($Service) {
    $port = if ($Service -eq $aniService) { 8122 } else { 8120 }
    $owners = @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction Stop |
        Select-Object -ExpandProperty OwningProcess -Unique)
    if ($owners.Count -ne 1 -or $owners[0] -le 0) { throw 'Ambiguous API listener.' }
    $process = Get-CimInstance Win32_Process -Filter "ProcessId = $($owners[0])" -ErrorAction Stop
    if ($process.ProcessId -ne $owners[0]) { throw 'Cannot identify the API process.' }
    if ($process.Name -ne "$Service.exe" -and
        !($process.Name -eq 'dotnet.exe' -and $process.CommandLine -match ('(?i)(?:^|[\\/"\s])' + [regex]::Escape($Service) + '\.dll(?:$|["\s])'))) {
        throw 'Unexpected API host.'
    }
    Confirm-AniLoadedFile $Service $process
    $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -ErrorAction Stop
    if ($owner.ReturnValue -ne 0 -or $owner.Sid -notmatch '^S-1-\d+(-\d+)+$') { throw 'Unknown API owner.' }
    return [pscustomobject]@{Sid=$owner.Sid;ProcessId=$process.ProcessId}
}

function Get-AniRegistryWriteTime($Key) {
    if (!('AniRegistryInfo' -as [type])) {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class AniRegistryInfo {
    [DllImport("advapi32.dll", EntryPoint="RegQueryInfoKeyW", ExactSpelling=true)]
    private static extern int Query(SafeRegistryHandle key, IntPtr cls, IntPtr clsLen,
        IntPtr reserved, IntPtr subKeys, IntPtr maxSubKey, IntPtr maxClass, IntPtr values,
        IntPtr maxName, IntPtr maxValue, IntPtr security, out long lastWrite);
    public static long LastWrite(SafeRegistryHandle key) {
        long changed;
        IntPtr n = IntPtr.Zero;
        if (Query(key,n,n,n,n,n,n,n,n,n,n,out changed) != 0 || changed <= 0)
            throw new InvalidOperationException("Registry last-write time unavailable.");
        return changed;
    }
}
'@
    }
    return [AniRegistryInfo]::LastWrite($Key.Handle)
}

function Read-AniServerValue($Profile,[long]$Before) {
    # A missing per-user override today does not prove it was missing at
    # startup. Deleting the key updates its nearest surviving parent.
    $parent = $Profile
    try {
        foreach ($part in 'SOFTWARE','Noetica','Synthesys') {
            $child = $parent.OpenSubKey($part)
            if (!$child) { break }
            if ($parent -ne $Profile) { $parent.Dispose() }
            $parent = $child
        }
        if ($Before) {
            $changed = Get-AniRegistryWriteTime $parent
            if ($changed -le 0 -or $changed -ge $Before) {
                throw 'Cannot establish the startup Server selection.'
            }
        }
        if (!$child) { return $null }
        $value = $parent.GetValue('Server',$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ($null -eq $value) { return $null }
        if ($value -isnot [string] -or $value.Contains('%')) { throw 'Cannot resolve the service account Server value.' }
        return $value
    } finally {
        if ($parent -ne $Profile) { $parent.Dispose() }
    }
}

function Get-AniRegistryServer([string]$Sid,[long]$Before) {
    # HKCU means the managed process's user, not the Octopus worker.
    $hive = $profile = $null
    try {
        if ($Sid) {
            $hive = [Microsoft.Win32.RegistryKey]::OpenBaseKey('Users','Registry32')
            $profile = $hive.OpenSubKey($Sid)
            if (!$profile) { throw 'Service user profile unavailable.' }
        } else {
            $profile = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine','Registry32')
        }
        return Read-AniServerValue $profile $Before
    } finally {
        if ($profile) { $profile.Dispose() }
        if ($hive) { $hive.Dispose() }
    }
}

function Get-AniShareKey {
    return [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Services\LanmanServer\Shares')
}

function Get-AniLocalShareRoot($Name,[long]$Before) {
    # A share can be repointed without modifying the Synthesys registry key
    # or either INF. Require the persistent and live local mappings to agree.
    $shares = Get-AniShareKey
    try {
        if (!$shares) { throw 'Missing share history.' }
        $changed = Get-AniRegistryWriteTime $shares
        if ($changed -le 0 -or $changed -ge $Before) { throw 'Unverified share history.' }
        $record = $shares.GetValue($Name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $paths = @($record | Where-Object { $_ -match '^Path=' })
        $live = @(Get-SmbShare -Name $Name -ErrorAction Stop)
        if ($record -isnot [string[]] -or $paths.Count -ne 1 -or $live.Count -ne 1 -or
            ![string]::Equals($paths[0].Substring(5),$live[0].Path,[StringComparison]::OrdinalIgnoreCase)) {
            throw 'Unverified local share mapping.'
        }
        return $live[0].Path
    } finally { if ($shares) { $shares.Dispose() } }
}

function Confirm-AniStartupPath($Path,$Server,[long]$Before) {
    $etc = [IO.Path]::GetDirectoryName($Path)
    $root = [IO.Path]::GetDirectoryName($etc)
    if ($Server -match '\A\\\\([^\\]+)\\([^\\]+)\\\z') {
        if ($Matches[1] -notin 'localhost',$env:COMPUTERNAME) { throw 'Unknown share host.' }
        $source = Get-AniLocalShareRoot $Matches[2] $Before
    } else { $source = $Server }
    if (![string]::Equals($source.TrimEnd('\'),$root,[StringComparison]::OrdinalIgnoreCase)) {
        throw 'Unverified startup location.'
    }
    foreach ($item in $root,$etc,$Path) {
        if ([IO.File]::GetAttributes($item) -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Indirect startup location.'
        }
    }
}

function Confirm-AniInfIdentity($Path,$Service,[string]$Sid,[long]$Before) {
    if (!$Sid) {
        try { $Sid = (Get-AniApiProcess $Service).Sid }
        catch { throw "Cannot verify the running $Service package and owner. Check the listener, loaded module path, SHA-256 and process permissions." }
    }
    try {
        $server = Get-AniRegistryServer $Sid -Before $Before
        if ($null -eq $server) { $server = Get-AniRegistryServer -Before $Before }
        # LegacyInf concatenates the suffix, so do not repair a missing separator.
        if ($server -notmatch '^(?:[A-Za-z]:\\|\\\\[^\\]+\\[^\\]+\\)' -or !$server.EndsWith('\')) {
            throw 'Missing or invalid Server path.'
        }
        if ($Before) { Confirm-AniStartupPath $Path $server $Before }
        $effective = $server + 'etc\synthesys.inf'
        $identity = Get-FileIdentity $Path
        if (!$identity -or $identity -match ':0+$' -or $identity -cne (Get-FileIdentity $effective)) {
            throw 'Different Windows files.'
        }
        return $Sid
    } catch {
        if ($Before) {
            throw "Cannot verify the startup registry selection for $Service. Reconcile the checker INF and DNC policy separately before retrying."
        }
        throw "Cannot verify the effective PhUtil INF for $Service. Check the listener owner, 32-bit user and machine Server values and share access."
    }
}

function Get-AniInfOwners($Path) {
    $accounts = @{}
    foreach ($service in $aniService,$checkService) {
        $accounts[$service] = Confirm-AniInfIdentity $Path $service
    }
    return $accounts
}

function Get-CheckerStartTime {
    # Multiple IPv4/IPv6 sockets are fine only if they have a single owner.
    try {
        $owners = @(Get-NetTCPConnection -LocalPort 8120 -State Listen -ErrorAction Stop |
            Select-Object -ExpandProperty OwningProcess -Unique)
        if ($owners.Count -ne 1 -or $owners[0] -le 0) { throw 'Ambiguous listener.' }
        $process = Get-Process -Id $owners[0] -ErrorAction Stop
        if ($process.ProcessName -notin 'PredialCheckApi','dotnet') { throw 'Unknown host.' }
        $started = $process.StartTime.ToFileTimeUtc()
        if ($started -le 0) { throw 'Unknown start time.' }
        return $started
    } catch { throw 'Cannot establish the PredialCheckApi process start time. Check the listener on port 8120 and process permissions.' }
}

function Confirm-CheckerBaseline($Path) {
    # No live policy endpoint exists. Only reload an INF that predates checker
    # startup. Include NTFS ChangeTime to catch copies with preserved timestamps.
    $started = Get-CheckerStartTime
    $file = $null
    try {
        if (!('AniFileInfo' -as [type])) {
            Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class AniFileInfo {
    [StructLayout(LayoutKind.Sequential)]
    private struct FileBasicInfo {
        public long Created, Accessed, Written, Changed;
        public uint Attributes;
    }
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandleEx(
        SafeFileHandle file, int infoClass, out FileBasicInfo info, int size);
    public static long LastChange(SafeFileHandle file) {
        FileBasicInfo info;
        if (!GetFileInformationByHandleEx(file, 0, out info, Marshal.SizeOf(typeof(FileBasicInfo))) ||
            info.Created <= 0 || info.Written <= 0 || info.Changed <= 0)
            throw new InvalidOperationException("Missing INF timestamps.");
        return Math.Max(info.Created, Math.Max(info.Written, info.Changed));
    }
}
'@
        }
        $file = [IO.File]::Open($Path,'Open','Read','Read')
        $changed = [AniFileInfo]::LastChange($file.SafeFileHandle)
    } catch { throw 'Cannot establish INF change time. Verify file access and Windows file metadata before registration.' }
    finally { if ($file) { $file.Dispose() } }
    if ($changed -ge $started) {
        throw 'INF changed since PredialCheckApi started. Reconcile pending checker settings and verify DNC policy separately before retrying.'
    }
    $null = Confirm-AniInfIdentity $Path $checkService -Before $started
    return $started
}

function Confirm-AniRegistration($Plan) {
    # Providing the first credentials can activate an existing registration.
    if ($Plan.Activate) { Confirm-StoredAniPipelines $Plan.Name $Plan.Database }
    Confirm-CheckerRegistrations $Plan.ExistingNames
}

function New-AniPlan($Vars, [byte[]]$Bytes) {
    $name = $Vars['Octopus.Deployment.Tenant.Name']
    $url = $Vars['OutboundANI.ServiceURL']
    if (![string]::Equals($url,'https://api.outboundiq.cloud/assignment/batch',[StringComparison]::Ordinal)) {
        throw 'Require the approved HTTPS OutboundIQ batch endpoint.'
    }
    $key = Get-AniProviderKey $Vars
    $inf = Get-Settings $Bytes
    $database = Get-AniDatabase $inf
    # Recovery restarts ANI with the original file. A pending URL edit there
    # could otherwise become the destination for customer numbers and the key.
    $existingUrl = $inf.OutboundANI.ServiceURL
    if (![string]::IsNullOrWhiteSpace($existingUrl) -and
        ![string]::Equals($existingUrl,$url,[StringComparison]::Ordinal)) {
        throw 'Unapproved existing OutboundANI ServiceURL. Reconcile the provider endpoint separately before retrying.'
    }
    if (!$inf.System -or !$inf.Predictive) { throw 'Missing [System] or [Predictive] in the target INF.' }
    # Health endpoints bypass tenant validation. Mirror the checker's ASCII
    # rule for /predial/decide, leaving the dialler's blank-name fallback alone.
    $tenantName = $inf.System.TenantName
    if ($tenantName) {
        if ($tenantName -cnotmatch '\A[A-Za-z0-9_.-]{1,128}\z') {
            throw 'Invalid TenantName for x-tenant-id. Use 1-128 ASCII letters, digits, hyphens, underscores or periods.'
        }
        if ($tenantName -notin @($name,$Vars['Tenant.Tenant'])) {
            throw 'TenantName mismatch. Check the selected VM.'
        }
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
        # GetPrivateProfileString removes matching outer quotes before the checker parses CSV.
        if ($check[$k] -match '^([''"]).*\1$') {
            throw "Ambiguous CSV in $k. Leave the service name unquoted so Windows preserves field boundaries."
        }
        $fields = $check[$k].Split(',')
        if ($fields.Count -lt 2) { throw "Malformed $k." }
        # Campaign Manager splits on commas and retains quotes in names.
        # The checker removes them, so a list save could lose a DNC step.
        if ($fields[0] -match '[''"]') {
            throw "Ambiguous CSV in $k. Normalize quoted service names in both Campaign Manager and the checker before retrying."
        }
        if ($fields[1].Trim() -cnotmatch '\A(?:[^"]+|"[^"]+")\z') { throw "Ambiguous CSV in $k." }
        $n = $fields[0].Trim()
        $endpoint = $fields[1].Trim().Trim('"').Trim()
        if (!$n -or $names -contains $n -or $endpoint -notmatch '^https?://' -or
            ![Uri]::IsWellFormedUriString($endpoint,[UriKind]::Absolute)) { throw "Invalid or duplicate service at $k." }
        if ($n -in 'DncAPI','DoNotCall' -and
            ![string]::Equals($endpoint,'http://localhost:8108/noetica/api/DNC/predialcheck',[StringComparison]::OrdinalIgnoreCase)) {
            throw 'Unexpected DNC endpoint. Verify the local DNC predial route against DeployPredialCheck.'
        }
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
    if (!$check.DefaultPipeline -or $check.DefaultPipeline.Length -ge 1024) { throw 'Unsafe default pipeline.' }
    $defaultSteps = @(Read-PredialSteps $check.DefaultPipeline)
    $values = @{}
    $register = !$registered
    if ($register) {
        if ($svc.Count -ge 100) { throw 'No free ServiceN entry.' }
        $registered = 'OutboundANI'
        $values["PredialCheck|Service$($svc.Count+1)"] = "$registered,$aniPath/predialcheck"
    }
    $activate = $register -or [string]::IsNullOrWhiteSpace($existingUrl) -or
        [string]::IsNullOrWhiteSpace(([string]$inf.OutboundANI.ApiKey).Trim([char[]]'''"'))
    if ($activate) {
        foreach ($step in $defaultSteps) {
            if ($step.name -eq $registered -and $step.enabled) {
                throw 'Default pipeline would activate OB ANI. Reconcile the checker policy first.'
            }
        }
    }
    # Migrated sites can omit Essential. Preserve their current screening policy.
    # Match registry keys exactly. PowerShell string comparisons can ignore embedded nulls.
    $dncs = @($defaultSteps | Where-Object { $_.name -cmatch '\A(?:DncAPI|DoNotCall)\z' -and $_.enabled })
    if ($dncs.Count -ne 1 -or !$names.Contains($dncs[0].name) -or $dncs[0].name -eq $registered) {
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
    $plan = [pscustomobject]@{
        Database=$database
        Values=$values; Register=$register; Activate=$activate; Name=$registered; Ani=$ani; Dnc=$dnc
        # The ping cannot identify cached provider settings. A new registration
        # must start a fresh ANI instance even when the INF already matches.
        RestartAni=($ani -or $register)
        ExistingNames=$names
    }
    Confirm-AniRegistration $plan
    return $plan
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

function Confirm-AniManagerRoot {
    # The standard batch uses a drive-relative cd. Support the single-drive
    # fleet only. Resolve a bare registration against the running manager's
    # own bin and verify its account selected the same Synthesys installation.
    $managers = @(Get-CimInstance Win32_Process -Filter "Name = 'SynthesysCoreServices.exe'" -ErrorAction Stop)
    $expected = Join-Path $script:aniServerBin 'SynthesysCoreServices.exe'
    if ($managers.Count -ne 1 -or
        ![string]::Equals($managers[0].ExecutablePath,$expected,[StringComparison]::OrdinalIgnoreCase)) {
        throw 'Cannot identify one SynthesysCoreServices process in the reviewed Server\Bin.'
    }
    $manager = $managers[0]
    $owner = Invoke-CimMethod -InputObject $manager -MethodName GetOwnerSid -ErrorAction Stop
    if ($owner.ReturnValue -ne 0 -or $owner.Sid -notmatch '^S-1-\d+(-\d+)+$' -or !$manager.CreationDate) {
        throw 'Cannot identify the Control Program account or startup time.'
    }
    $drives = @(Get-CimInstance Win32_LogicalDisk -ErrorAction Stop | Where-Object { $_.DriveType -ne 5 -or $_.FileSystem })
    if ($drives.Count -ne 1 -or $drives[0].DeviceID -ne 'C:') {
        throw 'The Control Program drive-relative launcher requires a single C drive.'
    }
    $started = $manager.CreationDate.ToFileTimeUtc()
    $null = Confirm-AniInfIdentity $OctopusParameters['Noetica.Inf'] 'SynthesysCoreServices' $owner.Sid -Before $started
}

function Confirm-AniLauncher($Name,$Registered) {
    # Accept only the two-line dotnet script emitted by setup-api.ps1.
    # A matching filename alone does not identify the DLL started by the batch.
    $file = "Start$Name.bat"
    $batch = Join-Path $script:aniServerBin $file
    $reviewed = $script:aniVerifiedFiles[$Name]
    $app = [IO.Path]::GetDirectoryName($reviewed.Path)
    $port = if ($Name -eq $aniService) { 8122 } else { 8120 }
    try {
        if (![string]::Equals($Registered,$file,[StringComparison]::OrdinalIgnoreCase) -and
            ![string]::Equals($Registered,$batch,[StringComparison]::OrdinalIgnoreCase)) {
            throw 'Unexpected launcher registration.'
        }
        if ([IO.Path]::GetPathRoot($app) -ne [IO.Path]::GetPathRoot($batch)) { throw 'Different working drive.' }
        foreach ($item in ([IO.Path]::GetDirectoryName($script:aniServerBin)),$script:aniServerBin,$batch,
                ([IO.Path]::GetDirectoryName($app)),$app,$reviewed.Path) {
            if ([IO.File]::GetAttributes($item) -band [IO.FileAttributes]::ReparsePoint) { throw 'Indirect launch path.' }
        }
        if ([IO.Directory]::GetFiles($app,'dotnet.*').Length) { throw 'Local dotnet override.' }
        $raw = [IO.File]::ReadAllBytes($batch)
        $text = [Text.Encoding]::GetEncoding(28591).GetString($raw)
        $lines = $text.TrimEnd([char[]]"`r`n") -split '\r?\n'
        $directory = 'cd "' + $app.Substring(2) + '"'
        $start = 'start "' + $Name + '" dotnet ' + $Name + '.dll --urls "http://+:' + $port + '"'
        if ($text -match '[^\x20-\x7E\r\n]' -or $lines.Count -ne 2 -or
            ![string]::Equals($lines[0],$directory,[StringComparison]::OrdinalIgnoreCase) -or
            ![string]::Equals($lines[1],$start,[StringComparison]::OrdinalIgnoreCase) -or
            (Get-FileHash -LiteralPath $reviewed.Path -Algorithm SHA256 -ErrorAction Stop).Hash -cne $reviewed.Hash) {
            throw 'Unexpected launch commands or DLL.'
        }
    } catch {
        throw "Cannot verify $file in Noetica.ServerBinRoot. Check the registration, working directory, reviewed DLL and port against setup-api.ps1."
    }
}

function Get-ManagedApi($Name) {
    $targets = @(Resolve-Targets -targets @($Name))
    if ($targets.Count -ne 1) { throw "Control Program must list exactly one $Name." }
    # Resolve-Targets can match the display name alone. Check the actual
    # command before issuing a request, including every stop/start retry.
    if ($Name -in $aniService,$checkService) {
        $record = Get-ItemPropertyValue -LiteralPath $script:serviceManager -Name $targets[0].UUID -ErrorAction Stop
        $fields = ([string]$record).Split(',')
        if ($fields.Count -ne 5 -or ![string]::Equals($fields[0],$Name,[StringComparison]::OrdinalIgnoreCase) -or
            ![string]::Equals([IO.Path]::GetFileName($fields[2].Trim()),"Start$Name.bat",[StringComparison]::OrdinalIgnoreCase)) {
            throw "Conflicting Control Program launcher for $Name. Verify Start$Name.bat before retrying."
        }
        Confirm-AniManagerRoot
        Confirm-AniLauncher $Name $fields[2].Trim()
    }
    return $targets[0]
}

function Start-StoppedAniApi($Name,$Target,[int]$PreviousId) {
    # As in setup-api.ps1, Stopped can precede actual process exit.
    # Query all listeners to distinguish a free port from a failed query.
    $port = if ($Name -eq $aniService) { 8122 } else { 8120 }
    for ($attempt=1; $attempt -le 12; $attempt++) {
        $old = if ($PreviousId) { Get-CimInstance Win32_Process -Filter "ProcessId = $PreviousId" -ErrorAction Stop }
        if (!$old) {
            # A state-filtered CIM query can raise ObjectNotFound when no
            # sockets match. Filter locally and let real query errors propagate.
            $listeners = @(Get-NetTCPConnection -ErrorAction Stop | Where-Object { $_.State -eq 'Listen' })
            if ($listeners.Count -eq 0 -or $port -notin $listeners.LocalPort) {
                $current = Get-ManagedApi $Name
                if (!$Target.UUID -or $current.UUID -ne $Target.UUID -or $current.Status -ne 'Stopped') {
                    throw "Registration or status changed before starting $Name."
                }
                Start-Target -target $current
                return
            }
        }
        if ($attempt -lt 12) { Start-Sleep -Seconds 3 }
    }
    throw "Cannot confirm process exit and a free listener port for stopped $Name."
}

function Wait-AniControlReady($Stopping,$Service) {
    # Start-Target requires a changing TOD. The manager removes Request
    # before acting, so require a fresh idle heartbeat after a stop as well.
    $seconds = if ($Stopping) { 90 } else { 10 }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $previous = $null
    for ($read=0; $read -lt 2*$seconds; $read++) {
        if ($read) { Start-Sleep -Milliseconds 500 }
        $control = (Get-ItemProperty -Path $script:controlPanel -ErrorAction Stop).PSObject.Properties
        if ($clock.Elapsed.TotalSeconds -ge $seconds) { break }
        if ($null -ne $control['Request']) {
            if (!$Stopping -or $control['Request'].Value -ne "Stop:$($Stopping.UUID)") {
                throw 'Control Program request slot is busy. Check the pending request before retrying.'
            }
            $previous = $null
            continue
        }
        if (!$control['TOD'] -or [string]::IsNullOrWhiteSpace($control['TOD'].Value)) {
            throw 'Control Program heartbeat (TOD) is missing. Verify the manager version and status.'
        }
        $beat = $control['TOD'].Value
        if ($null -ne $previous -and $beat -ne $previous) {
            if (!$Stopping) { return }
            $current = Get-ManagedApi $Service
            if ($current.UUID -ne $Stopping.UUID) { throw 'Registration changed during stop.' }
            if ($current.Status -eq 'Stopped') { return $current }
        }
        $previous = $beat
    }
    if ($Stopping) { throw 'No confirmed stopped status with an idle request slot and fresh heartbeat within 90 seconds.' }
    throw 'Control Program heartbeat (TOD) did not advance. Verify the manager is responding.'
}

function Restart-ManagedApi($Name,[int]$PreviousId) {
    $target = Get-ManagedApi $Name
    if ($target.Status -eq 'Running') {
        Wait-AniControlReady
        $current = Get-ManagedApi $Name
        if (!$target.UUID -or $current.UUID -ne $target.UUID -or $current.Status -ne 'Running') {
            throw "Registration or status changed before stopping $Name."
        }
        $control = (Get-ItemProperty -Path $script:controlPanel -ErrorAction Stop).PSObject.Properties
        if ($null -ne $control['Request']) { throw 'Control Program request slot is busy before stop.' }
        if (!$control['TOD'] -or [string]::IsNullOrWhiteSpace($control['TOD'].Value)) { throw 'Control Program heartbeat disappeared before stop.' }
        $request = "Stop:$($target.UUID)"
        $script:aniOutstandingStop = "Unconfirmed $request for $Name. Check the Control Program request slot and service status. A delayed stop may still execute. Reconcile manually before retrying."
        try {
            New-ItemProperty -Path $script:controlPanel -Name Request -Value $request -ErrorAction Stop | Out-Null
            $target = Wait-AniControlReady -Stopping $target -Service $Name
            $script:aniOutstandingStop = $null
        } catch { throw "$script:aniOutstandingStop $($_.Exception.Message)" }
    }
    if ($target.Status -ne 'Stopped') { throw "$Name is transitioning. Review Control Program." }
    Start-StoppedAniApi $Name $target $PreviousId
}

function Confirm-AniHealth($Plan,[switch]$DirectOnly) {
    for ($attempt=1; $attempt -le 12; $attempt++) {
        try {
            $ping = Invoke-RestMethod "$aniPath/ping" -TimeoutSec 4 -MaximumRedirection 0
            if (!$ping.payload.version -or $ping.payload.name -ne $aniService) { throw 'Missing or unexpected API identity.' }
            if ($DirectOnly) { return }
            $expected = $Plan.ExistingNames
            if ($Plan.Register) { $expected = $expected + $Plan.Name }
            Confirm-CheckerRegistrations $expected
            $required = @($Plan.ExistingNames | Where-Object { $_ -in 'DncAPI','DoNotCall' }) + $Plan.Name
            $health = Invoke-RestMethod "$checker/health/services" -TimeoutSec 5 -MaximumRedirection 0
            foreach ($n in $required) {
                $ok = @($health.services | Where-Object { $_.name -ceq $n -and $_.available -is [bool] -and $_.available })
                if ($ok.Count -ne 1) { throw 'Missing or unhealthy registration.' }
            }
            return
        } catch {
            if ($attempt -eq 12) {
                if ($DirectOnly) { throw 'Local OutboundANIAPI ping validation failed.' }
                throw 'Local OB ANI or checker health validation failed.'
            }
            Start-Sleep -Seconds 3
        }
    }
}

function Restart-AniComponent($Service,[string[]]$CheckerNames,$Path,$Accounts,[switch]$Recovery) {
    # Never queue another request while a previous stop may still execute.
    if ($script:aniOutstandingStop) { throw $script:aniOutstandingStop }
    # Call only under the verified INF read lock, including during rollback.
    # Control Program can report Running before either API has read the INF.
    # Replacement changes the file ID. Resolve paths again under the lock.
    $null = Confirm-AniInfIdentity $Path $Service $Accounts[$Service]
    $target = if ($Recovery) { Get-ManagedApi $Service }
    if ($Recovery -and $target.Status -eq 'Stopped') {
        # A failed forward start can leave no process to inspect.
        $previousId = 0
        Start-StoppedAniApi $Service $target $previousId
    } else {
        $previous = Get-AniApiProcess $Service
        if ($previous.Sid -ne $Accounts[$Service]) { throw "The $Service account changed before restart." }
        $previousId = $previous.ProcessId
        Restart-ManagedApi $Service $previousId
    }
    # Require a fresh listener from the verified installation before pinging.
    # The checker preloads lists and probes registered endpoints before it
    # binds. Allow about six minutes for these steps, also during recovery.
    $limit = if ($Service -eq $checkService) { 121 } else { 12 }
    for ($attempt=1; $attempt -le $limit; $attempt++) {
        try { $current = Get-AniApiProcess $Service }
        catch {
            if ($attempt -eq $limit) { throw "Cannot verify the new $Service listener after restart." }
            Start-Sleep -Seconds 3
            continue
        }
        if ($current.ProcessId -ne $previousId) { break }
        if ($attempt -ge 12) { throw "$Service listener process did not change after restart. Check the Control Program launcher." }
        Start-Sleep -Seconds 3
    }
    if ($current.Sid -ne $Accounts[$Service]) { throw "The $Service account changed during restart. Verify its configuration." }
    $null = Confirm-AniInfIdentity $Path $Service $current.Sid
    if ($Service -eq $aniService) {
        # The controller resolves the singleton (and caches URL/key) on first use.
        Confirm-AniHealth -DirectOnly
    } else {
        # The checker loads its registrations before serving /plugins/names.
        for ($attempt=1; $attempt -le 12; $attempt++) {
            try {
                Confirm-CheckerRegistrations $CheckerNames
                break
            } catch {
                if ($attempt -eq 12) { throw 'PredialCheckApi did not report the expected registrations after restart. Check /plugins/names and the checker logs.' }
                Start-Sleep -Seconds 3
            }
        }
    }
    $ready = Get-AniApiProcess $Service
    if ($ready.ProcessId -ne $current.ProcessId -or $ready.Sid -ne $current.Sid) {
        throw "$Service listener changed during startup validation."
    }
    $null = Confirm-AniInfIdentity $Path $Service $ready.Sid
}

function Restore-AniConfiguration($Path,[byte[]]$Before,[byte[]]$After,$Touched,$Plan,$Accounts) {
    # A failed compare-and-replace can mean a competing edit, or another
    # process may already have restored the original. Verify the actual file.
    $report = @()
    try {
        Write-InfFileSafely -Path $Path -Bytes $Before -ExpectedBytes $After
    } catch {
        if ($_.Exception.Message -like '*Another process changed the INF*') {
            $report += 'Rollback conflict. The competing INF edit was preserved.'
        } else {
            $report += "Rollback write failed. $($_.Exception.Message)"
        }
    }

    $guard = $null
    $manual = @()
    try {
        # Keep the verified file readable but prevent replacement or writes
        # while the touched services reload it. Never restart on unknown bytes.
        $guard = [IO.File]::Open($Path,'Open','Read','Read')
        if (![Linq.Enumerable]::SequenceEqual($Before,[IO.File]::ReadAllBytes($Path))) {
            throw 'INF differs from the original.'
        }
        $report += 'Original INF verified.'
        foreach ($service in $Touched) {
            try { Restart-AniComponent $service $Plan.ExistingNames $Path $Accounts -Recovery }
            catch {
                $manual += $service
                $report += "Recovery restart failed for $service. $($_.Exception.Message)"
            }
        }
    } catch {
        $report += "Cannot verify the original INF for recovery. $($_.Exception.Message)"
        $manual = $Touched
    } finally {
        if ($guard) { $guard.Dispose() }
    }
    # A checker restarted outside this run may have loaded the temporary
    # registration. Never restart it blindly. Check even after an INF conflict.
    # Explicitly touched checkers were already probed or marked for recovery.
    if ($Plan.Register -and $Touched -notcontains $checkService) {
        try { Confirm-CheckerRegistrations $Plan.ExistingNames }
        catch {
            $manual += $checkService
            $report += 'Cannot confirm the original PredialCheckApi registrations. Check /plugins/names for a temporary ANI registration.'
        }
    }
    if ($Plan.Ani -and $Touched -notcontains $aniService) {
        # A lazy first request can observe the brief write even before the
        # restart guard passes. Do not restart on an unverified installation.
        $manual += $aniService
        $report += 'Check whether OutboundANIAPI cached the temporary provider settings.'
    }
    if ($manual.Count) {
        $report += "Reconcile the INF before manual recovery of $($manual -join ', '). Verify DNC screening before retrying."
    }
    return ($report -join ' ')
}

function Open-AniRestartGuard($Path,[byte[]]$Expected,$Action) {
    # Keep the validated bytes stable until the API responds with its loaded state.
    $guard = [IO.File]::Open($Path,'Open','Read','Read')
    try {
        if (![Linq.Enumerable]::SequenceEqual($Expected,[IO.File]::ReadAllBytes($Path))) {
            throw "INF changed before $Action."
        }
        return $guard
    } catch {
        $guard.Dispose()
        throw
    }
}

function Reset-AniCheckerCache($Path,$Plan,[byte[]]$Before,$Accounts) {
    # An already registered checker may still hold an enabled list after its
    # SQL step was disabled. Clear it while the provider is still unconfigured.
    $guard = Open-AniRestartGuard $Path $Before 'checker cache refresh'
    try {
        try {
            Restart-AniComponent $checkService $Plan.ExistingNames $Path $Accounts
        } catch {
            $failure = $_.Exception.Message
            try { Restart-AniComponent $checkService $Plan.ExistingNames $Path $Accounts -Recovery }
            catch { throw "Checker refresh and recovery failed before the provider write. Manually verify PredialCheckApi and DNC. $failure $($_.Exception.Message)" }
            throw "Checker refresh failed before the provider write. Checker restarted on the original INF. Verify DNC. $failure"
        }
        $started = Confirm-CheckerBaseline $Path
        Confirm-AniRegistration $Plan
        foreach ($alias in $Plan.ExistingNames) {
            if ($alias -in 'DncAPI','DoNotCall') { Confirm-DncAvailability $alias }
        }
        return $started
    } finally { $guard.Dispose() }
}

function Invoke-AniConfiguration($Path,$Plan,[byte[]]$Before) {
    $touched = @()
    $written = $false
    $after = $Before
    try {
        $accounts = Get-AniInfOwners $Path
        if ($plan.Values.Count) {
            $after = Get-AniUpdate $plan $Path $before
            # The checker caches destinations as well as names. A rotation
            # must not rely on a healthy name pointing to a different API.
            $checkerStarted = Confirm-CheckerBaseline $Path
            if ($plan.Activate -and !$plan.Register) {
                Confirm-AniRegistration $plan
                if ((Get-CheckerStartTime) -ne $checkerStarted) { throw 'Checker process changed before cache refresh.' }
                Wait-AniControlReady
                $checkerStarted = Reset-AniCheckerCache $Path $plan $before $accounts
            }
            Wait-AniControlReady
            if ((Get-CheckerStartTime) -ne $checkerStarted) { throw 'Checker process changed before configuration.' }
            Save-AniBackup $Path $before
            Write-InfFileSafely -Path $Path -Bytes $after -ExpectedBytes $before
            $written = $true
        }
        # Even a registration-only run may be the API's first request.
        $action = if ($plan.RestartAni) { "$aniService restart" } else { "$aniService ping" }
        $guard = Open-AniRestartGuard $Path $after $action
        try {
            foreach ($service in $aniService,$checkService) {
                $null = Confirm-AniInfIdentity $Path $service $accounts[$service]
            }
            if ($written) {
                $null = Confirm-AniInfIdentity $Path $checkService $accounts[$checkService] -Before $checkerStarted
                if ((Get-CheckerStartTime) -ne $checkerStarted) { throw 'Checker process changed before provider startup.' }
            }
            if ($plan.RestartAni) {
                $touched += $aniService
                Restart-AniComponent $aniService $null $Path $accounts
            } else {
                Confirm-AniHealth $plan -DirectOnly
            }
        } finally { $guard.Dispose() }
        if ($plan.Register) {
            # Provider startup can take time. Recheck the live set, stored pipelines
            # and the exact INF bytes before making the checker reload anything.
            Confirm-AniRegistration $plan
            $null = Confirm-AniInfIdentity $Path $checkService $accounts[$checkService] -Before $checkerStarted
            if ((Get-CheckerStartTime) -ne $checkerStarted) {
                throw 'Checker process changed during configuration. Verify its active DNC policy before retrying.'
            }
            $guard = Open-AniRestartGuard $Path $after 'checker restart'
            try {
                $touched += $checkService
                Restart-AniComponent $checkService ($plan.ExistingNames + $plan.Name) $Path $accounts
            } finally { $guard.Dispose() }
        }
        Confirm-AniHealth $plan
        if ($written -and !$plan.Register) {
            $null = Confirm-AniInfIdentity $Path $checkService $accounts[$checkService] -Before $checkerStarted
            if ((Get-CheckerStartTime) -ne $checkerStarted) { throw 'Checker process changed during provider configuration. Reconcile the ANI destination.' }
        }
        $null = Get-AniInfOwners $Path
        if ($written -and ![Linq.Enumerable]::SequenceEqual([byte[]]$after,[IO.File]::ReadAllBytes($Path))) {
            throw 'INF changed during service validation.'
        }

    } catch {
        $reason = $_.Exception.Message
        if ($written) {
            Write-Warning 'Configuration failed after writing the INF. Checking rollback and service recovery.'
            $recovery = Restore-AniConfiguration -Path $Path -Before $before -After $after -Touched $touched -Plan $plan -Accounts $accounts
            $reason += " $recovery"
        }
        throw "OB ANI configuration failed. $reason"
    }
    Write-Host "Local OB ANI and checker healthy. API settings changed: $($plan.Ani). OB ANI restarted: $($plan.RestartAni). Checker restarted: $($plan.Activate). Registration added: $($plan.Register)."
    Write-Host 'No provider lookup performed. Verify credentials and list activation separately.'
}
