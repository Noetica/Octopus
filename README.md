# Octopus Scripts Repository

PowerShell scripts, runbooks, templates, and pipeline workflow snippets used with Octopus Deploy for Noetica platform deployments.

The repository mainly covers:
- Deploying API, web app, and service artifacts
- Managing Octopus project/tenant automation via Octopus REST API
- Environment checks and smoke tests
- Runbook utilities for exporting/converting config data

## Repository Layout

- `Scripts/` - Deployment and automation scripts used in Octopus steps
- `Scripts/Runbooks/` - Operational runbook scripts (registry, INF/REG conversion, variable export)
- `Scripts/utils/` - Shared helpers for SCM/service control, logging, and JSON formatting
- `Templates/` - Reusable deployment script templates
- `Workflows/` - CI workflow templates (`angular`, `.NET`, `msbuild`, `vue`)

## Most Useful Scripts

### Core Deployment

- `Scripts/setup-api.ps1`  
  Deploys API packages to target folders, stops/starts services, handles file cleanup with exclusions, and creates startup batch scripts (including custom startup command support).

- `Scripts/setup-webapp.ps1`  
  Deploys IIS web applications, checks/imports required IIS modules/features, manages app pools, and supports backup/restore of selected files during deployment.

- `Scripts/setup-simple.ps1`  
  Lightweight package deployment (copy/clean) for simpler components where service/IIS orchestration is not required.

- `Scripts/setup-api-tests.ps1` + `Scripts/run-tests.ps1`  
  Deploys test artifacts and executes test assemblies with `dotnet vstest`.

- `Scripts/add-api-to-synthesys-inf.ps1`  
  The registration step of the API deploy template: adds `Start<Package>.bat,<Package>,<Package>,30` to `[System Services]` in `synthesys.inf`, has the Control Program reload its service list, waits for the reload to finish, confirms exactly one entry for the batch file is listed and starts that entry by its id, waiting until it reads Running and has stayed so for 10 seconds (`-SettleSeconds`), plus 6 seconds for the last status refresh. That check starts again if the Control Program stops writing its heartbeat for more than 3 seconds. The section is found as the Control Program finds it: the header at column one in exact case, text after it allowed. The INF is changed byte for byte, as the DEF-323 runbooks change it: only the one line is added, every other byte, line ending and byte order mark stays as it was. The step fails, instead of carrying on, when the INF has no such header, the service line is there only as a comment (remove the `;` after a rollback), the INF cannot be written, the Control Program does not list the entry after the reload or lists another entry with the same service name, or the entry does not reach Running in time or stops again straight after. Tests: `Tests/AddApiToSynthesysInf.Tests.ps1`.

- `Scripts/utils/control-service.ps1`  
  Starts and stops services through the Control Program. `setup-api.ps1` uses its stop; since PR 69 nothing in this repository calls its start, which is kept for Octopus steps that call it directly. A start is requested once and never repeated, because the Control Program closes a service before it starts it, so a second request stops one that has just come up (ENG-1268). The helper checks only matching entries. A name selects the entry whose service name is that name exactly, or whose executable is `Start<name>.bat` (the file the registration step writes, so a service registered under another name is still found); text elsewhere in the entry, such as its description, never matches, and two entries for one name fail the step naming both. Unmatched names do not fail the step, and if nothing matches it logs a warning and returns without checking any service. For each match, the helper waits up to 120 seconds for Running, restarting that timeout if it sends Start. The step fails on timeout, if the service does not stay Running for 10 seconds, whoever started it, or if the Control Program stops writing its heartbeat. That check takes another 6 seconds for the last status refresh, and starts again if the heartbeat stops for more than 3 seconds. With no service named, it only queues `StartAll` or `StopAll` and returns, without checking any service. Tests: `Tests/ControlService.Tests.ps1`.

### Environment Validation

- `Scripts/healthcheck.ps1`  
  Basic URL health probe using HTTP HEAD against an application login endpoint.

- `Scripts/checkfrontdoorapi.ps1`  
  Azure APIM/Front Door API check using subscription keys and optional API version headers.

### Octopus Project/Tenant Automation

- `Scripts/clone-project.ps1`  
  Clones Octopus projects from templates, configures core variables (artifact/port/startup script), and validates target/template spaces and groups.

- `Scripts/connect-project-to-tenants.ps1`  
  Maps tenants to environments and updates project-environment links through Octopus REST API.

- `Scripts/setup-variables.ps1`  
  Reads Octopus variables and emits standardized output variables for downstream deployment steps.

### Runbooks / Operations

- [DeployOutboundANI](Scripts/Runbooks/OutboundANI/README.md) configures an existing Talkdesk tenant, checks compatible releases and DNC health, and restarts only the affected APIs. See the operator guide for prerequisites, testing and recovery.

- `Scripts/Runbooks/WriteRegistryEntries/WriteRegistryEntries.ps1`  
  Imports `.reg` files safely (with `-WhatIf` support), shows affected keys/values, and restarts VoicePlatform service around the operation.

- `Scripts/Runbooks/Export-OctopusVariables.ps1`  
  Exports non-internal Octopus variables to JSON/JSONC with nested object structure.

- `Scripts/Runbooks/InfToJson/Convert-InfToJson.ps1`  
  Robust INF/INI to JSON converter with strict mode, type conversion controls, comment-preserving JSONC output, and safety checks.

- `Scripts/Runbooks/RegistryToJson/Convert-RegFileToJson.ps1`  
  Converts registry export (`.reg`) files to JSON/JSONC, with options suited for REST/config workflows.

- `Scripts/Runbooks/InstallDotNet10.ps1`  
  Installs the x64 .NET 10 runtime (or the ASP.NET Core, Desktop or SDK variant) when it is not already installed. Already installed means an x64 release build at the x64 install location: `DOTNET_ROOT`, the location the installer registers, then `Program Files\dotnet`. The dotnet on the PATH is not consulted, since it can be an x86 or a preview-only install that a service's x64 release build cannot run on. With the default `-Launcher Dotnet`, the dotnet the services' generated start commands run (`dotnet <App>.dll`, so the first on the PATH) must be able to run the DLL too; when it cannot, the runbook fails and says what to change on the PATH, since installing again would not help. For a service started by its own executable, such as `CallLogger.exe`, run it with `-Launcher AppHost`: the apphost never consults the PATH, so only the x64 install is checked. After an install the same checks must pass, or the runbook fails and says whether a reboot is needed first. The installer is downloaded from Microsoft's `aka.ms/dotnet/10.0/...` channel links, as `check-dotnet-prerequisite.ps1` does, so a fresh install is always the latest .NET 10 patch (or SDK), never a fixed build. Tests: `Tests/InstallDotNet10.Tests.ps1`.

- `Scripts/Runbooks/Write-OctopusVariablesToInf.ps1`  
  Writes selected Octopus variables into `synthesys.inf` (or any INF) using explicit mappings in the form `Section|Key|Octopus.VariableName`. Only the mapped keys change: every other byte, line ending and byte order mark stays as it was, under Windows PowerShell 5.1 and PowerShell 7 (DEF-323).

- `Scripts/Runbooks/Write-LivePersonDetectionPermitted.ps1`  
  Writes `[Campaign Manager] LivePersonDetectionPermitted` into `synthesys.inf` from the tenant variable `LivePersonDetectionPermitted` (ENG-971). Campaign Manager shows Live Person Detection on a site's lists only when the value is `yes` (any case). A missing or blank variable leaves the existing INF value in effect. To hide the settings on a previously enabled site, set the variable to `no` and run the script. Restart Campaign Manager afterwards; it caches the INF.

- `Scripts/Runbooks/RemoveLegacyCallLogger.ps1`  
  Retires the legacy `CallLogger.exe` on a tenant VM before the first deploy of the .NET 10 CallLogger statistics worker (`nub_svc_calllogger`, ENG-1212). It refuses, changing nothing, unless `[CallLogger] InsertMethod` is unset or `BulkClass`, `[System] TenantName` is set and plain ASCII, an x64 release .NET 10 runtime is installed where the worker's apphost will look (run `InstallDotNet10.ps1` first), and the new worker's `StartCallLogger.bat` entry is not already active. It then stops the legacy CallLogger through the Control Program, picking it by its executable because the new worker's entry is also named `CallLogger`, comments its `[System Services]` line out with every other byte of `synthesys.inf` kept (DEF-323), and reloads the services, waiting until the Control Program no longer lists the legacy entry. Re-running it on a retired tenant changes nothing; `-WhatIf` previews the three steps. Order per tenant: runtime, this runbook, then the first `nub_svc_calllogger` deploy. Tests: `Tests/RemoveLegacyCallLogger.Tests.ps1`.

## Writing Octopus Variables to INF

Use `Scripts/Runbooks/Write-OctopusVariablesToInf.ps1` when you want a generic way to map Octopus variables into INF keys.

### Mapping format

Each mapping must be provided as:

- `Section|Key|Octopus.VariableName`

Example mappings:

- `Predictive|DefaultCountryCode|Tenant.DefaultCountryCode`
- `Database|Server|Noetica.Database.Server`
- `Database|Name|Noetica.Database.Name`

### Example usage

```powershell
.\Scripts\Runbooks\Write-OctopusVariablesToInf.ps1 \
  -InfPath "C:\Synthesys\etc\synthesys.inf" \
  -Mappings @( \
    "Predictive|DefaultCountryCode|Tenant.DefaultCountryCode", \
    "Database|Server|Noetica.Database.Server", \
    "Database|Name|Noetica.Database.Name" \
  ) \
  -CreateMissingSections
```

Notes:
- If `-InfPath` is omitted, the script uses Octopus variable `Noetica.Inf`.
- Use `-WhatIf` to preview changes without writing.
- If a key already exists in the section, it is replaced; otherwise it is added.
- `-Encoding` (default `Default`) names the file's encoding. `Default` is the system ANSI code page (Windows-1252 on UK and US servers) under both PowerShell editions. A byte order mark in the file overrides it. With `Default`, a file with no BOM that is valid UTF-8 and holds non-ASCII text is treated as UTF-8, so it is never left in two encodings.
- The script writes nothing if a value cannot be written in that encoding, or if the file is not valid in it.
- `-PassThru` returns the file's `Path`, the `Encoding` the script chose and the `PreambleLength` (BOM bytes). To read the file back after writing, decode it with these. Detecting the encoding again on the new bytes can choose differently.
- The INF is never written in place. The new content goes to a temporary file in the same folder, with the INF's own access rules, and then replaces the INF. The old INF is kept as a backup until the replace succeeds, and restored if Windows leaves the INF missing. The step therefore needs permission to create files in the INF's folder.
- The script refuses, and writes nothing, if the INF is read-only or has more than one name (hard link).
- A companion sample file is available at `Scripts/Runbooks/Write-OctopusVariablesToInf.sample.txt`.

### Using the sample mappings file

```powershell
$mappings = Get-Content ".\Scripts\Runbooks\Write-OctopusVariablesToInf.sample.txt" |
  Where-Object { $_ -and -not $_.TrimStart().StartsWith('#') }

.\Scripts\Runbooks\Write-OctopusVariablesToInf.ps1 -Mappings $mappings -CreateMissingSections
```

## Typical Execution Context

Most scripts assume they run inside an Octopus step where `OctopusParameters` and output variable commands are available. Some scripts also require environment variables such as:

- `OCTOPUS_INSTANCE`
- `OCTOPUS_API_KEY`

Many scripts depend on paths and utilities under `Scripts/utils/` and should be executed from their expected repository locations.

## Notes

- Scripts are primarily intended for Windows PowerShell/PowerShell environments used by Octopus workers/tentacles.
- For runbook converters, see the `PARAMETER-GUIDE.md` files in the relevant runbook subfolders for detailed option guidance.
