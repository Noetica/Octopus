#Requires -Version 5.1
# Build standalone scripts for the three classic Octopus actions. No external calls.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OutputDirectory)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot\..\..").Path
$writer = Get-Content "$root\Runbooks\Write-OctopusVariablesToInf.ps1" -Raw
$logger = Get-Content "$root\utils\file-logger.ps1" -Raw
$control = Get-Content "$root\utils\control-service.ps1" -Raw
$include = '. "$script:scriptPath\file-logger.ps1"'
if (!$control.Contains($include) -or !$control.Contains('function Start-Target')) {
    throw 'Review control-service dependencies before rebuilding.'
}
$control = $control.Replace($include,$logger)
$ast = [scriptblock]::Create($writer).Ast
$swap = $ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Write-InfFileSafely'},$false).Extent.Text
if (!$swap) { throw 'Cannot locate shared atomic INF writer.' }
# Reuse the standalone CallLogger runbook's Windows volume/file-index check.
# Include only its type declaration and Get-FileIdentity, never its actions.
$legacy = Get-Content "$root\Runbooks\RemoveLegacyCallLogger.ps1" -Raw
$statements = [scriptblock]::Create($legacy).Ast.EndBlock.Statements
$identityType = @($statements | Where-Object {
    $_ -is [Management.Automation.Language.IfStatementAst] -and
    $_.Extent.Text.Contains('public static class FileIdentity {')
})
$identityFunction = @($statements | Where-Object {
    $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Get-FileIdentity'
})
if ($identityType.Count -ne 1 -or $identityFunction.Count -ne 1) { throw 'Review the shared Windows file identity helper.' }
$packages = Get-Content "$PSScriptRoot\Packages.json" -Raw | ConvertFrom-Json
foreach ($name in 'PredialCheckApi','OutboundANIAPI','PredictiveDialler') {
    if (!$packages.$name.psobject.Properties.Name) { throw "Missing $name in Packages.json." }
    foreach ($entry in $packages.$name.psobject.Properties) {
        if ($entry.Name -notmatch '^\d{4}\.\d+\.\d+$' -or $entry.Value -notmatch '^[A-Fa-f0-9]{64}$') {
            throw "Invalid release or SHA-256 in $name."
        }
    }
}
$data = (ConvertTo-Json -InputObject $packages -Depth 5 -Compress).Replace("'","''")
$gate = @(
    '$ErrorActionPreference = "Stop"'
    (Get-Content "$PSScriptRoot\Scope.ps1" -Raw)
    'Confirm-AniScope $OctopusParameters'
) -join [Environment]::NewLine
$target = @(
    $gate
    'Confirm-AniScope $OctopusParameters -Target'
    '$script:appName = "ConfigureOutboundANI"'
    $control
    $swap
    $identityType[0].Extent.Text
    $identityFunction[0].Extent.Text
    'function Invoke-InfWriter {'
    $writer.Replace($swap,'')
    '}'
    (Get-Content "$PSScriptRoot\Tenant.ps1" -Raw)
    (Get-Content "$PSScriptRoot\Target.ps1" -Raw)
    ('$approvedPackages = ConvertFrom-Json -InputObject ''' + $data + '''')
) -join [Environment]::NewLine
$dir = [IO.Directory]::CreateDirectory($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)).FullName
foreach ($label in 'Check Talkdesk tenant','Preflight','Configure') {
    $body = $gate
    if ($label -ne 'Check Talkdesk tenant') {
        $body = $target + [Environment]::NewLine + "Invoke-AniTarget $label " + '$OctopusParameters $approvedPackages'
    }
    [void][scriptblock]::Create($body)
    [IO.File]::WriteAllText((Join-Path $dir "$label.ps1"),$body)
}
Write-Host "Built three Octopus actions in $dir."
