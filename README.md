# AzL Sonar

**Real-time monitor for Azure Local deployments.** Follow a deployment while it runs: how each machine gets ready (simplified machine provisioning or OEM image + Arc registration), how its operating system is configured (method, steps, retries, the guarded network change, the domain join), every validation and deployment step and its status, and the live deployment logs from the seed node, in a modern local web view. PowerShell back end; nothing to install. Read-only towards Azure and the nodes. Record a run to a local file and replay it later, time-scrubbed, through the same page.

Beacon checks the environment before deployment, and its results file (`validation-*.json`) is shown in the Discovery view on the machine it names. Sonar listens to the deployment as it happens.

> Status: new. See [repo-intent.md](repo-intent.md) and the [plan](docs/plan.md).

- [Start here](#start-here)
- [Requirements](#requirements)
- [Quick start](#quick-start)
- [Monitors (-Monitor)](#monitors--monitor)
- [Event files](#event-files)
- [Start, stop and restart](#start-stop-and-restart)
- [Record and replay](#record-and-replay)
- [Configuration reference](#configuration-reference)
- [Follow ZTP provisioning](#follow-ztp-provisioning)
- [How the machines get ready: the two routes](#how-the-machines-get-ready-the-two-routes)
- [What each phase shows](#what-each-phase-shows)
- [Where the logs are](#where-the-logs-are)
- [Which account reads the logs](#which-account-reads-the-logs)
- [Read-only and security model](#read-only-and-security-model)
- [Security](#security)
- [Troubleshooting](#troubleshooting)
- [Screenshots](#screenshots)
- [Further reading](#further-reading)

## Start here

Sonar needs to know which cluster to watch. There are three ways, and all three end in the same configuration:

1. **From the master infrastructure file (the default).** The `infrastructure.yml` (schema 5) that ZTP, OS configuration and the ARM deployment use. Nothing else to write.

   ```powershell
   Connect-AzAccount
   ./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml
   ```

   To keep a config file you can commit or edit: `ConvertTo-AzlSonarConfig -InfrastructureFile ./infrastructure.yml -OutFile ./config/clus01.json`.
2. **Commands that fill in a config file.** `New-AzlSonarConfig -Path ./config/clus01.json -Interactive` asks for each value (and offers your subscriptions when you are signed in to Azure); `Add-AzlSonarNode`, `Remove-AzlSonarNode`, `Set-AzlSonarConfig` (any one key, checked before it is written), `Test-AzlSonarConfig` and `Get-AzlSonarConfig` edit and check the file. No password is asked for or stored.
3. **A config file by hand.** Copy [`examples/sonar.config.commented.jsonc`](examples/sonar.config.commented.jsonc) (every key explained) and start with `-ConfigPath`.

`./Start-AzlSonar.ps1` with no arguments prints these three ways with the exact commands and offers to run the guided setup.

Then pick what you want to do:

| I want to... | Page |
| --- | --- |
| Watch a ZTP run, per machine | [docs/run.md](docs/run.md#watch-a-ztp-run) |
| Watch the OEM image or ISO route | [docs/run.md](docs/run.md#watch-the-oem-image-or-iso-route) |
| Watch OS configuration and Validate | [docs/run.md](docs/run.md#watch-os-configuration) |
| Watch the toolkit's Validate and Deploy run (checks, validation results, deployment progress, known failures) | [docs/arm-run.md](docs/arm-run.md) |
| Watch the pre-cluster verification gate (verdict, counts, checks by category, skipped checks that block) | [docs/verification.md](docs/verification.md) |
| Watch a deployment (steps, logs, WinRM or SSH) | [docs/run.md](docs/run.md#watch-a-deployment) |
| Understand each ZTP stage (Boot, Bootstrap, Vouchers and claim, Install OS, Device, Network, Restore, Handoff) | [docs/stages.md](docs/stages.md) |
| Which account and folders read the logs in each phase (the Log access window) | [docs/log-access.md](docs/log-access.md) |
| Follow an update, add node or repair, or look at a deployed cluster, or run one stage on its own (-Monitor) | [docs/run.md](docs/run.md#follow-an-update) |
| Audit an existing cluster read-only | [docs/run.md](docs/run.md#read-only-audit-and-recording-of-an-existing-cluster) |
| Run from a pipeline or unattended | [docs/run.md](docs/run.md#run-from-a-pipeline-or-an-unattended-session) |
| Record and share a session, or restart mid-run | [docs/run.md](docs/run.md#record-and-share-a-session) |
| Change the config (add a node, change route, new cluster) | [docs/config.md](docs/config.md#update-the-configuration) |
| Know which `infrastructure.yml` keys Sonar reads | [docs/config.md](docs/config.md#from-the-master-infrastructureyml) |

The full routing page is [docs/start-here.md](docs/start-here.md).
## Where Sonar fits in the Azure Local tool chain

Sonar is the **watcher**: it follows every step from hardware discovery to a solution update, read only, and writes nothing to `infrastructure.yml` or to any tool's files. With `-InfrastructureFile ./infrastructure.yml` it derives where each tool writes.

```text
Surveyor -> Trailwright (infrastructure.yml) -> hardware discovery -> Beacon -> ZTP -> toolkit OS configuration -> gate -> ARM Validate / Deploy -> update   (Sonar follows these)
```

| Monitor | Reads | Written by |
| --- | --- | --- |
| `Discovery` | The discovery folder: `<ServiceTag>.json`, `discovery-summary.json`, the hardware inventory and Beacon's `validation-*.json` (results schema 1.2, in its `beacon` subfolder) | the toolkit's `Invoke-HardwareDiscovery.ps1` and `Get-HardwareInventory.ps1`; [Beacon](https://github.com/AzureLocal/azurelocal-beacon) |
| `Provisioning` | `ztp-events.jsonl` and Azure | [azurelocal-ztp](https://github.com/AzureLocal/azurelocal-ztp) |
| `OsConfiguration` | `os-configuration-events.jsonl` | `Invoke-AzureLocalOsConfiguration.ps1` |
| `Verification` | `precluster-verification-events.jsonl` and `precluster-plan-events.jsonl` | `Invoke-AzureLocalPreClusterVerification.ps1` (`-Mode Verify`, `-Mode Plan`) |
| `Validate`, `Deployment` | `arm-deployment-events.jsonl` and Azure | `Invoke-AzureLocalArmDeployment.ps1` |
| `Update` | `update-events.jsonl` and Azure | `Get-AvailableSolutionUpdate.ps1`, `Start-AzureLocalSolutionUpdate.ps1` |

The feeds sit in one folder, `deployment.events_directory` of the environment file (else `%ProgramData%\AzureLocalToolkit\<cluster.name>\events`). A file cut for ZTP is not enough for Sonar: it needs `cluster.name` and `scenario.identity`, which the cut does not carry.

## Requirements

On the workstation or jump server that runs Sonar:

| Need | Why |
| --- | --- |
| **PowerShell 7.4 or later** | The back end is a PowerShell 7 module (`#Requires -Version 7.4`). Windows PowerShell 5.1 cannot run it. |
| **Az.Accounts, signed in** (`Connect-AzAccount`) | Sonar reads Azure through the signed-in Az PowerShell context (`Invoke-AzRestMethod`). It stops at start if nobody is signed in. |
| **Read access to the resource group** (Reader is enough) | The step tree comes from `deploymentSettings`, the node status from the Arc machines (and, once Validate has started on the OEM image route, the mandatory extensions), provisioning from `edgeMachines`. All GETs. On simplified machine provisioning, the Arc machine Sonar follows is the one the edge machine names; if it sits in another resource group, Reader there too. |
| **For live logs:** WinRM to the seed node | PowerShell remoting on 5985/5986 with an account in the node's local Administrators. Workgroup (Local Identity) nodes, and any node reached by IP address, need the address in this workstation's WinRM `TrustedHosts` (Sonar checks it and tells you; it never changes it). |
| **or** SSH to the seed node with **Posh-SSH** | When WinRM is blocked, Sonar uses SSH (`Install-Module Posh-SSH -Scope CurrentUser`). `sshd` must run on the node (node preparation enables it) and a credential is required. |
| Az.KeyVault | Only when `credential.source` is `keyvault`. |
| A browser on the same machine | The page is served on `http://localhost:<port>/` and answers this machine only. |

**Modules and versions.** The code states no minimum module version; these are what it loads, and when.

| Module | When | Install |
| --- | --- | --- |
| `Az.Accounts` | For a live run, except `-Replay`, `-Monitor Discovery`, `-Monitor Verification` and `-Monitor Update` with an update event file (named by `updateEventsPath` or found in the events folder). Sign in with `Connect-AzAccount` before you start. | `Install-Module Az.Accounts -Scope CurrentUser` |
| `Az.KeyVault` | Only with `credential.source: keyvault`, or to read the domain account password for the log account. | `Install-Module Az.KeyVault -Scope CurrentUser` |
| `Posh-SSH` | Only when WinRM to the seed node is blocked and `logs.transport` is `ssh` or `auto` falls through to SSH. | `Install-Module Posh-SSH -Scope CurrentUser` |

Sonar needs no other module and no YAML module: it reads `infrastructure.yml` with its own reader. Sonar is run from a Windows workstation or jump server; the module manifest allows PowerShell Core on any OS, and WinRM from Linux needs the PSWSMan module.

**Network and ports.** From the workstation: HTTPS (TCP 443) to `management.azure.com` and `login.microsoftonline.com`; to the seed node WinRM TCP 5985 (HTTP) or 5986 (HTTPS), or SSH TCP 22; with `credential.source: keyvault` also HTTPS to `*.vault.azure.net`. Sonar's page and its [HTTP API](docs/api.md) listen on the local port (default TCP 8642) on this machine only, over plain HTTP, behind the per-start access token; nothing else needs an inbound port. The event files and the discovery folder are read from the local disk or a share this account can read; Sonar writes nothing to Azure or to the nodes.

**Credentials.** The Azure sign-in is the Az context of the account that runs Sonar (Reader on the resource group is enough); any `Connect-AzAccount` route works, including the non-interactive ones (a service principal with a federated credential, or with a certificate kept in Key Vault; a managed identity; a saved context; never a client secret): see [Getting started](docs/getting-started.md#requirements). The log account on the seed node comes from a prompt (default), `-Credential`, or a Key Vault secret pair (`credential.vault`, `usernameSecret`, `passwordSecret`); the config file never holds a password, and the master `infrastructure.yml` holds only `keyvault://` references that Sonar does not read.
The full cross-tool matrix of roles and network paths is in the toolkit's [access-and-connectivity page](https://github.com/AzureLocal/azurelocal-toolkit/blob/main/docs/access-and-connectivity.md).

Without log access Sonar still runs: the step tree, phases and node status come from Azure; the log pane shows why the logs are unavailable and which account and location to use.

## Get Sonar

Clone the repository (or download the ZIP from GitHub and extract it):

```powershell
git clone https://github.com/AzureLocal/azurelocal-sonar.git
cd azurelocal-sonar
```

If you downloaded the ZIP, unblock the files once so PowerShell runs them: `Get-ChildItem -Recurse | Unblock-File`.
There is nothing to install: no service, no database, no build step.

## Quick start

1. Sign in to Azure with an account that can read the resource group:

   ```powershell
   Connect-AzAccount
   Set-AzContext -Subscription '<subscription id>'
   ```

2. Easiest: skip the config file and use `-InfrastructureFile ./infrastructure.yml` in step 4 (see [Start here](#start-here)). Or write a config file: copy the example and fill in your values (one file per cluster, kept outside the repo; `New-AzlSonarConfig -Interactive` can write it for you):

   ```powershell
   New-Item -ItemType Directory -Force ./config | Out-Null   # git-ignored
   Copy-Item ./examples/sonar.config.example.json ./config/clus01.json
   ```

   ```json
   {
     "subscriptionId": "00000000-0000-0000-0000-000000000000",
     "resourceGroup": "rg-example-azl",
     "clusterName": "clus01",
     "identityModel": "LocalIdentity",
     "provisioningRoute": "auto",
     "nodes": [
       { "name": "node01", "address": "192.0.2.11", "seed": true },
       { "name": "node02", "address": "192.0.2.12" }
     ],
     "credential": { "source": "prompt" }
   }
   ```

   You do not need the Arc machine names: on simplified machine provisioning Sonar reads them from the edge machines (`<device-id>-1`), on the OEM image route the Arc machine carries the host name. Set `nodes[].arcMachineName` only to override that.

3. For a workgroup node or an IP address, make sure the seed node is in `TrustedHosts` (elevated, appends to the list; Sonar never changes it):

   ```powershell
   Set-Item WSMan:\localhost\Client\TrustedHosts -Value '192.0.2.11' -Concatenate -Force
   ```

4. Start Sonar:

   ```powershell
   ./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml   # the master file
   ./Start-AzlSonar.ps1 -ConfigPath ./config/clus01.json
   ```

   It asks for the account that reads the logs (`credential.source: prompt`), starts the back end and opens the browser on the URL it prints, `http://localhost:8642/?t=<token>` (the token is new at every start; the page keeps it in a cookie and the address bar loses it). Press Ctrl+C to stop.

| Parameter | Default | Meaning |
| --- | --- | --- |
| `-InfrastructureFile` | (none) | The master `infrastructure.yml` (schema 5). Sonar builds the configuration from it and tells you (log notice) when its node set changes. |
| `-ConfigPath` | (none) | The cluster's config file. Give this or `-InfrastructureFile`; with neither, Sonar explains the options. |
| `-PollSeconds` | `20` | Seconds between Azure polls (5 to 3600). Overrides the file. |
| `-Port` | `8642` | Local port (1 to 65535). When another process holds the port's URL registration Sonar says what holds it and offers the next free port (see `-AutoPort` and [Port taken](docs/run.md#when-the-port-is-taken)). |
| `-AutoPort` | off | When the port is taken, use the next free port by itself instead of asking (and instead of stopping, in a non-interactive session). The page address is then the one Sonar prints. |
| `-Credential` | (none) | The log account; overrides `credential.source`. |
| `-UpdateCredential` | (none) | The deployment account that reads the cluster's own update service on one node (read-only), so the Update tab shows what the cluster says as it happens and not Azure's delayed answer. Overrides `updateAccount.source`. Without it and without `updateAccount`, node-side update reading is off and the Update tab says so. See [updateAccount](docs/config.md#updateaccount-the-clusters-own-update-service). |
| `-Monitor` | `Auto` | Which stage to watch: `Auto` (the whole flow) or one of `Discovery`, `Provisioning`, `OsConfiguration`, `Verification`, `Validate`, `Deployment`, `Update`, `AddNode`, `Repair`. A single monitor shows only its tile and reads only the sources it needs. See [Run one stage on its own](docs/run.md#run-one-stage-on-its-own--monitor). |
| `-NoBrowser` | off | Do not open the browser. The URL with the access token is still printed (unless `-TokenFile` is used). |
| `-NoAccessToken` | off | Turn the per-start access token off (also `accessToken: false` in the config). For a single-user machine only: any account on this machine can then read the page. |
| `-TokenFile` | (none) | Write the access token, and only the token, to this file (readable by the current user only; removed when Sonar stops) so a script, a pipeline step or an agent can read it without scraping the launch output; the launch output then shows the path and not the token. Also `tokenFile` in the config. Refused over a file that is not a Sonar token file unless `-Force`. See [the API](docs/api.md#the-token-file). |
| `-Force` | off | With `-TokenFile`: replace an existing file that is not a Sonar token file. |
| `-StableAddress` | on | The default: one access token per user in a private file and the browser's sign-in for a year, so the address is always `http://localhost:8642/` (bookmark it) and survives a restart. Another account on the machine still has no token. The switch overrides `stableAddress: false` in the config. |
| `-NoStableAddress` | off | Turn the stable address off (also `stableAddress: false`): a new token at every start and a URL that carries it. For a shared machine. |
| `-NewToken` | off | Make a new stable token now; every browser signs in again. The token file is `%LOCALAPPDATA%\AzlSonar\access.token` (Linux `~/.local/state/azlsonar/access.token`; `AZLSONAR_STATE_DIR` moves the folder). |
| `-Discover` | automatic | With no config and an Azure sign-in, Sonar finds the deployment in Azure (read-only), including one started by hand with Azure CLI or the portal, and picks the cluster deploying now; with several and none deploying it lists them and asks. The switch is for clarity. See [Running Sonar](docs/run.md#find-the-deployment-yourself-automatic-discovery). |
| `-NoDiscover` | off | Never discover by itself: with no config, print the ways to configure Sonar. |
| `-Cluster` | (none) | Discovery: follow this cluster by name and do not ask. A config file always wins. |
| `-ResourceGroup` | (none) | Discovery: look in this resource group. With no cluster resource yet, the Arc machines of the group are the nodes. |
| `-SubscriptionId` | (none) | Discovery: look in this subscription only (default: every subscription the Az context lists). |
| `-EventsPath` | (none) | Discovery: folders or event files to look in for the ZTP, verification and toolkit event files. Overrides the default places and the `AZLSONAR_EVENTS_PATH` environment variable. |
| `-NodeAddress` | (none) | Discovery: `name=address` pairs that override a node's address (`node01=192.0.2.11`). Without it: the IPv4 address Azure reports, else the host name. |
| `-Record` | (none) | Also append the run to this recording file (JSON Lines). See [Record and replay](#record-and-replay). A normal recording keeps identifiers (GUIDs, IP addresses, host and cluster names). |
| `-Publishable` | off | With `-Record`: also replace every identifier with a stable pseudonym, so the recording can be shared. Needs a new file. See [Share a recording](#share-a-recording-publishable). |
| `-ExtraTerm` | (none) | With `-Publishable`: extra strings that must never appear (a company or site name). |

Add `?demo=1` to the page URL to see the page with built-in sample data (a running deployment). `?demo=1&route=simplified` is a ZTP run of three machines (example names `iic-azl-n01` to `n03`): two are done, the third is installing the OS, and the ZTP events are in the logs. `?demo=1&route=osconfig` is an OS configuration run of three machines: a ZTP machine that converged after one retry, an ISO machine whose drivers step failed, and a ZTP machine still applying. `?demo=1&route=oem` shows two machines registering on the OEM image route (one updating its OS image, in `Download`; one bootstrapping, in `ArcConfiguration > ArcRegistration`). `?demo=1&replay=1` plays the demo deployment as a built-in recording, so you can try the replay controls without a file. Add `#details`, `#logaccess` or `#help` to open the Details pop-down, the Log access window or the Help box. Demo mode makes no API call of its own; when a Sonar back end serves the page it reads `/api/about` and `/api/guidance` only, to show the real version, links and phase guidance.

## Monitors (-Monitor)

`./Start-AzlSonar.ps1 -Monitor <name>` (or the `monitor` key of the config; the parameter wins) chooses what Sonar watches. `Auto`, the default, follows the whole flow and shows every tile for which it has data. A single monitor shows only its own tile and section, reads only the sources it needs, lists only its phases in **Log access**, and names itself in the page title. The name is accepted in any case and with dashes (`os-configuration`, `add-node`).

| `-Monitor` | Follows | Reads | Event or input file | Azure sign-in | Node access |
| --- | --- | --- | --- | --- | --- |
| `Auto` (default) | The whole flow, in order | Everything the config names | All of the files below | Yes | Seed node log, if reachable |
| `Discovery` | The toolkit's hardware discovery, before ZTP | The discovery folder only | `discoveryPath`: the folder `Invoke-HardwareDiscovery.ps1 -OutputPath` wrote (`<ServiceTag>.json` per node, `discovery-summary.json`) | No | No |
| `Provisioning` | ZTP, or the OEM image route | Azure (edge machines, Arc machines), the ZTP events, the OEM image probes | `ztpEvents.path` (`ztp-events.jsonl`) | Yes | Probes on the OEM image route only |
| `OsConfiguration` | The toolkit's OS configuration run | The OS configuration events and, for Arc Run Commands, Azure | `osConfigEventsPath` (`os-configuration-events.jsonl`) | Yes | No node logs |
| `Validate` | The toolkit's ARM Validate | The validation resources in Azure, the cluster resource, the ARM events, the seed node log | `armEventsPath` (`arm-deployment-events.jsonl`) | Yes | Seed node log |
| `Deployment` | The toolkit's ARM Deploy, then the post-deployment steps | The deployment resources in Azure, the cluster resource, the ARM events, the seed node log | `armEventsPath` | Yes | Seed node log |
| `Update` | A solution update | The toolkit's update events; the update resources in Azure, the cluster resource, the seed node log, and (with an update account) the cluster's own update service on one node | `updateEventsPath` (`update-events.jsonl`, written by `Get-AvailableSolutionUpdate.ps1` and `Start-AzureLocalSolutionUpdate.ps1`) | Yes, or **No** when the update event file is named (`updateEventsPath`, or an `update-events.jsonl` in the events folder of the other feeds): Sonar then reads that file only and shows the Azure live poll as *not connected* | Seed node log (not without Azure) |
| `AddNode` | Adding a node | The Arc machines, the cluster resource, the seed node log | none | Yes | Seed node log |
| `Repair` | Repairing a node | The Arc machines, the cluster resource, the seed node log | none | Yes | Seed node log |
| `Verification` | The toolkit's pre-cluster verification gate, between OS configuration and Validate: can the cluster deployment start, and what blocks it | The gate's event file only | `verificationEventsPath` (`precluster-verification-events.jsonl`) | No | No |

**Verification.** The tile and mode that follow the pre-cluster verification gate (verdict, counts, checks by category, and skipped checks that block). It reads only the gate's event file, so it needs no Azure sign-in and no node access; in `Auto` it is a tile between OS configuration and Validate. Everything about it is in [docs/verification.md](docs/verification.md). Sonar never runs or fixes a check.

Examples:

```powershell
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Monitor Discovery        # before ZTP, no Azure sign-in
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Monitor Provisioning     # during ZTP
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Monitor OsConfiguration  # during OS configuration
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Monitor Verification     # the pre-cluster verification gate, no Azure sign-in
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Monitor Validate         # during ARM Validate
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Monitor Deployment       # during ARM Deploy
```

Each monitor is explained, with a screenshot, in [Run one stage on its own](docs/run.md#run-one-stage-on-its-own--monitor) and in [the stages](docs/stages.md).

## Event files

Sonar follows the files the other tools write; it never writes them. Each is JSON Lines (one object per line), read from the start at every Sonar start, so a restart rebuilds the same view. A path in a config file is relative to that file. With `-InfrastructureFile`, Sonar derives the paths below from the master file.

| Tool | Config key | Default from the master file | The file | Fields | Reference |
| --- | --- | --- | --- | --- | --- |
| azurelocal-toolkit hardware discovery | `discoveryPath` | `provisioning.simplified.evidence_path\discovery` | A folder: `<ServiceTag>.json` per node and `discovery-summary.json` | Identity, BMC MAC, network ports, BOSS, warnings | [Discovery](docs/stages.md#discovery) |
| azurelocal-ztp | `ztpEvents.path` | `provisioning.simplified.evidence_path\ztp-events.jsonl` (simplified route only) | `ztp-events.jsonl` | `timestamp`, `node`, `state`, `evidence`, `nextAction`, `level`, `stage` | [Follow ZTP provisioning](#follow-ztp-provisioning) |
| azurelocal-toolkit OS configuration | `osConfigEventsPath` | `<events folder>\os-configuration-events.jsonl` (events folder: `deployment.events_directory`, else `%ProgramData%\AzureLocalToolkit\<cluster.name>\events`) | the same events folder (a run given `-ReportDirectory` without the key writes into the report directory) | `timestamp`, `node`, `stage`, `step`, `state`, `evidence`, `level`, `nextAction`, `method`, `transport` | [OS configuration](docs/stages.md#os-configuration) |
| azurelocal-toolkit ARM Validate and Deploy | `armEventsPath` | `<events folder>\arm-deployment-events.jsonl` | the same events folder (a run given `-ReportDirectory` without the key writes into the report directory) | `timestamp`, `node`, `stage`, `step`, `state`, `evidence`, `level`, `nextAction`, `runId`, `mode`, `cluster` | [Validate and Deploy](docs/arm-run.md) |
| azurelocal-toolkit pre-cluster verification gate, Plan (`-Mode Plan`) | none (the events folder of the other feeds) | `<events folder>\precluster-plan-events.jsonl` | the same events folder | `timestamp`, `node`, `stage`, `step`, `state`, `evidence`, `level`, `nextAction`, `runId`, `mode`, `cluster`, `applies`, `total`, `blocking` (no verdict: shown as planned, never as Fail) | [The Plan](docs/verification.md#the-plan-before-the-gate-has-run) |
| azurelocal-toolkit pre-cluster verification gate | `verificationEventsPath` | master file: the gate's report directory by the toolkit's rule (`deployment.pre_cluster_verification_report_directory`, else `arm-report\verification\live` next to the evidence folder) | `precluster-verification-events.jsonl` in the gate's report directory | `schema`, `runId`, `seq`, `ts`, `type`, `checkId`, `category`, `status`, `node`, `blocking`, `verdict` | [Verification](docs/verification.md#the-event-contract) |
| Sonar itself | `recordPath` / `-Record` | none | A recording you ask for | Sonar's own session format | [Record and replay](#record-and-replay) |

The event contract, with the state values each tool uses, is in [docs/reference/events.md](docs/reference/events.md) and [its JSON schema](docs/reference/events.schema.json).

## Start, stop and restart

- **Start:** `Connect-AzAccount`, then `./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml` (or `-ConfigPath`). It prints the URL with this start's access token and opens the browser. With no arguments it prints the three ways to configure Sonar and offers the guided setup.
- **Stop:** Ctrl+C in the window. Nothing changes in Azure or on the machines.
- **Restart:** run the same command again. Everything is read again from Azure and from the event files (the ZTP, OS configuration and ARM files are read from their start), so the view returns in full. The browser page notices the new instance and reloads; the access token is new, so open the URL Sonar prints. A recording is appended to, with a new session header. Restart after the master file or the config changes the node set, the route or the identity model, and after the log account changes. Sonar logs a notice when it sees the node set change in the master file, and re-resolves the feed paths from it (the file is checked every 60 seconds).
- **Port taken:** Sonar says what holds the port and offers the next free port; `-Port <other>` picks one, `-AutoPort` takes the next free one by itself.
- **Unattended or on a runner:** `-NoBrowser`, `-Credential` or a Key Vault credential so nothing prompts, and `-Record` to keep the run. See [Run from a pipeline](docs/run.md#run-from-a-pipeline-or-an-unattended-session) and [Restart Sonar mid-run](docs/run.md#restart-sonar-mid-run).
## Record and replay

Sonar can keep what the page was sent during a run and play it back later through the same page: the step tree, timers, phase chip, node status, tailer status and log pane rebuild exactly as they were at any moment of the run.

**Record** (live; needs the same sign-in and access as a normal run):

```powershell
./Start-AzlSonar.ps1 -ConfigPath ./config/clus01.json -Record ./recordings/clus01.jsonl
```

- The recording is JSON Lines, one event per line with its UTC time: a `session` header (Sonar version, the public config and the guidance), every published state (the first as a keyframe, then only what changed), every tailer status and every log line. An unchanged state is not written; a new keyframe follows once the changes since the last one add up to its size, so a long deployment stays small and any moment can be rebuilt quickly.
- Appending: start Sonar again with the same file and it adds a new session (nothing is overwritten). A file cut off mid-line (Sonar killed) is fine: the reader skips the partial line.
- Masked: only what the page was sent is written, after masking. Every string is masked again on the way to the file (the log account's password, `password=`, `secret=`, `token=`, `Bearer ...`, SAS `sig=`, `-Password ...`), plus the Key Vault vault and secret names as exact values. No credential, token or secret name reaches the file.
- **Recordings keep identifiers unless you record with `-Publishable`.** Masking removes secrets only. A normal recording still holds the subscription, tenant and principal GUIDs, IP and MAC addresses, the resource group, cluster and node names and host and domain names that appear in the logs and the step tree. Treat it like a log export and do not publish it as it is; see [Share a recording](#share-a-recording-publishable).
- `recordPath` in the config does the same as `-Record` (relative to the config file). The page shows a red **Recording** pill while it records.
- The `recordings/` folder of this repository is git-ignored. A recording holds the deployment's log text: treat it like a log export.

**Replay** (no Azure sign-in, no node access, nothing to configure):

```powershell
./Start-AzlSonar.ps1 -Replay ./recordings/clus01.jsonl -Speed 240 -StartAt deployment
```

| Parameter | Default | Meaning |
| --- | --- | --- |
| `-Replay` | (required) | The recording (`.jsonl`, or `.jsonl.gz`). |
| `-Speed` | `60` | Starting speed in recorded seconds per real second (0.1 to 3600). The page offers 1×, 30×, 60× and 240× (and yours). |
| `-StartAt` | the start | An offset into the recording (`1:42:10`, `90m`, `1h30m`, `45s`), a UTC time inside it, or a phase: `arc-registration`, `validation`, `deployment`. |
| `-Autoplay` | off | Start playing at once instead of paused. |
| `-Port`, `-NoBrowser` | | As for a live run. |

**Large recordings.** The page is sent the recording as one document, so a replay of a very long run needs memory in proportion to its size. A real five-hour recording of 137 MB (203,000 log lines, many of them very long) is better replayed after it is made publishable with the long lines cut (`-MaxLogTextLength`): see [Share a recording](#share-a-recording-publishable) for the measured start time and memory. `.jsonl.gz` is read directly.

The page says **Replay of clus01 · recorded 11 Oct 2026, 08:00** (your cluster and date) in a striped bar under the header, with a **Replay** badge, *Replay (not live)* instead of *Live* and *Logs (replay)* as the log title, so it is never mistaken for a live run. The transport bar has play/pause (Space when nothing else has the focus), the speed buttons, a scrubber over the whole run with markers (Arc registration, Validate, Deploy, each main Deploy step, failures, a Sonar restart, the end; click one to jump, or use **Jump to…**) and the position as the time since the current phase began (**Deploy +1:42:10**) next to the recorded clock time. Scrubbing rebuilds the exact state at that moment (the last keyframe before it plus the changes after it). Timers, durations and *Last poll* run on the replay clock. Export is not offered in a replay (the recording is the export).

## Share a recording (publishable)

A recording made with `-Publishable` (or rewritten with `scripts/Protect-Recording.ps1`) has every identifier replaced by a stable pseudonym (the same value always gets the same token inside one recording), keeps the structure, timestamps, step names and durations, and replays the same. The finished file is read back with a set of identifier detectors; if anything is left, nothing is written.

```powershell
# while recording (a new file; the finished file is verified, or renamed .NOT-PUBLISHABLE):
./Start-AzlSonar.ps1 -ConfigPath ./config/clus01.json -Record ./recordings/clus01.shareable.jsonl -Publishable

# from a recording you already have (the source is never changed):
./scripts/Protect-Recording.ps1 -Path ./recordings/clus01.jsonl -Destination ./recordings/clus01.publishable.jsonl.gz -MaxBytes 15MB

# count what is left, per category (never the values):
./scripts/Protect-Recording.ps1 -Path ./recordings/clus01.publishable.jsonl.gz -VerifyOnly
```

Token formats: `00000000-0000-0000-0000-000000000001` for GUIDs, `192.0.2.x`, `198.51.100.x`, `203.0.113.x` for IPv4, `2001:db8::N` for IPv6, `sub-0001`, `rg-01`, `cluster-01`, `node-01`, `host-01.dom-01.example.test`, `user-01`. See [Publishable recordings](docs/reference/publishable-recordings.md) for all of them, what the check can and cannot see, and what to review by hand before you publish. `examples/recording.publishable.example.jsonl` is a small recording made this way.

## Configuration reference

Unknown fields are ignored. Sonar validates the file at start and lists every problem at once. The same reference with an example and what each key changes on the page, how to update the config, how the master `infrastructure.yml` maps to it and the common mistakes: [docs/config.md](docs/config.md).

| Field | Required | Default | Meaning |
| --- | --- | --- | --- |
| `subscriptionId` | yes | | Subscription GUID of the Azure Local instance. |
| `resourceGroup` | yes | | Resource group of the instance (and its Arc machines and edge machines). |
| `clusterName` | yes | | The `Microsoft.AzureStackHCI/clusters` resource name. |
| `apiVersion` | no | `2026-10-01` | api-version for `clusters/deploymentSettings` and the update resources. The newest GA version on Microsoft Learn (the template reference lists no property change since 2024-04-01). A preview version stays possible (`2025-09-15-preview`, for a subscription that is whitelisted for it). |
| `apiVersionFallback` | no | `2025-10-01` | Tried once when `apiVersion` is not accepted (`InvalidApiVersionParameter`, `NoRegisteredProviderFound`); Sonar says so in the warnings. Empty = no fallback. |
| `edgeApiVersion` | no | `2026-10-01` | api-version for `edgeMachines` and their `jobs` (GA from 2026-10-01; the earlier versions are previews, from `2025-12-01-preview`). |
| `track` | no | `auto` | `auto` follows the deployment and an update when Azure reports one. `deployment` is accepted and behaves like `auto` today (the code treats it as a valid word and gives it no behaviour of its own). `add-node` or `repair` shows that operation after deployment (guidance, the Arc machines and the node log; Azure reports no steps for them). `update` always reads the update resources. Add node and repair are unverified against a live run. |
| `updateTrack` | no | `auto` | `off` never calls the update resources (`updateSummaries`, `updates`, `updateRuns`). |
| `monitor` | no | `Auto` | Which stage to watch alone: `Auto`, `Discovery`, `Provisioning`, `OsConfiguration`, `Verification`, `Validate`, `Deployment`, `Update`, `AddNode` or `Repair` (any case, dashes ignored). `-Monitor` overrides it. See [Monitors](#monitors--monitor). |
| `provisioningRoute` | no | `auto` | How the machines get ready before deployment: `simplified` (simplified machine provisioning, edge machines), `oem-image` (OEM image + Arc registration; edge machines are never read) or `auto` (simplified when edge machines for the configured nodes exist in the resource group, else oem-image). See [the two routes](#how-the-machines-get-ready-the-two-routes). |
| `identityModel` | yes | | `LocalIdentity` or `ActiveDirectory`. Picks the account guidance and whether `TrustedHosts` is needed. |
| `pollSeconds` | no | `20` | Azure poll interval, 5 to 3600 seconds. |
| `accessToken` | no | `true` | `false` turns the per-start access token off (single-user machine only). `-NoAccessToken` does the same. |
| `tokenFile` | no | (none) | File the access token is written to at start (user-only, removed at stop); relative to the config file. `-TokenFile` overrides it. Not with `accessToken: false`. See [the API](docs/api.md#the-token-file). |
| `stableAddress` | no | `true` | `false` goes back to a new access token at every start (shared machine). `-NoStableAddress` does the same. |
| `maxEventStreams` | no | `4` | Live browser streams served at once, 1 to 50; more get 429 and the page polls. |
| `nodes` | yes | | At least one node. |
| `nodes[].name` | yes | | Host name, unique. |
| `nodes[].address` | yes | | Host name or IP address Sonar connects to for logs (seed node only). |
| `nodes[].arcMachineName` | no | resolved | Arc resource name, only to override Sonar. Without it: on the simplified route, the Arc machine the node's edge machine names (the `ProvisionOs` job's target, else `properties.arcMachineResourceId`; `<device-id>-1`); on the OEM image route, the node name. |
| `nodes[].seed` | no | `false` | The node whose logs are tailed. At most one; when none is marked, the first node is used (with a warning). |
| `logs.paths` | no | `C:\CloudContent\MASLogs`, `C:\MASLogs`, `C:\CloudDeployment\Logs`, `C:\Observability`, `C:\Windows\System32\Bootstrap\Logs` | Folders tailed on the seed node. A folder that does not exist yet is checked again at every folder listing. |
| `logs.include` | no | `*.log`, `*.txt`, `*.xml` | File name patterns to tail (at least one). |
| `logs.exclude` | no | `*.etl` | File name patterns to skip (exclude wins; may be empty). |
| `logs.recurseDepth` | no | `3` | Sub-folder depth, 0 to 10. |
| `logs.activeWindowMinutes` | no | `30` | Only files written within this many minutes are tailed, 1 to 10080. |
| `logs.maxLinesPerPoll` | no | `500` | Lines read per poll across all files, 1 to 10000; the rest come next poll. |
| `logs.pollSeconds` | no | `pollSeconds` | Log poll interval, 1 to 3600 seconds. |
| `logs.transport` | no | `auto` | `auto` (WinRM, then SSH), `winrm` or `ssh`. |
| `credential.source` | no | `prompt` | `prompt` (asks once at start), `parameter` (`-Credential`; without it the current Windows identity is used for WinRM) or `keyvault`. |
| `credential.vault` | for `keyvault` | | Key Vault name. |
| `credential.usernameSecret` | for `keyvault` | | Secret that holds the user name. |
| `credential.passwordSecret` | for `keyvault` | | Secret that holds the password. |
| `credential.password`, `.secret`, `.secretValue` | never | | Rejected: secrets never go in the config file. |
| `discoveryPath` | no | (none) | The folder the toolkit's `Invoke-HardwareDiscovery.ps1` wrote (`-OutputPath`: one `<ServiceTag>.json` per node and `discovery-summary.json`). Sonar reads it for the **Discovery** stage that comes before ZTP. Relative to the config file. See [Discovery](docs/stages.md#discovery). |
| `osConfigEventsPath` | no | master file: `<events folder>/os-configuration-events.jsonl` (`deployment.events_directory`, else `%ProgramData%\AzureLocalToolkit\<cluster.name>\events`); else (none) | The event file of the toolkit's OS configuration run (`Invoke-AzureLocalOsConfiguration.ps1`; JSON Lines with `timestamp`, `node`, `stage`, `step`, `state`, `evidence`, `level`, `nextAction`, `method`, `transport`). Sonar follows it and builds the **OS configuration** mode from it. Relative to the config file. See [OS configuration](docs/stages.md#os-configuration). |
| `armEventsPath` | no | master file: `<events folder>/arm-deployment-events.jsonl`; else (none) | The event file of the toolkit's ARM Validate and Deploy run (`Invoke-AzureLocalArmDeployment.ps1`; JSON Lines with `timestamp`, `node`, `stage`, `step`, `state`, `evidence`, `level`, `nextAction`, `runId`, `mode`, `cluster`). Sonar follows it and shows the checks, validation results, deployment progress and known-failure hints in the **Validate** and **Deployment** modes. Relative to the config file. See [Validate and Deploy from the toolkit](docs/arm-run.md). |
| `verificationEventsPath` | no | master file: `<gate report directory>/precluster-verification-events.jsonl` (the toolkit's rule: `deployment.pre_cluster_verification_report_directory`, else `arm-report/verification/live` next to the evidence folder, else next to `media_path`, else in the folder of the master file); else (none) | The event file of the toolkit's pre-cluster verification gate (JSON Lines, schema 1: `runId`, `seq`, `ts`, `type` RunStarted, Check or RunCompleted, `checkId`, `category`, `status`, `node`, `message`, `remedy`, `source`, `blocking`, and on RunCompleted `verdict`, `counts`, `fileHash`, `expiresUtc`), or the folder that holds it. Sonar follows the latest run in it and builds the **Verification** mode (verdict banner Pass, Fail, Running or Expired, counts by status, the checks by category, a skipped check called out as blocking). Run it alone with `./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Monitor Verification`. Relative to the config file. See [Verification](docs/verification.md). |
| `recordPath` | no | (none) | Record every run to this file, as with `-Record` (which overrides it). Relative to the config file. See [Record and replay](#record-and-replay). |
| `ztpEvents.path` | no | (none) | The event file of the [azurelocal-ztp](https://github.com/AzureLocal/azurelocal-ztp) provisioning scripts (JSON Lines: `timestamp`, `node`, `state`, `evidence`, `nextAction`, `level`, `stage`). Sonar follows it and shows each event in the log pane. Relative to the config file. See [Follow ZTP provisioning](#follow-ztp-provisioning). |

Fixed limits (not configurable): the folders are listed (`Get-ChildItem`) on every 3rd log poll or after 60 s, whichever comes first, and the known active files are tailed in between; at most 300 active files and 2000 tracked files; 1 MiB per file per poll; a file already present at start is read from 16 KiB before its end; the back end keeps the last 5000 log lines and up to 5000 state snapshots; at most 10 browser tabs stream at once.

## Follow ZTP provisioning

Before a deployment exists, the machines are provisioned: [azurelocal-ztp](https://github.com/AzureLocal/azurelocal-ztp) mounts a virtual USB over the BMC, boots the nodes into the maintenance environment, collects the ownership vouchers and creates the edge machines. Its watch writes one JSON object per line (`Mounted`, `Booting`, `MaintenanceEnvironmentRunning`, `VoucherWritten`, `ReadyForPortal`, the failure states, and `StageStarted` / `StageCompleted` / `StageFailed`) to a local file. Point Sonar at that file and the events appear in the log pane, ordered by their own UTC time, next to the edge machine progress Sonar already reads from Azure (route `simplified`):

```json
{
  "provisioningRoute": "simplified",
  "ztpEvents": { "path": "./ztp-events.jsonl" }
}
```

Sonar only reads the file (it is opened with read sharing while the scripts append) and never writes it. `Start-ZtpMonitor.ps1` in the ZTP repository writes this config for you and starts Sonar. Errors and warnings (`level`) are coloured by the log pane's usual rules; the recording and replay carry the events like any other log line.

Three ZTP stages work on each machine, and Sonar shows each as a step of it:

- **Management address (maintenance environment)** (`Device`): before the claim.
- **Management address on the management NIC** (`Network`): after the OS install.
- **BIOS restored** (`Restore`): the final BIOS values, where the install needed temporary ones.

A machine is done when Azure reports it Provisioned, its Network step succeeded, and its Restore step succeeded or is not applicable. When every machine is done, the header reads **ZTP complete: OS configuration next**, with a link to the OS configuration guide on [azurelocal.cloud](https://azurelocal.cloud). The next step after ZTP is OS configuration (drivers, `C:\SBE`, DHCP off, DNS, time, the deployment admin), not Validate. See [Following a zero-touch provisioning run](docs/ztp.md).

## How the machines get ready: the two routes

Before the cluster deployment starts, each machine has to run the Azure Stack HCI OS and be registered with Azure Arc. Azure Local has two ways to get there, and Sonar follows both:

| | Simplified machine provisioning (preview) | OEM image + Arc registration |
| --- | --- | --- |
| How it works | You claim the machine in Azure; Azure installs the OS and onboards it. Each machine is an edge machine (`Microsoft.AzureStackHCI/edgeMachines`, api `2025-12-01-preview`) with a `jobs/ProvisionOs` job. | The machine runs the OS from the OEM image; you run `Invoke-AzStackHciArcInitialization` on it. There are no edge machines. |
| Phase in Sonar | **Provisioning** | **Arc registration** |
| Progress | Edge machine lifecycle `Creating` → `AwaitingConnection` → `Provisioning` → `ReadyForOs` → `InstallingOs` → `Provisioned` (`lifecycleDetails.lifecycleStatus`), with `provisioningState` and `machineState`; the lifecycle stages and sub-stages; the `ProvisionOs` job steps (`CreatedTargetArcMachine` … `BootIntoTargetOS` … `InstallExtensions`, `DeleteUnusedRoleAssignments`, `DeleteUnusedArcMachine`) with each step's `exception[]`; the job status (`DeploymentSuccess`, `DeploymentFailed`) and its `properties.error`. | What `Invoke-AzStackHciArcInitialization` does, per machine, in three groups. **OS image update** (zero-day solution update, only when the OEM image is not the latest: `Scan`, `Download`, `Install`; Learn: typically 40-45 minutes, then a reboot, then the registration is run again) and **Bootstrap** (`NetworkConfig`, `RemoteConfig`, `WebProxy`, `TimeServer`, `HostName`, `ArcConfiguration` with `ArtifactsUpload`, `ConnectivityValidation`, `ArcRegistration`, `ArcExtensionInstall`), read on the node with `Get-ArcZeroDaySolutionUpdateStatus` and `Get-ArcBootstrapStatus` (read-only, over the tailer's transport and account, every `pollSeconds`, only during this phase); **Azure registration**: the Arc machine appears (`Microsoft.HybridCompute/machines`, api `2024-07-10`) and turns `Connected`. Lifecycle `NotStarted` → `UpdatingOsImage` → `Bootstrapping` → `Registered`, or `Failed` with the node's `Errors` text. A node that stops answering (the reboot after the update) shows *Rebooting / unreachable since* instead of failing. The mandatory extensions install later, during Validate: they appear in their own group (*Extensions (installed during Validate)*) once a validation exists. |
| Arc machine name | `<device-id>-1`, read from the edge machine (the job's target `provisioningRequest.onboardingConfiguration.resourceId`, else `properties.arcMachineResourceId`). While the OS installs, `arcMachineResourceId` points at the maintenance environment's `ROE1-…` machine in a managed resource group, which is why the job target comes first. | The host name. |
| Ready when | Lifecycle `Provisioned` and the job `DeploymentSuccess`. With the ZTP event file, the ZTP Network step succeeded, and the Restore step succeeded or is not applicable. The status then reads **ZTP complete: OS configuration next**, never *Ready for Validate*. | Arc machine `Connected` and bootstrap `Succeeded` (Arc `Connected` alone on nodes without the bootstrap cmdlets). When every machine is registered and no validation exists, the status reads **Ready for Validate**. |

`provisioningRoute` picks the route (`auto` by default: simplified when edge machines for the configured nodes exist, else OEM image). With `auto`, edge machines that match no configured node (by name, host name or an explicit `arcMachineName`) do not count; Sonar says so in the warnings.

## What each phase shows

The header shows the current phase, worked out from what Azure reports, in this order: deployment, else validation, else the machine-readiness phase of the route (provisioning or Arc registration):

| Phase | When | What Sonar shows |
| --- | --- | --- |
| **Discovery** (before ZTP) | `discoveryPath` is set (the folder of the toolkit's `Invoke-HardwareDiscovery.ps1`) and nothing else has started | The **Discovery** mode: a card per machine with its service tag, ports and MACs, the suggested management port and the BOSS card, and what to check before ZTP. Waiting, running, failed and done states. [Details](docs/stages.md#discovery). |
| **Cluster card** (Validate, Deployment, Update, Add node, Repair) | Any of those modes | A card above the machine cards: the cluster resource (status, connectivity, provisioning state, solution version, machines) as Azure reports it, the validation result with failures first, deployment progress and elapsed time, the update state with current and target version, the last error; *The cluster resource does not exist yet* before Validate creates it. Selecting it shows the cluster-level steps. [Details](docs/tour.md#the-cluster-card). Unverified against a live run. |
| **Provisioning** (simplified route) | No validation or deployment steps yet | The **Provisioning** panel: one entry per machine with its lifecycle chip, Sonar's progress estimate (from the lifecycle and the finished job steps; the job's own `percentComplete` is in the tooltip, because it read 50 even after success in recorded responses), the Arc machine it resolved, and the tree of lifecycle stages and `ProvisionOs` steps with live timers and errors inline. Logs from `C:\Windows\System32\Bootstrap\Logs` once the OS is installed. |
| **Arc registration** (OEM image route) | No validation or deployment steps yet | The same panel titled **Arc registration**: per machine, the *OS image update*, *Bootstrap* and *Azure registration* groups with the node's own step names, step counters, live timers and error text; *Ready for Validate* when every machine is registered. Logs from `C:\Windows\System32\Bootstrap\Logs`. |
| **Validation** | `reportedProperties.validationStatus` has steps | The validation step tree: each step's status, start, end, duration and error text, the running step with a live timer, progress counts. |
| **Deployment** | `reportedProperties.deploymentStatus` has steps | The nested deployment step tree (steps within steps), with the same detail, and the live logs from the seed node. |
| **Done** | The deployment succeeded | The finished trees with durations; the logs stay on the node. |
| **Update** (unverified against a live run) | Azure reports an update installing (`updateSummaries` state *UpdateInProgress*) on a deployed cluster | The update's step tree from `updateRuns` (steps, times, expected time when Azure gives it, errors), the update version and the summary (solution and SBE version, failed health checks). Built from the Microsoft Learn REST reference only. |
| **Add node**, **Repair** (unverified against a live run; a tile of their own, no Health mode) | `track` is `add-node` or `repair` in the config (or `-Monitor AddNode` / `Repair`) and the deployment is done | The guidance card (`Add-Server` / `Repair-Server`, monitoring with `Start-MonitoringActionplanInstanceToComplete`, `-Rerun`, storage rebalance), the Arc machines and the live node log. |
| **Failed** | The active phase reports an error (a failed machine counts during provisioning and Arc registration) | The failed step with its exception text expanded inline; select it to filter the logs to its time window. The phase chip names the phase that failed (`Failed: Provisioning`). |

**When Azure lags behind the node.** The deployment step list can say *Deploy not started* while the seed node is already running (it did, on a live run). Sonar then labels it: the role and interface that the node log shows (for example `BareMetal:EnableWindowsFeaturesForDeployment`) is shown as the current step, marked *from node log*, and a note says where the information was read. After a failed attempt, until Azure rewrites the result, a newer running ARM deployment is shown as *re-run pending*. At the start of Deploy mode a note says which part runs: the limited Environment Checker, the full Environment Checker, then cloud deployment (Learn, 12.2611 latest). Both are inferred from the node log and the ARM deployment list and are unverified end to end.

The Provisioning / Arc registration panel collapses once validation starts; open it again with its *Machines* toggle. The machine data stays in `/api/state` (`provisioning`) and in the export.

Live logs: every line with its time, level (errors and warnings highlighted; zero-count summaries such as `Failed: 0` are not flagged) and file; filters by level, text, file and step. A line with its own timestamp is placed by that time (converted to UTC with the node's offset); a line without one is placed by the time Sonar received it and marked `~` (approximate). **Export** downloads one JSON bundle: config without secrets, the latest state, the change-only state timeline, the log lines and metadata that says how much the caps dropped.

## Where the logs are

Confirmed on a real two-node Azure Local 2609 deployment with Local Identity (10 Oct 2026), on the seed node during the Deploy pass, read as the non-built-in deployment local admin (see [docs/research.md](docs/research.md)):

| Folder | What is there | When |
| --- | --- | --- |
| `C:\CloudContent\MASLogs` (and `ASSecurityOSConfigLogs`) | `BareMetal_*`, `AzureStackOSConfig_*`, `WDAC_*`: one file per step, timestamp in the file name | From the start of Deploy |
| `C:\MASLogs` | `BareMetal_*`, `Install-LCMController_*`, `LCMECELiteLogs\summary.*.log.xml` | From the start of Deploy |
| `C:\Observability` | `OSConfig\*`, `ObsScheduledTaskTranscripts\*`, `CredScanLogs\*` | From the start of Deploy |
| `C:\CloudDeployment\Logs` | Environment Checker and cloud deployment logs (Learn names the folder, not the files) | **Not there** about 10 minutes into Deploy; appears later in the run. Sonar keeps checking. |
| `C:\Windows\System32\Bootstrap\Logs` | `setup.log`, `arcInstallLog-*.txt`, `AzStackHci.ArcConnection.Debug.log\PowerShell_transcript.*`, ETW `*.etl` (skipped) | Provisioning and Arc registration: bootstrap, Arc agent install, the registration transcript |

**How far to trust the log-access card.** Each entry on the card carries a confidence badge. **Confirmed on Azure Local 2609 (Local Identity)** means the folders and the account were checked on a real deployment. **From Microsoft docs — not yet confirmed** means the entry comes from Microsoft Learn only (today: every Active Directory entry, and the provisioning, validation and post-deployment phases); on your version or identity model the details may differ. Either way Sonar watches every known log folder, so it still finds the logs; if an entry is wrong for you, please open an issue.

Also on the nodes, not tailed by default (add them to `logs.paths` if you need them; on the OEM image route the agent log is worth adding while the machines register): `C:\ProgramData\AzureConnectedMachineAgent\Log` (`himds.log`, `azcmagent.log`) and `C:\ProgramData\GuestConfig\ext_mgr_logs`, `extension_logs` (Arc agent and extensions). Before the OS is installed, the maintenance environment keeps its logs under `/var/log`; get them through the Configurator app support package.

## Which account reads the logs

Learn does not document the permissions on these folders; members of the node's local Administrators could read them in a live test. The page's **Log access** window (the button in the top bar) shows the same guidance for your identity model, with sources.

| Phase | Local Identity | Active Directory |
| --- | --- | --- |
| Provisioning (OS installed) | The local admin set when provisioning, or the non-built-in local admin you created with the same credentials on every node | The local administrator (same on every node); if the nodes were joined to the domain before deployment (2604+), the deployment user added to local Administrators |
| Arc registration (OEM image) | The built-in `Administrator` until the deployment local admin exists, then the deployment local admin | The built-in `Administrator` until the deployment admin exists, then the local administrator used for deployment (or the deployment user, if the nodes were joined to the domain beforehand) |
| Validation | The deployment local admin (`localAdminUserName`), non-built-in | The local administrator |
| Deployment | The deployment local admin | The local administrator, or the domain account you give Sonar once the nodes are joined and it is in local Administrators |
| After deployment | The deployment local admin; `RecoveryAdmin` (password in Key Vault) | The local administrator, or the domain account you give Sonar |

Do not use the built-in `Administrator` for validation or deployment: deployment renames it to `ASBuiltInAdmin`, so it stops working mid-run (Sonar warns at start). It is fine while the machines register with Arc. Azure side: Reader on the resource group is enough for everything Sonar does.

## Read-only and security model

- **Loopback only, with an access token.** The server binds `localhost` and `127.0.0.1` only, answers this machine only, accepts only `GET` (others get 405) and serves a fixed list of files. By default the URL Sonar prints and opens carries a per-start token (see [Security](#security)).
- **Never writes to Azure.** Every Azure call is a `GET` through `Invoke-AzRestMethod`. Arc run command and Arc SSH are not used because both write to Azure.
- **Never writes to a node.** Each poll runs one read-only script that lists and reads log files with shared read access (the writer and log rotation are never blocked). Over SSH the script is streamed through stdin; no file is written on the node. Sonar keeps no state on the node.
- **Never changes the workstation.** Sonar reads `TrustedHosts` and tells you what is missing; it never sets it. The only file it ever writes is the recording you ask for with `-Record` (or `recordPath`), and it only appends to it.
- **Recordings.** A recording holds what the page was sent, masked again on the way to the file (see [Record and replay](#record-and-replay)): no credential, token or Key Vault name. It still holds identifiers unless it was made with `-Publishable`. A replay (`-Replay`) reads that file only: no Azure sign-in, no call to Azure, no connection to a node.
- **Secrets.** No secret is allowed in the config file. Key Vault secrets are read once at start and kept in memory as a `PSCredential`. `/api/config` carries no secrets, no secret names and no node addresses; the seed node's address is in the tailer status (`/api/logs`, the stream, the export) and the node addresses in `/api/details`, and `/api/state` holds the Arc machine resource IDs (with the subscription ID), so treat every API answer like the deployment itself ([API reference](docs/api.md)). Log text is redacted before it is stored, served or exported: the log account's password, and common secret formats (`password=`, `secret=`, `token=`, `AccountKey=`, `Bearer ...`, SAS `sig=`, `-Password ...`).
- **SSH host keys.** The SSH fallback accepts the node's host key on first use (Posh-SSH `-AcceptKey`). Use it on a management network you trust.
- **Resource use.** Bounded memory (5000 lines, 5000 snapshots, 2000 tracked files), at most 4 live browser streams (`maxEventStreams`), and a slow or stuck browser tab is dropped instead of slowing the others.

## Security

### What protects the page

- **Loopback only.** Sonar listens on `localhost` and `127.0.0.1` only, answers requests from this machine only, and accepts only `GET`.
- **An access token, on by default.** Sonar keeps one random token (32 hex characters) per user in a private file, so the address is always `http://localhost:8642/` (`-NoStableAddress` makes a new token at every start; `-NewToken` rotates it). The URL it prints and opens, `http://localhost:<port>/?t=<token>`, carries it once; Sonar answers with a cookie (`sonar_t`, `HttpOnly`, `SameSite=Strict`) and redirects to the same address without the token, so it stays out of the address bar and the history. Every other request, the page and every `/api` route included, needs that cookie and gets 401 without it. The token is new at every start, is never logged, recorded, exported or shown (it is masked like a password), and is compared in constant time.
- **Host and Origin checks.** A request must name `localhost`, `127.0.0.1` or `[::1]` with Sonar's port in its `Host` header (anything else gets 400), and an `Origin` header, when there is one, must be Sonar's own (anything else gets 403). That defeats DNS rebinding, where a web page on the internet gets your browser to talk to a name that points at your own machine.
- **Browser hardening.** Every response carries `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`, `X-Frame-Options: DENY` and a `Content-Security-Policy` that allows only Sonar's own files (no inline script or style). The page writes data into the DOM as text, and follows a link from the back end only when it is `https` on `azurelocal.cloud`, `learn.microsoft.com` or `github.com`. Only a fixed list of files is served.
- **Limits.** At most 4 live streams at once (`maxEventStreams`, 429 beyond it), one `/api/logs` answer is capped at 2000 lines and about 2 MB, and `since` must be a whole number.

### What an operator should know

- **Loopback is not a security boundary on a shared host.** On a jump host every signed-in account (and every program they run) can reach `localhost`. The access token is what keeps another account out: do not paste the printed URL into a shared chat, a ticket or a screen share, and do not leave Sonar running unattended. If you start Sonar with `-NoAccessToken` (or `accessToken: false`), any local account can read the page: use that on a single-user machine only.
- **The page shows addresses.** Details lists the nodes' management addresses, the resource group and the first 8 characters of the subscription, and the logs hold whatever the nodes log (secrets are masked, not guaranteed absent). Treat the page and the export like the deployment itself.
- **Remote access** is an SSH tunnel or a remote desktop session, never a changed binding. Open the printed URL on the machine where Sonar runs (or through the tunnel, with the same `?t=` URL).

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| `No Azure sign-in found in this PowerShell session` | Run `Connect-AzAccount` in the same PowerShell 7 window, then start Sonar again. Only `-Monitor Update` with the toolkit's update events (`updateEventsPath`) starts without a sign-in: it shows the events only and marks the Azure live poll as not connected ([run.md](./docs/run.md#follow-an-update-with-no-azure-sign-in)). |
| `Az PowerShell (Az.Accounts) is not installed` | `Install-Module Az.Accounts -Scope CurrentUser`. |
| `GET deploymentSettings ... failed` (403 or 404 on the subscription) | Wrong subscription in the Az context or no access: `Set-AzContext -Subscription <id>` and check you have Reader on the resource group. A 404 on `deploymentSettings` alone is normal before the deployment starts (phase: provisioning or Arc registration). |
| The page shows **Arc registration** but you use simplified machine provisioning | With `provisioningRoute: auto`, no edge machine matched a configured node. Name the nodes after the edge machines (or their host names), or set `provisioningRoute` to `simplified`. The warnings say how many edge machines matched nothing. |
| A machine stays **Not started** on the OEM image route | Nothing read on the node and no Arc machine with the node's name in the resource group: run `Invoke-AzStackHciArcInitialization` on the node, or set `nodes[].arcMachineName` if you registered it under another name. The *OS image update* / *Bootstrap* groups say *not read from the node yet* with the reason when Sonar cannot reach the node (same WinRM/SSH requirements as the log tailer). |
| Logs unavailable: `... is not in the WinRM client TrustedHosts list` | Workgroup (Local Identity) nodes and IP addresses use NTLM. In an elevated session: `Set-Item WSMan:\localhost\Client\TrustedHosts -Value '<address>' -Concatenate -Force`. Check with `Get-Item WSMan:\localhost\Client\TrustedHosts`. |
| Logs unavailable: `WinRM: Access is denied` | The account is not a local admin on the node, or it is a local account that is not the built-in Administrator and the node filters its token (`LocalAccountTokenFilterPolicy` must be 1; it was 1 on the test nodes). Use the deployment local admin, not `Administrator`. |
| Logs unavailable: WinRM cannot connect (timeout, firewall, `5985`) | WinRM is blocked from this workstation. Install Posh-SSH (`Install-Module Posh-SSH -Scope CurrentUser`) and keep `logs.transport` at `auto`, or set it to `ssh`. SSH needs a credential (prompt, `-Credential` or Key Vault) and `sshd` running on the node. |
| `SSH: the Posh-SSH module is not installed` | `Install-Module Posh-SSH -Scope CurrentUser`, then restart Sonar. |
| `Not created yet (checked at every folder listing): C:\CloudDeployment\Logs` | Normal early in Deploy: the folder appears later. The other folders are tailed meanwhile. |
| `Port 8642 is not available for http://localhost:8642/ ...` | Another process holds the port or its URL registration. The message names what holds it (the URL reservation from `netsh http show urlacl` and the owning process, where Windows reports them) and the next free port. Start with `-Port <that port>`, or add `-AutoPort`. |
| `Cannot write the recording ...` or `The recording path is a folder` | `-Record` (or `recordPath`) must name a file in a folder you can write to, for example `./recordings/clus01.jsonl`. Sonar checks it before it starts. |
| `The Recorder stopped unexpectedly` | Writing the recording failed (for example the disk is full). The live view carries on; restart Sonar with the same `-Record` file to append a new session. |
| `... is not an AzL Sonar recording` or `... holds no state snapshots` | `-Replay` needs a file written by `-Record`. A recording made before the first state was published has nothing to play. |
| `-StartAt ... is past the end of the recording` | The offset is longer than the recording; the message gives its length. |
| `N line(s) of the recording are not valid events and were skipped` | Usually the last line of a session cut off when Sonar was killed. Harmless. |
| The page says **Polling** instead of **Live** | The live stream dropped or 10 tabs are already open; the page polls every 5 s and reconnects by itself. Close extra tabs. |
| The log account stopped working mid-deployment | It was the built-in `Administrator`, which deployment renames to `ASBuiltInAdmin`. Restart Sonar with the deployment local admin. |
| `credential.source is keyvault but Az.KeyVault is not installed` | `Install-Module Az.KeyVault -Scope CurrentUser`; the signed-in account needs secret get on the vault. |

## Screenshots

Demo data (example names only); the [tour of the page](docs/tour.md) explains each part.

![The page during a ZTP run](docs/images/tour-main.png)

| | |
| --- | --- |
| ![Details: what Sonar collected and is using](docs/images/tour-details.png) | ![The Log access window](docs/images/tour-log-access.png) |
| ![An Azure step with its details](docs/images/tour-azure-step.png) | ![The dark theme](docs/images/tour-dark.png) |

## Further reading

- [Tour of the page](docs/tour.md), [Getting started](docs/getting-started.md), [Running Sonar stage by stage](docs/stages.md), [Log access](docs/log-access.md) and [How it works](docs/how-it-works.md)
- [API reference](docs/api.md): every route of Sonar's local HTTP API (state, logs, the live stream, export, replay), the access token and cookie handshake, response fields with real examples, and curl and PowerShell recipes
- [Design](docs/design.md): the data model, the page server and the behaviour contract
- [What Sonar reads](docs/how-it-works.md#what-sonar-reads): the read-only Azure calls and node reads Sonar makes. The full reference for the Azure, Redfish and Configurator app calls of a ZTP run is in the ZTP docs: [API reference](https://github.com/AzureLocal/azurelocal-ztp/blob/main/docs/appendix/api-reference.md) and [the Configurator app API](https://github.com/AzureLocal/azurelocal-ztp/blob/main/docs/appendix/configurator-app-api.md)
- [Research](docs/research.md): Microsoft Learn sources and what was verified live
- [Publishable recordings](docs/reference/publishable-recordings.md) and the [event feed](docs/reference/events.md) (the JSON Lines contract other tools can emit, and how to launch Sonar from a deployment pipeline)
- API helper: `Invoke-AzlSonarApi` (exported by the module, or `./scripts/Invoke-AzlSonarApi.ps1`) calls the read-only [API](docs/api.md) the supported way: the token handshake, `/api/logs` paging with gap and restart detection, `/api/events` as objects, `/api/export` to a file. Start Sonar with `-TokenFile ./sonar.token` and pass `-TokenFile` to the helper.
- Export bundle: `./scripts/Export-SonarBundle.ps1 -Recording <file> -OutDirectory <dir>` writes a timeline JSON and a self-contained HTML report from any recording.
- Tests: `Invoke-Pester -Path tests` (Pester 5; no Azure or node calls). Lint: `Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1`. See [CONTRIBUTING.md](CONTRIBUTING.md) and the [CHANGELOG](CHANGELOG.md).
