<#
.SYNOPSIS
    Installs .NET 10 Runtime if not already installed.

.DESCRIPTION
    Checks if .NET 10 Runtime is installed on the machine. If not present,
    downloads and installs it silently without requiring a reboot.

    Installed means an x64 release build (10.<minor>.<patch>, no prerelease suffix) of the requested
    type at the x64 install location: DOTNET_ROOT if set, else the install location the x64
    installer registers under HKLM\SOFTWARE\dotnet\Setup, else Program Files\dotnet. The dotnet
    first on the PATH is not what decides: it can be an x86 or a preview-only install, which an x64
    release build of a service cannot run on. The RemoveLegacyCallLogger runbook makes the same
    check. But the services' generated start commands do run "dotnet <App>.dll" through the PATH,
    so when the first dotnet there is another install, it must be able to run the DLL as well;
    otherwise the runbook fails and says what to change on the PATH, since installing again would
    not help.

.PARAMETER RuntimeType
    The type of .NET runtime to install: 'Runtime', 'AspNetCore', 'Desktop', or 'SDK'.
    Defaults to 'Runtime'.

.PARAMETER Force
    Force installation even if .NET 10 is already detected.

.PARAMETER Launcher
    How the services this runbook prepares for are started. 'Dotnet', the default, is the API
    template's generated "start <App> dotnet <App>.dll": the first dotnet on the PATH runs the
    service, so that dotnet is checked too. 'AppHost' is a service started by its own executable
    (CallLogger.exe for the ENG-1212 cutover): the apphost finds the runtime through DOTNET_ROOT, the
    registered install location or Program Files, never the PATH, so only the x64 install is checked.

.PARAMETER DotnetPath
    The dotnet host asked what is installed. By default the x64 install location is resolved as
    described above. Set it only to test the runbook against another host.

.PARAMETER LauncherDotnetPath
    With -Launcher Dotnet, the dotnet the services' generated start commands run. setup-api.ps1
    writes "start <App> dotnet <App>.dll", so by default this is the first dotnet on the machine
    PATH, read afresh from the registry. When it is not the x64 install above, it must itself be an
    x64 host with the requested release, or the services cannot start whatever is installed: the
    runbook then fails and says what to change on the PATH. Set it only to test the runbook.

.PARAMETER WhatIf
    Shows what would happen without making any changes.

.EXAMPLE
    .\InstallDotNet10.ps1
    Installs .NET 10 Runtime if not already installed.

.EXAMPLE
    .\InstallDotNet10.ps1 -RuntimeType AspNetCore
    Installs ASP.NET Core 10 Runtime if not already installed.

.EXAMPLE
    .\InstallDotNet10.ps1 -RuntimeType SDK
    Installs .NET 10 SDK if not already installed.

.EXAMPLE
    .\InstallDotNet10.ps1 -Launcher AppHost
    For a service started by its own executable, such as CallLogger.exe: installs the x64 runtime if
    it is not already installed, without checking which dotnet is first on the PATH.

.NOTES
    Requires administrative privileges.
    Run PowerShell as Administrator.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Runtime', 'AspNetCore', 'Desktop', 'SDK')]
    [string]$RuntimeType = 'Runtime',

    [Parameter(Mandatory = $false)]
    [switch]$Force,

    [Parameter(Mandatory = $false)]
    [ValidateSet('Dotnet', 'AppHost')]
    [string]$Launcher = 'Dotnet',

    [Parameter(Mandatory = $false)]
    [string]$DotnetPath,

    [Parameter(Mandatory = $false)]
    [string]$LauncherDotnetPath
)

$ErrorActionPreference = 'Stop'

# .NET 10 version to install (update as needed)
$DotNetMajorVersion = 10
$DotNetVersion = "10.0.0"
# The SDK is published under its own version: 10.0.100 is the SDK for runtime 10.0.0.
$DotNetSdkVersion = "10.0.100"

# Download URLs (update these when .NET 10 is released)
$DownloadUrls = @{
    'Runtime'    = "https://download.visualstudio.microsoft.com/download/pr/dotnet-runtime-$DotNetVersion-win-x64.exe"
    'AspNetCore' = "https://download.visualstudio.microsoft.com/download/pr/aspnetcore-runtime-$DotNetVersion-win-x64.exe"
    'Desktop'    = "https://download.visualstudio.microsoft.com/download/pr/windowsdesktop-runtime-$DotNetVersion-win-x64.exe"
    'SDK'        = "https://download.visualstudio.microsoft.com/download/pr/dotnet-sdk-$DotNetVersion-win-x64.exe"
}

function Resolve-DotnetHost([string]$Explicit) {
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) { return $Explicit }
    foreach ($name in @('DOTNET_ROOT_X64', 'DOTNET_ROOT')) {
        $root = [Environment]::GetEnvironmentVariable($name)
        if ($root -and (Test-Path -LiteralPath $root -PathType Container)) { return (Join-Path $root 'dotnet.exe') }
    }
    try {
        $hive = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry32)
        try {
            $key = $hive.OpenSubKey('SOFTWARE\dotnet\Setup\InstalledVersions\x64')
            if ($null -ne $key) {
                try {
                    $location = [string]$key.GetValue('InstallLocation')
                    if (-not [string]::IsNullOrWhiteSpace($location)) { return (Join-Path $location 'dotnet.exe') }
                }
                finally { $key.Close() }
            }
        }
        finally { $hive.Close() }
    }
    catch { }
    $programFiles = [Environment]::GetEnvironmentVariable('ProgramW6432')
    if ([string]::IsNullOrWhiteSpace($programFiles)) { $programFiles = $env:ProgramFiles }
    return (Join-Path $programFiles 'dotnet\dotnet.exe')
}

function Resolve-LauncherHost([string]$Explicit) {
    # The dotnet that "start <App> dotnet <App>.dll" runs: the first on the PATH as a new process
    # sees it, so the machine and user PATH are read afresh from the registry (an install made a
    # moment ago has added itself there, not to this process). $null when there is none.
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) { return $Explicit }
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = (@($machinePath, $userPath, $env:Path) | Where-Object { $_ } | ForEach-Object { $_ -split ';' } | Where-Object { $_ } | Select-Object -Unique) -join ';'
    $command = Get-Command dotnet -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $command) { return $null }
    return $command.Source
}

function Test-HostHasRelease([string]$DotnetHost, [int]$MajorVersion, [string]$Type) {
    # True when $DotnetHost is an x64 host that lists a release build of the requested type.
    try {
        $hostInfo = @(& $DotnetHost --info) -join "`n"
        if ($hostInfo -notmatch '(?m)^Host:\s*\n[ \t]+Version:[^\n]*\n[ \t]+Architecture:[ \t]+x64[ \t\r]*$') {
            Write-Host "The dotnet host at $DotnetHost does not report an x64 host."
            return $false
        }

        # A release version is <major>.<minor>.<patch> followed by a space; a prerelease suffix
        # (10.0.0-rc.2) does not count. A release build does not roll forward onto a preview.
        if ($Type -eq 'SDK') {
            $listed = @(& $DotnetHost --list-sdks | ForEach-Object { "$_" })
            $pattern = "^$MajorVersion\.\d+\.\d+ "
        }
        else {
            $runtimeName = switch ($Type) {
                'Runtime'    { 'Microsoft.NETCore.App' }
                'AspNetCore' { 'Microsoft.AspNetCore.App' }
                'Desktop'    { 'Microsoft.WindowsDesktop.App' }
            }
            $listed = @(& $DotnetHost --list-runtimes | ForEach-Object { "$_" })
            $pattern = '^' + [regex]::Escape($runtimeName) + " $MajorVersion\.\d+\.\d+ "
        }
        if ($LASTEXITCODE -ne 0) {
            Write-Host "The dotnet host at $DotnetHost could not list what is installed (exit code $LASTEXITCODE)."
            return $false
        }

        $installed = @($listed | Where-Object { $_ -match $pattern })
        if ($installed.Count -gt 0) {
            Write-Host "Found: $($installed[0])"
            return $true
        }
        Write-Host "No x64 release .NET $MajorVersion ($Type) at $DotnetHost. It lists: $($listed -join '; ')"
        return $false
    }
    catch {
        Write-Host "Could not query the dotnet host at ${DotnetHost}: $_"
        return $false
    }
}

function Test-DotNetInstalled {
    # True only when an x64 release build of the requested type and major version is installed at
    # the x64 install location, and the dotnet the services' start commands run can run it too.
    # The first version of this check asked whichever dotnet was first on the PATH and took any
    # 10.x line, including an x86 or preview-only install, for "installed".
    # When the x64 install is fine but the PATH leads the start commands to another dotnet that
    # cannot run the DLL, installing again changes nothing: $script:launcherProblem then holds the
    # message and the caller fails with it.
    param(
        [int]$MajorVersion,
        [string]$Type
    )

    $script:launcherProblem = $null
    Write-Host "Checking for an x64 release .NET $MajorVersion ($Type)..."

    $dotnetHost = Resolve-DotnetHost $script:DotnetPath
    if (-not (Test-Path -LiteralPath $dotnetHost -PathType Leaf)) {
        Write-Host "No dotnet host at $dotnetHost."
        return $false
    }
    Write-Host "dotnet host: $dotnetHost"
    if (-not (Test-HostHasRelease $dotnetHost $MajorVersion $Type)) { return $false }

    if ($script:Launcher -eq 'AppHost') {
        Write-Host 'The services start by their own executable (apphost), which finds this install through DOTNET_ROOT, the registered install location or Program Files, never the PATH. The PATH is not checked.'
        return $true
    }

    $launcher = Resolve-LauncherHost $script:LauncherDotnetPath
    if ($null -eq $launcher -or -not (Test-Path -LiteralPath $launcher -PathType Leaf)) {
        Write-Host "No dotnet on the PATH: the services' start commands (dotnet <App>.dll) could not find one. The installer adds the x64 install to the machine PATH."
        return $false
    }
    if ([string]::Equals((Convert-Path -LiteralPath $launcher), (Convert-Path -LiteralPath $dotnetHost), [StringComparison]::OrdinalIgnoreCase)) {
        Write-Host "The start commands run the same host: $launcher"
        Write-Host 'Note: a service inherits the PATH the Control Program had when it started. If the PATH was changed since, restart the Control Program (Synthesys Core Services) before deploying.'
        return $true
    }
    Write-Host "The start commands run a different dotnet, first on the PATH: $launcher. Checking it too..."
    if (Test-HostHasRelease $launcher $MajorVersion $Type) { return $true }
    $script:launcherProblem = "The x64 release .NET $MajorVersion ($Type) is installed at $dotnetHost, but the dotnet the services' start commands run (dotnet <App>.dll, so the first dotnet on the PATH, $launcher) cannot run it (see the check above). Installing again changes nothing. Put the folder of $dotnetHost before the folder of $launcher on the machine PATH, or remove that other install, then restart the Control Program (Synthesys Core Services): it hands every service it starts its own PATH, read when it started. Then run this runbook again."
    return $false
}
function Get-DotNetInstallerUrl {
    param(
        [string]$Type,
        [string]$Version
    )

    # Use the official dotnet-install script to get the correct URL
    # For now, construct based on known pattern
    $baseUrl = "https://builds.dotnet.microsoft.com/dotnet"
    
    switch ($Type) {
        'Runtime' {
            return "$baseUrl/Runtime/$Version/dotnet-runtime-$Version-win-x64.exe"
        }
        'AspNetCore' {
            return "$baseUrl/aspnetcore/Runtime/$Version/aspnetcore-runtime-$Version-win-x64.exe"
        }
        'Desktop' {
            return "$baseUrl/WindowsDesktop/$Version/windowsdesktop-runtime-$Version-win-x64.exe"
        }
        'SDK' {
            return "$baseUrl/Sdk/$Version/dotnet-sdk-$Version-win-x64.exe"
        }
    }
}

function Install-DotNetRuntime {
    param(
        [string]$InstallerPath
    )

    Write-Host "Installing .NET $DotNetMajorVersion ($RuntimeType)..."
    
    $arguments = @('/install', '/quiet', '/norestart')
    
    $process = Start-Process -FilePath $InstallerPath -ArgumentList $arguments -Wait -PassThru -NoNewWindow
    
    return $process.ExitCode
}

# Main script execution
Write-Host "============================================"
Write-Host ".NET $DotNetMajorVersion Installation Script"
Write-Host "Runtime Type: $RuntimeType"
Write-Host "Launcher: $Launcher"
Write-Host "============================================"

# Check if already installed
$isInstalled = Test-DotNetInstalled -MajorVersion $DotNetMajorVersion -Type $RuntimeType

if ($isInstalled -and -not $Force) {
    Write-Host ".NET $DotNetMajorVersion ($RuntimeType) is already installed." -ForegroundColor Green
    Write-Host "Use -Force to reinstall."
    exit 0
}

if ($isInstalled -and $Force) {
    Write-Host ".NET $DotNetMajorVersion ($RuntimeType) is installed, but -Force specified. Reinstalling..."
}

if ($null -ne $script:launcherProblem) {
    Write-Error $script:launcherProblem
    exit 1
}

if (-not $isInstalled) {
    Write-Host ".NET $DotNetMajorVersion ($RuntimeType) x64 release is not installed. Installing..." -ForegroundColor Yellow
}

# Download the installer
$installerVersion = if ($RuntimeType -eq 'SDK') { $DotNetSdkVersion } else { $DotNetVersion }
$installerUrl = Get-DotNetInstallerUrl -Type $RuntimeType -Version $installerVersion
Write-Host "Installer: $installerUrl"
$installerFileName = Split-Path $installerUrl -Leaf
$tempPath = Join-Path $env:TEMP $installerFileName

if ($PSCmdlet.ShouldProcess(".NET $DotNetMajorVersion $RuntimeType", "Download and Install")) {
    Write-Host "Downloading installer from: $installerUrl"
    
    try {
        # Use TLS 1.2
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        
        $webClient = New-Object System.Net.WebClient
        $webClient.DownloadFile($installerUrl, $tempPath)
        Write-Host "Downloaded to: $tempPath"
    }
    catch {
        Write-Error "Failed to download installer: $_"
        exit 1
    }

    # Verify download
    if (-not (Test-Path $tempPath)) {
        Write-Error "Installer file not found after download."
        exit 1
    }

    # Verify Authenticode signature before executing — guards against a compromised
    # download endpoint or a man-in-the-middle substitution.
    Write-Host "Verifying installer signature..."
    $sig = Get-AuthenticodeSignature -FilePath $tempPath
    if ($sig.Status -ne 'Valid') {
        Remove-Item $tempPath -Force -ErrorAction SilentlyContinue
        Write-Error "Installer signature is invalid or untrusted (status: $($sig.Status)). Aborting installation."
        exit 1
    }
    if ($sig.SignerCertificate.Subject -notmatch 'Microsoft') {
        Remove-Item $tempPath -Force -ErrorAction SilentlyContinue
        Write-Error "Installer is not signed by Microsoft (signer: $($sig.SignerCertificate.Subject)). Aborting installation."
        exit 1
    }
    Write-Host "Signature verified: $($sig.SignerCertificate.Subject)"

    # Install
    $exitCode = Install-DotNetRuntime -InstallerPath $tempPath

    # Clean up
    Remove-Item $tempPath -Force -ErrorAction SilentlyContinue

    # Check result
    switch ($exitCode) {
        0 {
            Write-Host ".NET $DotNetMajorVersion ($RuntimeType) installed successfully." -ForegroundColor Green
        }
        1641 {
            Write-Host ".NET $DotNetMajorVersion ($RuntimeType) installed successfully. A reboot is required." -ForegroundColor Yellow
        }
        3010 {
            Write-Host ".NET $DotNetMajorVersion ($RuntimeType) installed successfully. A reboot is required." -ForegroundColor Yellow
        }
        default {
            Write-Error "Installation failed with exit code: $exitCode"
            exit $exitCode
        }
    }

    # Verify installation. The prerequisite is only satisfied when the x64 release is now found where
    # the services will look for it, so a failed check fails the runbook rather than warn: the
    # installer may have asked for a reboot (exit codes 1641 and 3010), or DOTNET_ROOT may point at
    # an install the installer did not update.
    $verifyInstalled = Test-DotNetInstalled -MajorVersion $DotNetMajorVersion -Type $RuntimeType
    if ($verifyInstalled) {
        Write-Host "Verified: .NET $DotNetMajorVersion ($RuntimeType) is now installed." -ForegroundColor Cyan
    }
    elseif ($null -ne $script:launcherProblem) {
        Write-Error $script:launcherProblem
        exit 1
    }
    elseif ($exitCode -eq 1641 -or $exitCode -eq 3010) {
        Write-Error "Installation completed and asked for a reboot, and the x64 release .NET $DotNetMajorVersion ($RuntimeType) is not found yet. Reboot, then run this runbook again to confirm it before deploying."
        exit 1
    }
    else {
        Write-Error "Installation completed but the x64 release .NET $DotNetMajorVersion ($RuntimeType) is still not found where the services will look for it (see the check above). If DOTNET_ROOT or DOTNET_ROOT_X64 points at another install, correct it, then run this runbook again."
        exit 1
    }
}
