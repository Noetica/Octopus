<#
.SYNOPSIS
    Tests for the "already installed" check in Scripts\Runbooks\InstallDotNet10.ps1.

.DESCRIPTION
    Every case runs the runbook with -WhatIf against a fake dotnet host in a temp folder, so nothing
    is downloaded or installed. The runbook must report .NET 10 as installed only when the host is
    x64 and lists a release build of the requested type, and must otherwise go on to the install.

        powershell -NoProfile -File .\Tests\InstallDotNet10.Tests.ps1
        pwsh       -NoProfile -File .\Tests\InstallDotNet10.Tests.ps1

    Exits 0 when every case passes, 1 otherwise. Pure ASCII.
#>

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $root 'Scripts\Runbooks\InstallDotNet10.ps1'

$script:passes = 0
$script:failures = 0
function Pass([string]$Name) { $script:passes++; Write-Host "PASS  $Name" -ForegroundColor Green }
function Fail([string]$Name, [string]$Detail) { $script:failures++; Write-Host "FAIL  $Name" -ForegroundColor Red; if ($Detail) { Write-Host "      $Detail" } }
function Check([string]$Name, [bool]$Condition, [string]$Detail) { if ($Condition) { Pass $Name } else { Fail $Name $Detail } }

$runtime10 = 'Microsoft.NETCore.App 10.0.1 [C:\Program Files\dotnet\shared\Microsoft.NETCore.App]'
$runtime10Minor = 'Microsoft.NETCore.App 10.12.3 [C:\Program Files\dotnet\shared\Microsoft.NETCore.App]'
$runtime10Preview = 'Microsoft.NETCore.App 10.0.0-rc.2.25502.107 [C:\Program Files\dotnet\shared\Microsoft.NETCore.App]'
$runtime8 = 'Microsoft.NETCore.App 8.0.22 [C:\Program Files\dotnet\shared\Microsoft.NETCore.App]'
$aspnet10 = 'Microsoft.AspNetCore.App 10.0.1 [C:\Program Files\dotnet\shared\Microsoft.AspNetCore.App]'
$sdk10 = '10.0.100 [C:\Program Files\dotnet\sdk]'
$sdk10Preview = '10.0.100-preview.7.25380.108 [C:\Program Files\dotnet\sdk]'

function New-FakeDotnet {
    # A temp folder with a dotnet.cmd that answers --info, --list-runtimes and --list-sdks.
    param([string[]]$Runtimes = @(), [string[]]$Sdks = @(), [string]$Architecture = 'x64')
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("dotnet10-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    $cmd = @('@echo off', 'if "%1"=="--info" goto info', 'if "%1"=="--list-sdks" goto sdks')
    $cmd += @($Runtimes | ForEach-Object { "echo $_" })
    $cmd += @('exit /b 0', ':sdks')
    $cmd += @($Sdks | ForEach-Object { "echo $_" })
    $cmd += @('exit /b 0', ':info', 'echo Host:', 'echo   Version: 10.0.1', "echo   Architecture: $Architecture", 'exit /b 0')
    $path = Join-Path $dir 'dotnet.cmd'
    [System.IO.File]::WriteAllLines($path, [string[]]$cmd, [System.Text.Encoding]::ASCII)
    return [PSCustomObject]@{ Dir = $dir; Path = $path }
}

function Invoke-Installer {
    # Runs the runbook with -WhatIf. Returns the host output and the exit code it set. Unless a
    # launcher is given, the start commands are taken to run the same host as the x64 install.
    # The runbook runs with Stop, so its Write-Error surfaces here as a terminating error before its
    # exit 1 runs; that is a failed run, as it is for Octopus, so it counts as exit 1.
    param([string]$DotnetPath, [string]$RuntimeType = 'Runtime', [switch]$Force, [string]$LauncherDotnetPath, [string]$Launcher = 'Dotnet')
    if (-not $LauncherDotnetPath) { $LauncherDotnetPath = $DotnetPath }
    $global:LASTEXITCODE = 0
    $output = @()
    $failed = $false
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $output = @(& $scriptPath -DotnetPath $DotnetPath -LauncherDotnetPath $LauncherDotnetPath -Launcher $Launcher -RuntimeType $RuntimeType -Force:$Force -WhatIf 6>&1 2>&1 | ForEach-Object { "$_" }) }
    catch { $output += "$_"; $failed = $true }
    finally { $ErrorActionPreference = $previous }
    $code = $LASTEXITCODE
    if ($failed) { $code = 1 }
    return [PSCustomObject]@{ Output = ($output -join "`n"); ExitCode = $code }
}
function Test-Installed($Result) { return ($Result.Output -like '*is already installed*') }
function Test-NotInstalled($Result) { return ($Result.Output -like '*is not installed*') -and -not (Test-Installed $Result) }

Write-Host "InstallDotNet10.ps1 tests under PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

# 1. An x64 release runtime counts as installed and the runbook exits 0 without installing.
$fake = New-FakeDotnet -Runtimes @($runtime8, $runtime10)
$r = Invoke-Installer $fake.Path
Check 'x64 release runtime: already installed' ((Test-Installed $r) -and $r.ExitCode -eq 0 -and $r.Output.Contains("Found: $runtime10")) $r.Output
Remove-Item -LiteralPath $fake.Dir -Recurse -Force

# 2. A two-digit minor is still a release.
$fake = New-FakeDotnet -Runtimes @($runtime10Minor)
$r = Invoke-Installer $fake.Path
Check 'release 10.12.3: already installed' (Test-Installed $r) $r.Output
Remove-Item -LiteralPath $fake.Dir -Recurse -Force

# 3. A preview-only runtime does not count: the runbook goes on to install.
$fake = New-FakeDotnet -Runtimes @($runtime8, $runtime10Preview)
$r = Invoke-Installer $fake.Path
Check 'preview-only runtime: not installed' ((Test-NotInstalled $r) -and $r.Output -like '*No x64 release .NET 10 (Runtime)*') $r.Output
Remove-Item -LiteralPath $fake.Dir -Recurse -Force

# 4. An x86 host does not count, whatever it lists.
$fake = New-FakeDotnet -Runtimes @($runtime10) -Architecture 'x86'
$r = Invoke-Installer $fake.Path
Check 'x86 host: not installed' ((Test-NotInstalled $r) -and $r.Output -like '*does not report an x64 host*') $r.Output
Remove-Item -LiteralPath $fake.Dir -Recurse -Force

# 5. No host at the x64 location: not installed.
$r = Invoke-Installer (Join-Path ([System.IO.Path]::GetTempPath()) 'no-such-dotnet\dotnet.exe')
Check 'no dotnet host: not installed' ((Test-NotInstalled $r) -and $r.Output -like '*No dotnet host at*') $r.Output

# 6. Only an older major: not installed.
$fake = New-FakeDotnet -Runtimes @($runtime8)
$r = Invoke-Installer $fake.Path
Check '.NET 8 only: not installed' (Test-NotInstalled $r) $r.Output
Remove-Item -LiteralPath $fake.Dir -Recurse -Force

# 7. The type is checked: ASP.NET Core present does not satisfy Runtime, and the other way round.
$fake = New-FakeDotnet -Runtimes @($aspnet10)
$r = Invoke-Installer $fake.Path
Check 'AspNetCore listed, Runtime asked: not installed' (Test-NotInstalled $r) $r.Output
$r = Invoke-Installer $fake.Path -RuntimeType 'AspNetCore'
Check 'AspNetCore listed, AspNetCore asked: already installed' (Test-Installed $r) $r.Output
Remove-Item -LiteralPath $fake.Dir -Recurse -Force

# 8. SDK: a release SDK counts, a preview SDK does not.
$fake = New-FakeDotnet -Sdks @($sdk10)
$r = Invoke-Installer $fake.Path -RuntimeType 'SDK'
Check 'release SDK: already installed' (Test-Installed $r) $r.Output
Remove-Item -LiteralPath $fake.Dir -Recurse -Force
$fake = New-FakeDotnet -Sdks @($sdk10Preview)
$r = Invoke-Installer $fake.Path -RuntimeType 'SDK'
Check 'preview SDK: not installed' (Test-NotInstalled $r) $r.Output
Remove-Item -LiteralPath $fake.Dir -Recurse -Force

# 9. Every download is the 10.0 channel's latest-patch link, never a fixed build.
$fake = New-FakeDotnet -Runtimes @($runtime8)
$r = Invoke-Installer $fake.Path -RuntimeType 'SDK'
Check 'SDK download: latest 10.0 SDK' ($r.Output.Contains('Installer: https://aka.ms/dotnet/10.0/dotnet-sdk-win-x64.exe')) $r.Output
$r = Invoke-Installer $fake.Path
Check 'Runtime download: latest 10.0 runtime' ($r.Output.Contains('Installer: https://aka.ms/dotnet/10.0/dotnet-runtime-win-x64.exe')) $r.Output
$r = Invoke-Installer $fake.Path -RuntimeType 'AspNetCore'
Check 'ASP.NET Core download: latest 10.0 runtime' ($r.Output.Contains('Installer: https://aka.ms/dotnet/10.0/aspnetcore-runtime-win-x64.exe')) $r.Output
$r = Invoke-Installer $fake.Path -RuntimeType 'Desktop'
Check 'Desktop download: latest 10.0 runtime' ($r.Output.Contains('Installer: https://aka.ms/dotnet/10.0/windowsdesktop-runtime-win-x64.exe')) $r.Output
Remove-Item -LiteralPath $fake.Dir -Recurse -Force

# 10. The dotnet the start commands run (first on the PATH) is checked too. An x86 dotnet there
#     that lacks the runtime fails the runbook with the PATH advice even though the x64 install is
#     fine, because installing again would not change which dotnet the start commands run. A
#     different x64 dotnet there that has the runtime is fine. No dotnet there is not installed.
$x64 = New-FakeDotnet -Runtimes @($runtime10)
$x86 = New-FakeDotnet -Runtimes @($runtime8) -Architecture 'x86'
$r = Invoke-Installer $x64.Path -LauncherDotnetPath $x86.Path
Check 'x64 install fine, x86 dotnet first on the PATH: fails with the PATH advice' ($r.ExitCode -eq 1 -and $r.Output -like '*first dotnet on the PATH*' -and -not (Test-Installed $r)) $r.Output
# The same machine is fine for a service started by its own executable (CallLogger.exe): the apphost
# never consults the PATH, so -Launcher AppHost reports the x64 install as installed.
$r = Invoke-Installer $x64.Path -LauncherDotnetPath $x86.Path -Launcher 'AppHost'
Check 'Same machine, -Launcher AppHost: already installed, PATH not checked' ((Test-Installed $r) -and $r.ExitCode -eq 0 -and $r.Output -like '*The PATH is not checked*') $r.Output
Remove-Item -LiteralPath $x86.Dir -Recurse -Force
$other = New-FakeDotnet -Runtimes @($runtime10)
$r = Invoke-Installer $x64.Path -LauncherDotnetPath $other.Path
Check 'x64 install fine, another x64 dotnet with the runtime first on the PATH: already installed' (Test-Installed $r) $r.Output
Remove-Item -LiteralPath $other.Dir -Recurse -Force
$r = Invoke-Installer $x64.Path -LauncherDotnetPath (Join-Path $x64.Dir 'no-such\dotnet.exe')
Check 'x64 install fine, no runnable dotnet on the PATH: not installed' ((Test-NotInstalled $r) -and $r.Output -like '*could not find one*') $r.Output
Remove-Item -LiteralPath $x64.Dir -Recurse -Force

# 11. -Force reinstalls over an installed runtime.
$fake = New-FakeDotnet -Runtimes @($runtime10)
$r = Invoke-Installer $fake.Path -Force
Check '-Force with an installed runtime: reinstalls' ($r.Output -like '*Reinstalling*') $r.Output
Remove-Item -LiteralPath $fake.Dir -Recurse -Force

Write-Host ""
Write-Host "$script:passes passed, $script:failures failed"
if ($script:failures -gt 0) { exit 1 }
exit 0
