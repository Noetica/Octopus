<#
.SYNOPSIS
    Writes the per-site "may speak" value for Live Person Detection to synthesys.inf (ENG-971).

.DESCRIPTION
    Sets [Campaign Manager] LivePersonDetectionPermitted in synthesys.inf from the Octopus tenant
    variable 'LivePersonDetectionPermitted'. The section is created if it does not exist.

    Campaign Manager reads this value to decide whether a site's lists are shown Live Person
    Detection and the settings that need it. Its read fails closed:
        "yes" (case-insensitive, trimmed)                     -> the site may speak; the settings show
        anything else / missing / blank / unreadable           -> the settings stay hidden
    This script therefore writes a single-line value verbatim and lets Campaign Manager interpret it.

    A missing or blank variable is NOT an error: it is logged and nothing is written, so the
    existing INF value remains in effect. To hide the settings again on a site that
    has the value, set the variable to "no"; this script never removes the key.

    Campaign Manager caches synthesys.inf, so restart it after this runbook for the change to apply.

    INF writing is delegated to Write-OctopusVariablesToInf.ps1.

.PARAMETER Permitted
    The value to write. Defaults to the Octopus variable $OctopusParameters['LivePersonDetectionPermitted'].

.PARAMETER InfPath
    Path to synthesys.inf. Defaults to the Octopus variable $OctopusParameters['Noetica.Inf'].

.PARAMETER WhatIf
    Shows what would be written without making any changes.

.EXAMPLE
    .\Write-LivePersonDetectionPermitted.ps1
    Writes the value of the Octopus tenant variable LivePersonDetectionPermitted into the INF named by Noetica.Inf.

.EXAMPLE
    .\Write-LivePersonDetectionPermitted.ps1 -Permitted yes -InfPath 'C:\Synthesys\etc\synthesys.inf'
    Writes [Campaign Manager] LivePersonDetectionPermitted=yes.

.NOTES
    See the ENG-971 spec (nub_specs specs/2026/eng-971-live-person-detection-as-lists-one-switch-covering),
    section 5, and its grill record (implementation question Q1).
    Runs under Windows PowerShell 5.1 and PowerShell 7. The shared writer keeps every other byte of
    synthesys.inf as it was under both editions (DEF-323).
#>

#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory = $false)]
    [string]$Permitted,

    [Parameter(Mandatory = $false)]
    [string]$InfPath
)

$Section      = 'Campaign Manager'
$Key          = 'LivePersonDetectionPermitted'
$VariableName = 'LivePersonDetectionPermitted'

# Get the value from the Octopus variable if not provided as a parameter.
if (-not $PSBoundParameters.ContainsKey('Permitted')) {
    if ($OctopusParameters -and $OctopusParameters[$VariableName]) {
        $Permitted = $OctopusParameters[$VariableName]
    }
}

# A missing or blank variable leaves the existing INF value in effect.
# Do not fail the deployment over it -- warn and write nothing.
if ([string]::IsNullOrWhiteSpace($Permitted)) {
    Write-Warning "$VariableName is not set (or blank). The existing INF value is unchanged. To disable Live Person Detection, run with 'no' and restart Campaign Manager."
    return
}

if ($Permitted -match '[\r\n]') {
    throw "$VariableName must fit on one INF line."
}

if ([string]::IsNullOrWhiteSpace($InfPath) -and $OctopusParameters -and $OctopusParameters['Noetica.Inf']) {
    $InfPath = $OctopusParameters['Noetica.Inf']
}

if ([string]::IsNullOrWhiteSpace($InfPath)) {
    Write-Error "INF file path not provided. Use -InfPath or set Octopus variable 'Noetica.Inf'."
    exit 1
}

$scriptRoot     = Split-Path -Parent $MyInvocation.MyCommand.Path
$writeInfScript = Join-Path $scriptRoot 'Write-OctopusVariablesToInf.ps1'

if (-not (Test-Path $writeInfScript)) {
    Write-Error "Could not find Write-OctopusVariablesToInf.ps1 at: $writeInfScript"
    exit 1
}

Write-Host "Writing INF value:"
Write-Host "  File:    $InfPath"
Write-Host "  Section: [$Section]"
Write-Host "  Key:     $Key"
Write-Host "  Value:   '$Permitted'"

if (-not $PSCmdlet.ShouldProcess($InfPath, "Set [$Section] $Key to '$Permitted'")) {
    return
}

# The helper resolves values via $OctopusParameters. Inject the value under the key used in the
# mapping so the helper works with or without an Octopus context.
$OctopusParameters = @{ $VariableName = $Permitted }

$params = @{
    Mappings              = @("$Section|$Key|$VariableName")
    InfPath               = $InfPath
    CreateMissingSections = $true
}

& $writeInfScript @params -Confirm:$false -ErrorAction Stop

# Read the value back using the writer's encoding rules, not PowerShell's Default (UTF-8 under
# PowerShell 7), so a correct write is never reported as a failure (DEF-323):
#   - a byte order mark names the encoding;
#   - otherwise a file that is valid UTF-8 and holds non-ASCII text is UTF-8;
#   - otherwise the system ANSI code page.
$infBytes = [System.IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $InfPath -ErrorAction Stop).ProviderPath)
$prefix = [BitConverter]::ToString($infBytes, 0, [Math]::Min(4, $infBytes.Length))
$bomCodePage = switch -Wildcard ($prefix) {
    'FF-FE-00-00' { 12000; break }
    '00-00-FE-FF' { 12001; break }
    'EF-BB-BF*'   { 65001; break }
    'FF-FE*'      { 1200; break }
    'FE-FF*'      { 1201; break }
}
if ($bomCodePage) {
    $readEncoding = [System.Text.Encoding]::GetEncoding($bomCodePage)
    $preambleLength = $readEncoding.GetPreamble().Length
}
else {
    $preambleLength = 0
    $readEncoding = $null
    try {
        $asUtf8 = (New-Object System.Text.UTF8Encoding($false, $true)).GetString($infBytes)
        if ($asUtf8 -match '[^\x00-\x7F]') { $readEncoding = [System.Text.Encoding]::UTF8 }
    }
    catch [System.Text.DecoderFallbackException] { }
    if ($null -eq $readEncoding) {
        if ($PSVersionTable.PSEdition -eq 'Core') { $readEncoding = [System.Text.Encoding]::GetEncoding(0) }
        else { $readEncoding = [System.Text.Encoding]::Default }
    }
}
$infText = $readEncoding.GetString($infBytes, $preambleLength, $infBytes.Length - $preambleLength)

$inSection = $false
$current = $null
foreach ($line in ($infText -split "\r\n|\n|\r")) {
    if ($line -match '^\s*\[(.+)\]\s*$') {
        $inSection = ($matches[1] -eq $Section)
        continue
    }
    if ($inSection -and $line -match ('^\s*' + [regex]::Escape($Key) + '\s*=(.*)$')) {
        $current = $matches[1]
        break
    }
}
if ($current -cne $Permitted) {
    throw "Verification failed for [$Section] $Key in $InfPath. Expected '$Permitted', read '$current'."
}
Write-Host "Verified: [$Section] $Key = '$current'" -ForegroundColor Cyan
Write-Host "Restart Campaign Manager for the change to apply (it caches synthesys.inf)."
