# Configure Outbound ANI for a Talkdesk tenant

[DeployOutboundANI](https://noetica.octopus.app/app#/Spaces-1/projects/ians-test-deploy-new-tenant-project/operations/runbooks/Runbooks-861/process) belongs to **Deploy All Projects** in the Default space. It configures existing software. It never deploys packages, edits list settings, switches the dialler to predial routing or restarts the dialler.

## Run it

1. Before running, confirm from a recent successful predial request that the running dialler uses the intended checker and tenant header and that DNC screening works. The dialler caches its route and tenant at startup. Resolve any pending migration or routing change separately. Verify that OutboundIQ has registered the intended list IDs. Keep campaign, list and service settings unchanged throughout the run. Campaign Manager can hide stored steps for unregistered services. New lists inherit the campaign's stored pipeline. Treat a new registration and the first provider key or URL on an existing registration as activation. Before either change both actions check the default policy, existing lists and outbound campaigns for an enabled OB ANI step. When rotating a key on an existing registration, verify the affected lists first because the new key takes effect immediately. Choose a quiet window because restarting the checker can interrupt dialling.
2. Select **Production** and **one tenant per run**. Confirm the single expected Windows target in the preview. Use a separate run for each key, including on demo tenants. Octopus may display tenants outside the eligible group. The first action checks the tenant before dispatching target actions.
3. Enter the selected tenant's raw OutboundIQ key in the required masked prompt. Omit quotes, labels and the Bearer prefix. Leave any unrelated optional project prompts unchanged. Never include a key in logs, tickets, code or variable dumps. The service reads the key from the local INF, so restrict file access.
4. Check the **Preflight** result and the **Configure** summary. Changing provider settings or adding a registration restarts OutboundANIAPI. A new registration always reloads ANI first because a healthy process may still hold a previous URL or key. For a new registration, PredialCheckApi restarts after ANI passes its local ping. For an existing registration missing its first key or URL, the checker restarts first under the original INF to clear cached list settings. The runbook rechecks the default policy baseline, saved lists and campaigns, service names and DNC availability before writing provider settings. A normal key rotation on a configured registration restarts only ANI. During each restart the runbook protects the verified INF from edits until the ping succeeds or the checker reports the expected registrations. An unchanged existing registration gets health checks without a restart. These checks cannot verify which key is cached in an already-running API.
5. Follow [the provider and list tests in ENG-1184](https://github.com/Noetica/nub_devops/blob/main/Runbooks/outbound-ani-setup-and-test.md#5-test) on an isolated test list registered with OutboundIQ, using an authorised number. Runbook health checks do not authenticate the key or send customer data. In Campaign Manager under **Predial Checks**, keep Essential off for OB ANI, preserve required DNC checks and verify the order against other caller ID steps. Allow up to ten minutes for cache refresh. Confirm the effective pipeline, no failed essential steps, the assigned replacement CLI and caller ID received on a controlled call.
6. **Before enabling ANI on any live list that serves agent previews or callbacks**, complete the dialler checks below. Include mixed lists and existing registrations receiving their first key. Only enable the intended live lists after the checks pass.

### Preview and callback checks

1. Verify the running dialler's effective `[Predictive]` settings. `PredialPreviewTimeoutMs` defaults to 100 ms **per attempt** and `PredialPreviewMaxRetries` defaults to five total attempts. With retry delays of 100, 200, 300 and 400 ms, that is about 1.5 seconds before failure. The shared `PredialPredictiveTimeoutMs` can also limit the request. Exhausting the attempts can withhold the record and suspend the whole list even with ANI Essential off.
2. Measure the complete production-equivalent pipeline on the isolated list, including DNC, every enabled step and the external ANI lookup. Compare representative slower responses under expected load with the per-attempt timeout. The [ENG-250 lab results](https://github.com/Noetica/nub_svc_predictivedialler/blob/main/docs/lab-test-plans/ENG-250-agent-popped-opus-checks.md) recorded 100–115 ms and a 243 ms round trip even before adding ANI. The lab recommends 250 ms as a starting point. Validate it for this tenant. This runbook leaves timeouts unchanged.
3. Exercise each applicable flow through the dialler with a test agent receiving a preview record or a scheduled callback. Confirm the agent receives the record, DNC is enforced, the expected caller ID is used and the dialler logs show no timeouts, repeated retries or list suspensions. A direct checker request or a predictive call alone skips the agent timeout path. If the budget is too short or the list suspends, keep ANI off the affected live lists. Review the timeout and latency separately, confirm the dialler has loaded any approved changes and repeat the controlled test.

## If preflight stops

| Check | Next action |
|---|---|
| Tenant or machine | Check the tenant's partner, operation tag, single dedicated aio target and Production association. Do not override a mismatch by changing the partner or tag just to pass the check. |
| TenantName | The dialler sends the trimmed `[System] TenantName` as `x-tenant-id`. A nonblank value must match the Octopus tenant name or identifier and contain 1–128 ASCII letters, digits, hyphens, underscores or periods. Spaces in a display name are fine if the INF uses a valid tenant identifier. If the key is missing or blank the dialler sends `None`. Verify that the tenant already handles this fallback before rollout. Health endpoints skip this header check and a rejected header can suspend affected lists. |
| Missing or incompatible binary | Verify the relevant project in Octopus. Use the normal deployment process separately for an approved release. A newer file also stops the run until reviewed. |
| Legacy XML or SQL attributes | Review [DeployPredialCheck](https://noetica.octopus.app/app#/Spaces-1/projects/ians-test-deploy-new-tenant-project/operations/runbooks/Runbooks-541/process) and its backups. It migrates campaign and list DNC data. Check both the XML classes and SQL state before considering a migration. Investigate a partial migration separately. |
| Routing or DNC | Verify service numbering starts at Service1 with no gaps, the enabled DncAPI or DoNotCall default step, and the local orchestrator URL. After migration, check DNC, restart the checker if its configuration changed and verify the registered name and availability at /plugins/names and /health/services on localhost port 8120. If OrchestratorUrl changed, verify DNC coverage before restarting the dialler in a quiet window. |
| Invalid predial default step | Check every step in `DefaultPipeline`, including disabled steps. Use strict JSON with unique fields, a string `name` and a Boolean `enabled`. Optional fields are a Boolean `essential` and a string or null `extraParameter`. The runbook stops on unknown fields or duplicates. A malformed step can leave the checker without DNC screening after restart. Verify the pipeline before retrying. |
| Quoted service name | Normalize each ServiceN name without quotes in a separate change. Campaign Manager keeps the quotes while the checker strips them. Check existing list and campaign pipelines for renamed or disabled DNC steps, reconcile both applications and confirm DNC screening before retrying. |
| Unexpected DNC endpoint | Both `DncAPI` and `DoNotCall` must point to `http://localhost:8108/noetica/api/DNC/predialcheck`. A healthy plugin at a different URL might allow calls without screening. Verify the registration against DeployPredialCheck. |
| Stored list or campaign pipelines | Review `PredialPipeline` in `Phoenix_OBCampaigns.Additional` and `Phoenix_Campaign.Additional` for outbound campaigns (`Type=0`). An enabled OB ANI step could send numbers to the provider after restart or when someone creates a new list, even if the campaign currently has no lists. Resolve unintended steps or unreadable data with the tenant administrator. The checks are read-only. |
| Registration mismatch | Preflight and Configure compare `/plugins/names` with every `ServiceN` name in the INF, including case, even for key rotations and unchanged runs. Resolve pending additions, removals or renames separately and verify DNC coverage before retrying. Before a checker restart the runbook repeats this comparison and the stored pipeline checks. Final validation requires the exact expected registrations and checks the health of OB ANI and both DNC aliases where registered. |
| Pending checker settings | The checker caches service addresses and its default policy. Neither a healthy service name nor a successful local ANI ping proves the active destination. Before any write, including key rotation, Preflight and Configure require the INF creation, last write and Windows change times to predate the process listening on port 8120. They also check the last write time of the registry key selecting the INF for the checker account. If a user override is absent, the nearest existing parent and the machine selection must predate startup. Unrelated registry or file edits can stop the run. If the selection changed or its history is uncertain, reconcile the account and machine Server settings with the intended INF through a separate change. Check the default policy actually intended for lists without a pipeline. Reconcile pending settings separately, including the DNC step and its `essential` flag. Only restart the checker through the normal change process after confirming the intended policy. Verify DNC screening before retrying. Never backdate the INF to bypass this check. Key rotation alone does not restart the checker. A previous rotation or rollback can make the INF newer than the checker. Reconcile the destination and policy separately before another write. An unchanged run only reports health. |
| Unapproved existing OutboundANI ServiceURL | Check `[OutboundANI]` in the INF. An absent or blank URL is allowed for setup. Any existing value must match `https://api.outboundiq.cloud/assignment/batch` exactly. Resolve any other destination separately before retrying. A rollback could otherwise activate a pending URL and send numbers and credentials there. |
| Effective PhUtil INF | For the processes listening on ports 8120 and 8122, check the 32-bit `SOFTWARE\Noetica\Synthesys\Server` value under each service account first, then the machine value. The path must end in a backslash. PhUtil appends `etc\synthesys.inf`. Both paths must open the same Windows file as `C:\Synthesys\Etc\synthesys.inf`, including after replacement. Compare file identity even if copies have identical contents. Check listener ownership, loaded user profiles, registry permissions and share access. Every write requires the direct local installation or its persistent local SMB share on localhost or the machine name. The share definition must predate checker startup and match the live mapping. Check permissions to read the share registry and Get-SmbShare. Resolve aliases, redirected paths, reparse points or any discrepancy separately before activation. |
| Database identity | Set explicit, unquoted `DBServer` and `DBNAME` values in `[DB]`. Both must match the registry SQL connection used for the migration and stored pipeline checks. Use the same server spelling and exact database name. Missing settings, conflicting aliases or a different connected database stop the run. Resolve discrepancies separately without sharing connection strings. |
| API process and launcher | Run in 64-bit PowerShell with permission to inspect the API processes. Each listener must load the verified DLL from the reviewed installation. The Control Program must list `StartOutboundANIAPI.bat` and `StartPredialCheckApi.bat` as the corresponding launcher names. Confirm exactly one SynthesysCoreServices.exe runs from C:\Synthesys\Server\Bin on a single-drive C installation. The manager account must resolve the same Synthesys root. The service name must match the window title used in the batch file. Confirm that the manager inherited the intended dotnet host on PATH and that the application folder contains no local dotnet override. A registration may use the bare filename or its full path in this directory. The runbook checks the two-line dotnet launcher from Scripts/setup-api.ps1 against the verified installation and expected port before a stop. Resolve any other directory, custom launcher or conflicting installation separately. Keep deployments and launcher edits paused through recovery. A successful restart requires a new listener process that stays in place through the startup check. Recovery applies the same checks and reports unverifiable services for manual intervention. |
| Provider or INF | Confirm outbound TCP 443 to api.outboundiq.cloud, the standard Synthesys paths on C drive, permissions and the correct tenant key. Check the service logs without sharing secrets or customer numbers. |

## Recovery

Preflight and Configure require an advancing Control Program heartbeat (`TOD`) and an empty `Request` slot before changes. The same checks run before each stop, including during recovery. If the heartbeat is missing or frozen, check that the Control Program is running and supports TOD. Resolve any busy request through the normal service procedure.

An **Unconfirmed Stop** warning identifies the service and request. The manager can remove a request before acting on it, so an empty slot alone does not mean the stop completed. Do not retry or clear the slot blindly. Check the manager log, heartbeat, pending request and actual service status. Reconcile any delayed stop, restore the affected API on the verified INF and verify DNC screening before retrying.

Both target actions check the same prerequisites. The writer plans edits in memory, compares original bytes before replacing the INF and preserves unrelated bytes. The runbook creates a restricted DPAPI backup next to the INF before any configuration write. Keep backups according to the tenant retention policy. Only the same Windows identity on that VM can normally decrypt them.

A failed checker refresh before the first credential write stops activation. If the restart itself fails the runbook attempts recovery on the unchanged file. Verify checker health and DNC screening before retrying. Allow up to six minutes for checker startup while it loads campaigns and probes endpoints.

If a post-write check fails, the runbook attempts to restore the original bytes only if the INF still matches its own write. It preserves competing edits. Before attempting recovery restarts, it verifies the original bytes and holds the file open for reading to prevent further edits during those restarts. If verification fails, it skips automatic restarts. The task reports the original error, rollback problems and any services needing manual recovery.

Recovery uses the same startup checks. If a check times out, the runbook records the affected service for manual recovery and continues with any remaining services. It releases the lock at the end of recovery. Restoring an INF that originally lacked a provider URL or key can leave OutboundANIAPI unable to respond to the ping.

If a new registration fails before the runbook restarts PredialCheckApi, recovery still checks the live registrations against the original names. A checker restarted independently may have loaded the temporary registration. If the names differ or cannot be verified, the task flags PredialCheckApi for manual recovery. Compare `/plugins/names` with the original INF before deciding whether to restart the checker.

After any failure or cancellation, check service status and the INF. If there was a conflict, reconcile the encrypted backup with the current file privately before restarting the named services through the Control Program. Verify service health and DNC screening before retrying. Do not attach the INF or decrypted bytes to a task. A new run with unchanged settings will not force restarts.

## Release review

The two API DLLs both advertise file version 1.0.0.0. [Packages.json](Packages.json) maps reviewed releases to SHA-256 hashes of the individual deployed binaries from the Octopus built-in feed. The API version variables further restrict the catalogue. Every combination enabled together must be compatible.

| Project | Main file | Initial catalogue |
|---|---|---|
| nub_api_predial_check | PredialCheckApi.dll | 2611.1376.01 |
| nub_api_outboundani | OutboundANIAPI.dll | 2611.13109.01 |
| nub_svc_predictivedialler | PredictiveDialler.exe | 2611.26204.01 and 2612.07212.01 |

To support another release, check its compatibility with the active set, including the predial request format, ping payload and DNC health endpoints. Extract the main file from the trusted package and run `Get-FileHash -Algorithm SHA256` on that file. Add the version and digest in a reviewed PR, test both acceptance and rejection, rebuild the draft and update the API version variable if applicable. Do not infer compatibility from a version comparison.

## Maintain the classic Octopus draft

From the repository root, run the following on Windows with PowerShell 5.1 and 7.

~~~powershell
.\Tests\Test-OutboundANI.ps1
.\Tests\Write-OctopusVariablesToInf.Tests.ps1
.\Tests\Write-InfFileSafely.Tests.ps1
.\Scripts\Runbooks\OutboundANI\Build.ps1 -OutputDirectory "$env:TEMP\OutboundANI"
~~~

Build.ps1 embeds the reviewed catalogue, tenant checks, INF writer, Windows file identity helper from RemoveLegacyCallLogger, Control Program helper and logger. Rebuild if any input changes. The generated scripts contain no credentials. In the tenanted **Production** draft, use the three generated inline PowerShell scripts in order. Make all actions required and conditional on prior success. Disallow zero targets and skipping unavailable machines.

| Action | Placement |
|---|---|
| Check Talkdesk tenant | Worker, once per tenant, before any target step |
| Preflight | aio target |
| Configure | Same aio target |

Each action checks Default space, Deploy All Projects, Production, a selected tenant with `Tenant.Partner=talkdesk`, exactly one of Operation/Production, Operation/Test or Operation/Sandbox, and one machine. Both target steps verify the target ID. Rely on managed Octopus tenant and machine associations. No per-machine release or URL scope is required.

Scope the following variables only to this runbook and Production. Retain the existing Tenant and App hosting library sets. Verify that Noetica.ServerBinRoot resolves to C:\Synthesys\Server\Bin and Noetica.AppRoot to C:\Synthesys\NoeticaAPIs on the selected machine. Never enable variable tracing or store a shared provider key.

| Variable | Setting |
|---|---|
| OutboundANI.ApiKey | Required sensitive prompt, no default |
| OutboundANI.ServiceURL | https://api.outboundiq.cloud/assignment/batch |
| OutboundANI.CheckerRelease | Comma-separated reviewed PredialCheckApi versions |
| OutboundANI.AniRelease | Comma-separated reviewed OutboundANIAPI versions |

Preview an eligible tenant and check the rendered target and prompt. Verify rejection with offline tests. Review the scripts, variable scopes and package catalogue against the approved commit before publishing a snapshot. Git merges do not update or publish the classic Octopus process.
