# Running Sonar, by purpose

One section per purpose. Each lists the commands, what Sonar shows, what to expect and do, and the access it needs. Sonar only reads: it never changes Azure or the machines. Every section assumes PowerShell 7.4 or later and the repository cloned (see [Getting started](./getting-started.md)).

In every command, `-InfrastructureFile ./infrastructure.yml` (the master file, the default way) can be replaced by `-ConfigPath ./config/clus01.json`. How the two are configured: [Start here](./start-here.md#three-ways-to-configure-sonar).

The ZTP run has a page of its own for each stage (Boot, Bootstrap, Vouchers and the claim, Install OS, Device, Network, Restore, Handoff): [Running Sonar, stage by stage](./stages.md); the Log access window (which account and folders for each phase) is explained in [Log access](./log-access.md). Access for each purpose is summarised in its section. The full picture, which roles and network paths a run needs, is in the toolkit's [access and connectivity](https://github.com/AzureLocal/azurelocal-toolkit/blob/main/docs/access-and-connectivity.md) page.

The Validate, Deployment, Update, Add node and Repair modes start with a **cluster card** (the cluster resource as Azure reports it, the mode's result, the last error): [what it shows](./tour.md#the-cluster-card).

## Watch the hardware discovery (before ZTP)

**When:** you ran, or are about to run, the toolkit's `Invoke-HardwareDiscovery.ps1` (the first stage of the flow, before ZTP). Sonar reads the files it writes; it never talks to an iDRAC.

```powershell
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Monitor Discovery
```

**What Sonar shows:** the **Discovery** mode, a card per machine with its service tag, the ports with their MACs, the suggested management port and the BOSS card, and what to check before ZTP. [Details](./stages.md#discovery).

**Access:** read access to the discovery folder (`discoveryPath`). `-Monitor Discovery` needs no Azure sign-in, reads no node and asks for no log account (no credential prompt; `-Credential` is not needed). `-Monitor Verification` is the same.

## Run one stage on its own (-Monitor)

By default Sonar follows the whole flow (`-Monitor Auto`): Discovery, Provisioning, OS configuration, Verification, Validate, Deployment, Post-deployment (when the toolkit has written its events) and Update. To watch one stage, name it. Only that tile and section show (the others are hidden, not greyed), only the sources that stage needs are read, **Log access** lists only its phases, and the page title names it.

| Launch line | Shows | Reads |
| --- | --- | --- |
| `./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Monitor Discovery` | Discovery | The discovery files only. No Azure sign-in. |
| `... -Monitor Provisioning` | Provisioning (ZTP) or (OS image) | Azure, the ZTP event file, the OEM image probes. |
| `... -Monitor OsConfiguration` | OS configuration | The OS configuration event file and, for Arc Run Commands, Azure. No node logs. |
| `... -Monitor Verification` | Verification | The pre-cluster verification gate's event file only. No Azure sign-in, no node. See [Verification](./verification.md). |
| `... -Monitor Validate` | Validate | The validation resources in Azure and the seed node's log. |
| `... -Monitor Deployment` | Deployment and Post-deployment | The deployment resources in Azure and the seed node's log, and the toolkit's `post-deployment-events.jsonl`. With that file in the events folder it also starts with **no Azure sign-in**: it then reads the event file only ([no sign-in](#follow-the-post-deployment-run)). |
| `... -Monitor Update` | Update | The update resources in Azure and the seed node's log. With the toolkit's update events (`updateEventsPath`) it also starts with **no Azure sign-in**: it then reads the event file only ([no sign-in](#follow-an-update-with-no-azure-sign-in)). |
| `... -Monitor AddNode` | Add node | The Arc machines and the seed node's log. |
| `... -Monitor Repair` | Repair | The Arc machines and the seed node's log. |

The same choice is the `monitor` key of a config file (`Set-AzlSonarConfig -Path ./config/clus01.json -Key monitor -Value OsConfiguration`); `-Monitor` overrides it. A config `track` of `health` is accepted and treated as `auto` (there is no Health mode).

## Watch a ZTP run

**When:** [azurelocal-ztp](https://github.com/AzureLocal/azurelocal-ztp) provisions bare machines with Microsoft's simplified machine provisioning. `scenario.os_install` is `simplified`.

```powershell
Connect-AzAccount -Tenant <tenant-id>
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml
```

The ZTP event file is `<provisioning.simplified.evidence_path>/ztp-events.jsonl` in the master file. Sonar finds it from there, so start Sonar on the machine where ZTP runs (or where that folder is shared). With a config file, set `ztpEvents.path`.

**What Sonar shows** (page at `http://localhost:8642/`):

- The **Provisioning (ZTP)** mode: a card per machine (its full name, its state in plain words, the Arc connection, what it waits on, a progress bar while it runs) and the Steps box with the machine's steps. See the [tour of the page](tour.md).
- Per machine, three ZTP steps from the event file:
  - **Management address (maintenance environment)** (stage Device): before the Azure claim, ZTP sets the static management address on the port with the management MAC. Shown before the edge machine exists. Skipped when the machine has no maintenance address; the next step does the job then.
  - **Management address on the management NIC** (stage Network): after the OS install, the address is moved to the management NIC through the edge machine's per-NIC API.
  - **BIOS restored** (stage Restore): where ZTP set temporary BIOS values for the install (for example a Fibre Channel HBA off), it puts the final values back, restarts the machine and waits for Arc to reconnect. Not applicable when a machine has no temporary values.
- Live log pane: the `[ztp]` event lines, coloured by level. Click a machine's card to see only its lines, or a ZTP step to see the events of that stage. Choose the file `ztp-events` to see only the event lines.

**What the end looks like.** A machine is done when Azure reports it Provisioned, its Network step succeeded and its Restore step succeeded or is not applicable. When every machine is done the cards read **ZTP complete** with *Next: OS configuration*, and the summary says "ZTP is complete: all N machines are provisioned. Next: OS configuration". That means: ZTP's job is over (it writes files only after this), and the next step is OS configuration (OEM drivers, `C:\SBE`, DHCP off, DNS and time, the deployment admin), then Validate. Nothing is wrong when Sonar sits there: start OS configuration. A failed state turns the machine red with the event's text; fix it, rerun that ZTP stage, and the machine goes on from there.

**Access:** Reader on the resource group of the edge machines and on the managed resource group that holds their Arc machines (Reader on the subscription covers both); Az.Accounts signed in; read access to the event file's folder. No access to the machines is needed during provisioning: there are no logs to read yet. `-Monitor Provisioning` asks for no log account and starts unattended; in the whole flow set `credential.source` to `parameter` to avoid the prompt. The log account is only needed once the deployment starts. Details: [ztp.md](./ztp.md).

## Watch the OEM image or ISO route

**When:** the machines were installed from an OEM image or an ISO and register with Arc themselves. `scenario.os_install` is `iso`.

```powershell
Connect-AzAccount
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml
```

**What Sonar shows:** the **Provisioning (OS image)** mode, the same cards and a Steps box per machine with the node's own step groups: *OS image update*, *Bootstrap* and *Azure registration*, with step counters, live timers and the error text. It ends with **Ready for Validate**. Sonar reads the status on each machine (a node probe over WinRM or SSH), so unlike the ZTP route it needs access to the machines.

**What to do:** wait for every machine to reach Ready for Validate; if one fails, the failed step shows its text. Then continue with OS configuration if it is not done, and Validate.

**Access:** Reader on the resource group; WinRM (5985/5986) or SSH to each node from the Sonar workstation with an account in the node's local Administrators (the built-in `Administrator` works while machines register); an IP address or workgroup node must be in this workstation's `TrustedHosts` (Sonar checks and tells you, it never changes it).

## Watch OS configuration

**When:** after ZTP (or an ISO install) and before Validate, the toolkit's `Invoke-AzureLocalOsConfiguration.ps1` configures every node.

```powershell
Connect-AzAccount -Tenant <tenant-id>
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml
```

The event file is `os-configuration-events.jsonl` in the events folder: `deployment.events_directory` in the master file, else `%ProgramData%\AzureLocalToolkit\<cluster.name>\events`, the folder the toolkit run writes to by default. A run given `-ReportDirectory` writes it into that report directory instead unless the file sets `deployment.events_directory`; with a config file, or when the run was given `-EventLogPath`, set `osConfigEventsPath`. Start Sonar on the machine that runs the toolkit (or where that folder is shared).

**What Sonar shows:** the **OS configuration** mode: a card per machine (method ZTP or ISO, transport, the step it is on, converged, failed or retrying), the run in one sentence with the wipe list, and the machine's steps with the toolkit's text (*current -> desired*), retries, restarts, the guarded network change with its countdown, the domain join, and the versions. The `[osconfig]` lines are in the log pane (file `os-config-events`). The stages, the method and version display, what a stuck step looks like and what to do are in [Running Sonar, stage by stage](./stages.md#os-configuration).

**What to expect:** the plan fills every machine's steps first (read only, nothing changes), then the apply moves node by node, then the verification marks the steps *Verified* and the machine *Converged*. A run in Plan mode ends with *Plan finished: N changes pending. Nothing was changed.* and the tile stays grey.

**Access:** Reader on the resource group (Sonar reads the Arc machines' run commands, read-only, to show their state); the log account as in [Log access](./log-access.md#which-account-reads-which-node-local-first-then-the-domain-account): the local administrator until a node is domain-joined, then the domain account.

## Watch the pre-cluster verification

**When:** after OS configuration and before Validate, the toolkit's `Invoke-AzureLocalPreClusterVerification.ps1` (the pre-cluster verification gate) checks Azure, identity, the nodes, the network and storage, and writes `report.json`, `summary.md` and `precluster-verification-events.jsonl` into its report directory. The ARM run refuses Validate without a recent pass.

```powershell
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Monitor Verification
```

With the master file Sonar finds the event file by the toolkit's own rule: `deployment.pre_cluster_verification_report_directory`, else `arm-report\verification\live` next to `provisioning.simplified.evidence_path` (else next to `media_path`, else in the folder of the master file). With a config file set `verificationEventsPath` (the file, or the folder that holds it).

**What Sonar shows:** the **Verification** mode: the verdict banner (Running, Pass, Fail or Expired), the counts by status, the checks by category with each failing check's remedy, and a skipped check called out as blocking. The `[verify]` lines are in the log pane. [Details](./verification.md).

**Before the gate has run:** `-Mode Plan` writes `precluster-plan-events.jsonl` into the events folder and the Verification tile reads *Planned · 91 of 100 checks* (grey): which checks would run, no verdict. See [the Plan](./verification.md#the-plan-before-the-gate-has-run).

**What to expect:** the checks arrive as the gate finishes them; the banner turns green or red at `RunCompleted`. A pass older than its `expiresUtc` turns into *Pass expired*: run the gate again before Validate.

**Access:** read access to the gate's report directory. `-Monitor Verification` needs no Azure sign-in and reads no node.

## Watch Validate
**What Sonar does here.** When you start the ARM Validate the page switches to the **Validation** phase: Azure's validation step tree (`deploymentSettings`), each step with status, start, end, duration and error text, the running step with a live timer. The **Validate** tile says it starts after OS configuration has converged on every machine; that is information, not a gate.

```powershell
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Credential (Get-Credential)   # the deployment local admin
```

**The toolkit's run.** When the toolkit's `Invoke-AzureLocalArmDeployment.ps1` runs Validate, the tile and the Steps box also show its checks before the submit (failures first), its validation results and the elapsed time, and a hint for a known failure. See [Validate and Deploy from the toolkit](./arm-run.md).

**What to expect:** validation steps appear as Azure reports them (a few minutes after the deployment resource is created). A failed step shows its exception text expanded; select it to filter the logs to its time window.

**Access:** Reader on the resource group. For logs from the seed node during Validate, the deployment local admin (`localAdminUserName`), not the built-in `Administrator`, which deployment renames to `ASBuiltInAdmin`. Active Directory: the local administrator.

## Watch a deployment

```powershell
Connect-AzAccount
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Credential (Get-Credential)
```

**What Sonar shows:** the phase **Deployment** with the nested step tree (steps within steps) with status, times, durations and errors; the **live logs** from the seed node (the first node in the master file, or the node marked `seed: true`), with filters by level, text, file and step; the **Log access** window (which account and folders for each phase, opened from the top bar). If Azure lags behind the node (the step list says *Deploy not started* while the node is running), Sonar labels the step the node log shows. When the deployment succeeds the phase is **Done**.

**The toolkit's run.** When the toolkit deploys, the Deployment mode also lists its progress per cluster step with each step's duration, the elapsed time, and the known-failure hint when a step fails (for example step 0.41, the device-ID Arc name problem). See [Validate and Deploy from the toolkit](./arm-run.md).

**WinRM or SSH.** Logs are read from the seed node with `logs.transport`: `auto` (WinRM first, then SSH), `winrm` or `ssh`. SSH needs the Posh-SSH module on the workstation (`Install-Module Posh-SSH -Scope CurrentUser`), `sshd` on the node and a credential. WinRM needs port 5985/5986 and, for IP addresses or workgroup nodes, `TrustedHosts`. If neither works, Sonar still runs: the step tree and node status come from Azure, and the log pane says why the logs are unavailable.

**Access:** Reader on the resource group; the log account in the seed node's local Administrators; network path from the Sonar workstation to the seed node's management address on 5985/5986 (WinRM) or 22 (SSH).

## Follow an update

**When:** the cluster is deployed and a solution update is available or installing. The **Update** tile of the page is for this.

```powershell
Connect-AzAccount
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml
```

With the default `track: auto` (and `updateTrack: auto`) Sonar reads the update resources once the deployment is done and follows an update when Azure reports one. To follow it from the start, or when Azure has not reported it yet, use a config file with `track: update` (`ConvertTo-AzlSonarConfig -InfrastructureFile ./infrastructure.yml -OutFile ./config/clus01.json`, then `Set-AzlSonarConfig -Path ./config/clus01.json -Key track -Value update`). `updateTrack: off` never reads the update resources.

**What Sonar shows:** the **Update** mode with what Azure offers (name, version, package type, description, state in plain words and the next action, for example *Waiting for content* for an SBE update that must be side-loaded), the pre-update readiness checks that failed with their severity, the update run's steps (status, start and end, duration, error text, from `updateRuns`), the history of earlier runs, and the node log of the seed node as it is written. The tab is grey until an update has run and green only after a run finished; see [Update](./stages.md#update). To follow an update weeks after the deployment, with no deployment in the session, start Sonar with `-Monitor Update` ([Monitoring a monthly update](./stages.md#monitoring-a-monthly-update)). The tab *Update* of [Log access](./log-access.md) names the account (the deployment local admin, or on Active Directory the domain account you give Sonar) and the folders. A failed update can be resumed in the portal; Sonar only reports it.

**Access:** Reader on the resource group; for the node logs an account in the seed node's local Administrators.

## Follow the post-deployment run

**When:** you run the toolkit's `Invoke-AzureLocalPostDeployment.ps1` (phase 06: SDN, quorum, security groups, SSH, storage, VM images, network security groups, logical networks, verification, external storage, the SBE import plan) and want to see the mode, each step and the verdict, in a Plan or an Apply, with or without an Azure sign-in.

```powershell
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Monitor Deployment
```

The orchestrator writes `post-deployment-events.jsonl` into the events folder (`deployment.events_directory`, else `%ProgramData%\AzureLocalToolkit\<cluster.name>\events`), the same folder as `update-events.jsonl`. Sonar finds it there: there is no key for it. With no `Connect-AzAccount` in the session, `-Monitor Deployment` starts when that file already exists (start the run first, or start Sonar after the first event); otherwise it stops with *No Azure sign-in found* as before. Auto does not do this: it needs Azure for the deployment.

**What Sonar shows:** the **Post-deployment** mode: the run mode (**Plan** or **Apply**), each step with its task, result and skip reason, the verdict, the exit code and, in the log pane, one `[post-deployment]` line per event. A Plan is never an error: a finished Plan is a grey *Planned* tile, a Plan that found a problem is amber *Plan stopped*, and only an Apply that failed is red. The Azure live poll is shown as **not connected** (a grey note, never an error). Sonar reads no Azure resource, no node and no node log, so it asks for no log account and the machine cards stay *Unknown* (they come from Azure). [Details](./stages.md#post-deployment).

Sign in first and the same start shows both: the Azure poll as in [Follow an update](#follow-an-update) (for the deployment) and the events. The decision is made once, at start; to add Azure to a Sonar that started without it, start it again.

**Access:** read access to the event file's folder. Nothing else.

## Follow an update with no Azure sign-in

**When:** you run the toolkit's update scripts (`Get-AvailableSolutionUpdate.ps1`, `Start-AzureLocalSolutionUpdate.ps1`) and want to watch what they do, on a machine that has no Azure sign-in (no `Connect-AzAccount`, no Az PowerShell, or an account that cannot read the cluster).

```powershell
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Monitor Update
```

The Update monitor starts without a sign-in when the config names the toolkit's update event file: `updateEventsPath` (the master file always names it, in the events folder), or, with a config file that has no `updateEventsPath`, an `update-events.jsonl` that already sits in the folder of `armEventsPath`, `osConfigEventsPath` or `verificationEventsPath`. Auto, Deployment, Validate and the other Azure monitors still stop with *No Azure sign-in found*.

**What Sonar shows:** the **Update** mode built from the event file alone (the run's stages, its verdict, the next action, an `[update]` line per event), marked as read from the update events. The Azure live poll is shown as **not connected**: a grey note and a row *Azure live poll: Not connected* on the cluster card, never an error and never red. Sonar reads no Azure resource, no node and no node log, so it asks for no log account and the machine cards stay *Unknown* (they come from Azure). Until the toolkit has written its first line the tile reads *Waiting for the toolkit's update events*.

Sign in first (`Connect-AzAccount`) and the same start shows both: the Azure poll and the cluster's own update service as in [Follow an update](#follow-an-update), and the events when Azure reports no run. The decision is made once, at start; to add Azure to a Sonar that started without it, start it again.

**Access:** read access to the event file's folder. Nothing else.

## Find the deployment yourself (automatic discovery)

With no config file and no infrastructure file, Sonar finds the deployment in Azure by itself, as long as you are signed in:

```powershell
Connect-AzAccount
./Start-AzlSonar.ps1
```

Sonar reads (GET only) the Azure Local cluster resources and their deployment settings in the subscriptions your sign-in can list. A deployment that is running now wins (the newest, when several are). It also works when nobody used the toolkit scripts: a Validate or Deploy started by hand with Azure CLI, the portal or an ARM template is the same to Sonar, because the steps, errors and timings come from Azure's deployment settings. The cluster, the resource group and the machines come from Azure, and the toolkit's event files are read from the toolkit's default events folder, so a toolkit run adds its own checks there.

- **Overrides.** A config file (`-ConfigPath`, `-InfrastructureFile`) always wins over discovery. `-Cluster <name>` follows that cluster and does not ask. `-ResourceGroup` and `-SubscriptionId` narrow the search. `-NoDiscover` turns discovery off (with no config Sonar then prints the ways to configure it). `-Discover` is the same as the default, for clarity.
- **Several clusters.** The one deploying right now wins. If none is, Sonar lists them and asks you to pick one by number (in a non-interactive session it stops and lists them: use `-Cluster`).
- **Node addresses.** Sonar uses the IPv4 address Azure reports for a machine (on the cluster's reported nodes, else on its Arc machine), skipping loopback and link-local addresses; with none it uses the host name. `-NodeAddress node01=192.0.2.11` (`name=address`) overrides either. Unverified against a live run: the places Azure carries the address are taken from the API reference.
- **Node logs.** No account is asked for: the log reader uses `-Credential` when you give it, else the current Windows identity. If the address does not work, the node log pane says so and everything Azure reports still shows.
- **Nodes only (no cluster resource yet).** When Azure has no cluster resource, Sonar lists the Arc machines (GET only) and treats them as the nodes: without `-ResourceGroup`, the Arc machines that report an Azure Local operating system, grouped by resource group; with `-ResourceGroup <name>` (and optionally `-SubscriptionId`), every Arc machine of that group. `-NodeAddress` names narrow the choice to the group that holds them. Azure has no cluster name yet, so the cluster name is `-Cluster <name>` when you give it, else the resource group name. The Provisioning, OS configuration and Verification views work from the nodes and the event files; Validate and Deploy appear once the cluster resource exists (start Sonar again then, or leave it running if you gave `-Cluster` with the real name).
- **Event files with no file named.** ZTP, pre-cluster verification and the toolkit's feeds (OS configuration, ARM, update) are looked for by file name, in the ZTP data folder (`%ProgramData%\AzureLocalZtp`: `<site>\evidence\ztp-events.jsonl`, `<site>\arm-report\verification\live\precluster-verification-events.jsonl`), the toolkit's folder (`%ProgramData%\AzureLocalToolkit`: `<cluster>\events\...`) and the current folder, one level down; the newest file wins. `-EventsPath <folder or file>[,...]` (or the `AZLSONAR_EVENTS_PATH` environment variable, separated like `PATH`) replaces those places. A ZTP file is followed only when it exists (its site folder is not known to Azure); the verification file is followed at its place beside the ZTP evidence folder when the ZTP file is found. The toolkit feeds keep their default path when no file exists yet, so a later run is picked up.
- **Not found yet.** With no cluster resource and no Arc machine there is nothing in Azure to find: Arc-register the machines, then start Sonar again (or use `-ResourceGroup`).
- **Evidence.** Built from the ARM reference and tested with mocked answers; not yet verified against a live hand-run deployment (plan items S-21 and S-22).

## Look at a deployed cluster

**When:** the cluster is deployed and you want to see its state without touching it.

```powershell
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml
```

**What Sonar shows:** the **Deployment** mode in its *Done* state, with a card per machine that keeps its Azure Arc status (*N of M machines are connected to Azure Arc* in the headline). There is no separate Health mode: Sonar runs no health checks, and every machine card shows its Arc status in every mode.

**Access:** Reader on the resource group.

## Follow add node or repair

Azure has no resource that lists the steps of an Add-Server or Repair-Server, so Sonar follows these by the node log and the Arc machines. Use a config file and set the track, then start Sonar before you run the command on the cluster:

```powershell
Set-AzlSonarConfig -Path ./config/clus01.json -Key track -Value add-node      # or: repair
./Start-AzlSonar.ps1 -ConfigPath ./config/clus01.json -Credential (Get-Credential)
```

**What Sonar shows:** the **Add node** or **Repair** mode (a tile of its own, shown when the run is one of them) with the Arc status on each machine card, the live logs from the seed node, and the *Add node* or *Repair* tab of [Log access](./log-access.md) with the account, folders and the commands to check progress. **Access:** Reader on the resource group; the account the tab names in the seed node's local Administrators.

## Learn the page without a deployment (demo and replay)

```powershell
./Start-AzlSonar.ps1 -Replay ./tests/fixtures/recording-sample.jsonl -Port 8642     # no Azure, no node
```

Open `http://localhost:8642/?demo=1` (a running deployment), `?demo=1&route=simplified` (a ZTP run of three machines), `?demo=1&route=oem` (the OEM image route) or `?demo=1&replay=1` (the replay controls with a built-in recording). The demo uses built-in sample data and example names, and makes no API calls except for the Help box and Log access text.

## Read-only audit and recording of an existing cluster

**When:** you want to look at a cluster that is already deployed (its steps, Arc machines, an update in progress) without any risk, and keep a record.

```powershell
Connect-AzAccount
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Record ./recordings/clus01.jsonl
```

Add `track` to a config file (`update`, `add-node` or `repair`) to follow that operation after deployment; `auto` follows an update when Azure reports one. Without log access (cancel the credential prompt) Sonar shows what Azure reports. Every Azure call is a GET and nothing is written to the nodes. The recording is the only file Sonar writes, and it only appends.

**Access:** Reader on the resource group. Nothing else if you skip the logs.

## Run from a pipeline or an unattended session

```powershell
Connect-AzAccount -ServicePrincipal -Tenant $tenantId -ApplicationId $appId -FederatedToken $token   # an identity with Reader; a certificate in Key Vault (-CertificateThumbprint) is the second choice
./Start-AzlSonar.ps1 -InfrastructureFile $infra -Credential $logCredential -NoBrowser -Port 8642 -Record ./recordings/run.jsonl
```

- `-NoBrowser` stops it opening a browser; `-Credential` avoids the prompt (without it, `credential.source: prompt` waits for input); `-Record` keeps the run as the output you collect.
- Sonar runs until it is stopped (Ctrl+C or the job being stopped). Run it as a background job or a separate step and stop it when the pipeline step ends.
- The page answers `localhost` only, and only with the access token. `-NoBrowser` still prints the URL with the token (`http://localhost:8642/?t=<token>`; read it from the step's output, it is new at every start). To look at it from another machine, use an SSH tunnel or a remote desktop session; there is no setting to open it up.
- For a script or an agent that calls the [API](./api.md), add `-TokenFile ./sonar.token`: Sonar writes the token there (readable by the current user only, removed at stop) and the launch output shows the path instead of the URL with the token. `Invoke-AzlSonarApi -TokenFile ./sonar.token` then does the handshake ([Using the API from automation](./api.md#using-the-api-from-automation)).
- Give the log credential from the pipeline's secret store, never from the infrastructure file or the config file (the file only holds `keyvault://` references; secrets in the config are refused). `credential.source: keyvault` reads the secret names you give from Key Vault (needs Az.KeyVault).

**Access:** a service principal or managed identity with Reader on the resource group, a network path to the seed node if you want logs, and the log account from the secret store.

## Security

### What protects the page

- **Loopback only.** Sonar listens on `localhost` and `127.0.0.1` only, answers requests from this machine only, and accepts only `GET`.
- **An access token, on by default.** Sonar keeps one random token (32 hex characters) per user (the stable address, below); with `-NoStableAddress` it makes a new one at every start. The URL it prints and opens, `http://localhost:<port>/?t=<token>`, carries it once; Sonar answers with a cookie (`sonar_t`, `HttpOnly`, `SameSite=Strict`) and redirects to the same address without the token, so it stays out of the address bar and the history. Every other request, the page and every `/api` route included, needs that cookie and gets 401 without it. The token is new at every start, is never logged, recorded, exported or shown (it is masked like a password), and is compared in constant time.
- **Host and Origin checks.** A request must name `localhost`, `127.0.0.1` or `[::1]` with Sonar's port in its `Host` header (anything else gets 400), and an `Origin` header, when there is one, must be Sonar's own (anything else gets 403). That defeats DNS rebinding, where a web page on the internet gets your browser to talk to a name that points at your own machine.
- **Browser hardening.** Every response carries `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`, `X-Frame-Options: DENY` and a `Content-Security-Policy` that allows only Sonar's own files (no inline script or style). The page writes data into the DOM as text, and follows a link from the back end only when it is `https` on `azurelocal.cloud`, `learn.microsoft.com` or `github.com`. Only a fixed list of files is served.
- **Limits.** At most 4 live streams at once (`maxEventStreams`, 429 beyond it), one `/api/logs` answer is capped at 2000 lines and about 2 MB, and `since` must be a whole number.

### What an operator should know

- **A stable address, by default.** Sonar keeps one access token per user in a file only that user can read (Windows `%LOCALAPPDATA%\AzlSonar\access.token`, Linux `~/.local/state/azlsonar/access.token`; `AZLSONAR_STATE_DIR` moves the folder), uses it at every start and keeps the browser's sign-in for a year. Sonar prints and tells everyone the same address, `http://localhost:8642/` (use `-Port` for another, fixed port). The browser Sonar opens is signed in; for another browser or account, the token in that file is the key (`?t=`). Another account on the machine has no token and no cookie, so it still gets 401. `-NewToken` makes a new token (every browser signs in again). On a shared machine use `-NoStableAddress` (or `stableAddress: false`): a new token at every start, as before.

- **Loopback is not a security boundary on a shared host.** On a jump host every signed-in account (and every program they run) can reach `localhost`. The access token is what keeps another account out: do not paste the printed URL into a shared chat, a ticket or a screen share, and do not leave Sonar running unattended. If you start Sonar with `-NoAccessToken` (or `accessToken: false`), any local account can read the page: use that on a single-user machine only.
- **The page shows addresses.** Details lists the nodes' management addresses, the resource group and the first 8 characters of the subscription, and the logs hold whatever the nodes log (secrets are masked, not guaranteed absent). Treat the page and the export like the deployment itself.
- **Remote access** is an SSH tunnel or a remote desktop session, never a changed binding. Open the printed URL on the machine where Sonar runs (or through the tunnel, with the same `?t=` URL).

## A status page for a phone

**When:** you are away from the workstation and want the phases, the steps and the errors of a run on a phone, or to send them to someone who has no access.

```powershell
# 1. record the run (or use a recording you already have)
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Record ./recordings/clus01.jsonl -Publishable
# 2. one self-contained page from the recording
./scripts/Export-SonarBundle.ps1 -Recording ./recordings/clus01.jsonl -OutDirectory ./status
```

`Export-SonarBundle.ps1` takes `-Recording` (a `.jsonl` or `.jsonl.gz`, also one still being written by `-Record`; first, required), `-OutDirectory` (second, required; where `<name>-timeline.json` and `<name>-report.html` go), `-Name` (the file-name prefix; default the recording's name) and `-MaxLogLines` (how many warning and error log lines the bundle keeps, 0 to 100000; default 300). It reads only the recording: no Azure sign-in, no node. It needs PowerShell 7.4 or later. A recording made without `-Publishable` still holds the cluster's identifiers, and so does the bundle: run `scripts/Protect-Recording.ps1` first when you will share it.

`./status/<name>-report.html` is one file: no script, no link, no external resource, so it opens from a mail attachment, a chat or a file share. It starts with *at a glance* numbers (phases, steps, steps with errors, failed), then the phases, the validation, deployment and update steps and the errors, and the warning and error log lines. On a narrow screen the tables scroll sideways inside their box and the padding shrinks. A recording made with `-Publishable` (or rewritten with `scripts/Protect-Recording.ps1`) has every identifier replaced by a pseudonym and is checked before it is kept, so the page holds no secrets and no identifiers and is safe to publish; a normal recording keeps the identifiers. This is a snapshot of a run, not a live view: make the page again for a newer one. A live view from a phone needs the [remote service](./remote-service.md), which is a roadmap item.

## Record and share a session

```powershell
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Record ./recordings/clus01.jsonl
./Start-AzlSonar.ps1 -Replay ./recordings/clus01.jsonl -Speed 240 -StartAt deployment       # no Azure, no node access

# A copy that can be shared: every identifier replaced by a stable pseudonym, then checked.
./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Record ./recordings/clus01.shareable.jsonl -Publishable
```

A normal recording keeps identifiers (GUIDs, IP addresses, host and cluster names) but masks secrets. Use `-Publishable` (a new file) to share it; the finished file is verified, and a failed check renames it `.NOT-PUBLISHABLE`. A replay needs no sign-in. Details: [README, Record and replay](https://github.com/AzureLocal/azurelocal-sonar#record-and-replay) and [Publishable recordings](./reference/publishable-recordings.md).

**Access:** the same as the live run; none for a replay.

## Restart Sonar mid-run

Stopping Sonar changes nothing in Azure or on the machines. Start it again with the same command.

- **Kept:** a recording is appended to, with a new `session` header, so the replay shows both parts. Everything else is read again: the step tree, the machines and the phase come from Azure at the first poll, and the ZTP event file is read from its start, so the ZTP lines and steps reappear in full.
- **Not kept:** the browser page notices the restart by the instance id and reloads itself; the log pane starts again from the files on the seed node that are still active, and the log account is asked again (use `-Credential` to avoid that).
- **When to restart:** after the master file or the config file changes the node set, the route or the identity model (see [Configuration](./config.md#what-happens-to-a-running-sonar)); when the log account changed (for example after deployment renames `Administrator`).

## When the port is taken

Sonar listens on `http://localhost:<port>/` (default 8642). When another process holds the port, or holds the registration of that URL (a URL reservation, or another program that listens on it), Windows refuses the listener and Sonar does not just fail. It says:

- the port that is not available and the system's own reason;
- what holds it, where Windows reports it: the URL reservation (`netsh http show urlacl url=http://localhost:<port>/`, with the user it is reserved for) and the process that listens on the port (name and process ID). When nothing can be identified it says so and names the two commands to check (`netsh http show urlacl` and `netstat -ano`);
- the next free port above it, tried within the valid range (up to 65535, at most 50 ports on).

What happens next depends on the session:

| Session | What Sonar does |
| --- | --- |
| Interactive | Asks `Use the next free port, <n>, instead? [Y/n]`. Yes (or Enter) starts on that port and prints its address; no stops. |
| `-AutoPort` | Takes the next free port by itself and warns which one. |
| Non-interactive (a pipeline, a scheduled task) without `-AutoPort` | Stops with the message and the port to give as `-Port <n>`. |
| `-Port <n>` | Always the port you name; if that one is taken the same message appears. |

The page address, the token file and the stable address all use the port Sonar really took: read the address it prints. The stable-address sign-in is per port, so a browser needs the token file once for a new port. Sonar only reads the reservation and the TCP table; it never changes either.
