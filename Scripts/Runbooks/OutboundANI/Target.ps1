# Both API DLLs report FileVersion 1.0.0.0. Verify the actual package content.
function Confirm-AniPackages($Vars, $Packages) {
    $verified = @{}
    $root = [string]$Vars['Noetica.AppRoot']
    $bin = ([string]$Vars['Noetica.ServerBinRoot']).TrimEnd('\')
    if (![string]::Equals($bin,'C:\Synthesys\Server\Bin',[StringComparison]::OrdinalIgnoreCase)) {
        throw 'Review Noetica.ServerBinRoot. Expected the local Synthesys Server\Bin directory.'
    }
    if ($root.TrimEnd('\') -ne 'C:\Synthesys\NoeticaAPIs') {
        throw 'Review Noetica.AppRoot. Expected the standard Synthesys API directory.'
    }
    foreach ($app in $checkService,$aniService,$pdService) {
        $ext = if ($app -eq $pdService) { 'exe' } else { 'dll' }
        $file = Join-Path $root "$app\$app.$ext"
        $catalogue = $Packages.$app
        $versions = @($catalogue.psobject.Properties.Name)
        if (!$versions.Count) { throw "Missing package catalogue for $app." }
        if ($app -ne $pdService) {
            $setting = if ($app -eq $aniService) { 'OutboundANI.AniRelease' } else { 'OutboundANI.CheckerRelease' }
            $versions = @([string]$Vars[$setting] -split ',' | ForEach-Object { $_.Trim() })
            foreach ($version in $versions) {
                if (!$version -or $catalogue.psobject.Properties.Name -cnotcontains $version) {
                    throw "Review $setting and Packages.json. Only reviewed versions are allowed."
                }
            }
        }
        $help = "Use the separate $app deployment process for a compatible release ($($versions -join ', '))."
        if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing $file. $help" }
        $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256 -ErrorAction Stop).Hash
        $matchesVersion = @($versions | Where-Object { $catalogue.$_ -eq $hash })
        if ($matchesVersion.Count -eq 0) { throw "Version check failed for $file. $help" }
        $verified[$app] = @{Path=$file;Hash=$hash}
        Write-Host "Verified $app against $($matchesVersion -join ', ')."
    }
    $script:aniVerifiedFiles = $verified
    $script:aniServerBin = $bin
}

function Confirm-DncAvailability($Name) {
    try {
        $health = Invoke-RestMethod "$checker/health/services" -TimeoutSec 8 -MaximumRedirection 0
    } catch {
        throw 'Cannot query PredialCheckApi on localhost:8120. Check service status and health logs.'
    }
    $registered = @($health.services | Where-Object { $_.name -ceq $Name })
    if ($registered.Count -ne 1) {
        throw "PredialCheckApi does not report exactly one $Name. Verify the registration and restart the checker after migration."
    }
    if ($registered[0].available -isnot [bool] -or !$registered[0].available) {
        throw "DNC is unavailable. Check $Name and the PredialCheckApi health logs before retrying."
    }
}

function Invoke-AniTarget($Phase,$Vars,$Packages) {
    Confirm-AniScope $Vars -Target
    if ($Phase -notin 'Preflight','Configure') { throw 'Unknown target action.' }
    $path = $Vars['Noetica.Inf']
    if ($path -ne 'C:\Synthesys\Etc\synthesys.inf') { throw 'Review Noetica.Inf. Expected the standard Synthesys INF path.' }
    Confirm-AniPackages $Vars $Packages
    $before = Read-AniTargetInf $path
    Confirm-PredialMigration $path (Get-AniDatabase (Get-Settings $before))
    $plan = New-AniPlan $Vars $before
    foreach ($service in $aniService,$checkService,$pdService) {
        if ((Get-ManagedApi $service).Status -ne 'Running') {
            throw "$service must be running. Review its Control Program status before retrying."
        }
    }
    foreach ($alias in $plan.ExistingNames) {
        if ($alias -in 'DncAPI','DoNotCall') { Confirm-DncAvailability $alias }
    }
    if (!(Test-NetConnection api.outboundiq.cloud -Port 443 -InformationLevel Quiet)) {
        throw 'Check HTTPS egress to api.outboundiq.cloud.'
    }
    if ($Phase -eq 'Preflight') {
        if ($plan.Values.Count) {
            $null = Confirm-CheckerBaseline $path
            $null = Get-AniUpdate $plan $path $before
            Wait-AniControlReady
        }
        Write-Host "Checks passed. Restart OB ANI: $($plan.RestartAni). Restart checker: $($plan.Activate)."
        return
    }
    Confirm-AniPackages $Vars $Packages
    Invoke-AniConfiguration $path $plan $before
}
