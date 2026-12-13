#Requires -Version 7.0
<#
.SYNOPSIS
    Starts AzL Sonar: a real-time, read-only monitor for an Azure Local deployment, in your browser. Can record the run
    and replay it later.
.DESCRIPTION
    Imports the AzlSonar module, builds the configuration (from the master infrastructure.yml with -InfrastructureFile, or from
    a config file with -ConfigPath; with neither it prints the ways to configure Sonar and offers the guided setup), checks the Az PowerShell sign-in (run Connect-AzAccount first),
    resolves the account that reads the seed node's logs, starts the local back end on http://localhost:<Port>/ and
    opens the browser. Runs until Ctrl+C. Sonar only reads: it never changes Azure or the nodes.
    With -Record it also appends everything the page is sent (state, step tree, log lines, all masked) to a local JSON
    Lines recording. With -Replay it plays a recording through the same page instead: no Azure sign-in, no node access.
.PARAMETER InfrastructureFile
    Path to the master infrastructure.yml (schema 5, azurelocal-toolkit). Sonar builds its configuration from it in memory:
    cluster, subscription, resource group, route, identity model, the nodes and their management addresses, and the ZTP event
    file. The file is checked every 60 seconds; when its node set changes Sonar logs a notice to restart it. The log account
    still comes from -Credential or a prompt: the file only holds keyvault:// references and Sonar never reads them.
.PARAMETER ConfigPath
    Path to the cluster's Sonar config file (the older option; see examples/sonar.config.commented.jsonc).
.PARAMETER PollSeconds
    Seconds between Azure polls (5 to 3600). Overrides pollSeconds in the config; the default is 20.
.PARAMETER Monitor
    Which stage to watch. Auto (the default) follows the whole flow: Discovery, Provisioning, OS configuration, Verification,
    Validate, Deployment, Update. One of Discovery, Provisioning, OsConfiguration, Verification, Validate, Deployment, Update,
    AddNode or Repair runs that monitor on its own: only its tile and section show, only the sources it needs are read (Discovery
    reads the discovery files and needs no Azure sign-in; Verification reads the pre-cluster verification gate's event file and
    needs no Azure sign-in either; OsConfiguration does not read the node logs; Validate, Deployment, Update, AddNode and
    Repair read their Azure resources and the seed node's log; Update with the toolkit's update event file named (updateEventsPath) also starts with no Azure
    sign-in and then shows the events only, with the Azure live poll marked not connected), the page title names it, and Log access lists only its phases.
    Overrides monitor in the config.
.PARAMETER Replay
    Path to a recording (.jsonl or .jsonl.gz) to play instead of watching a live deployment.
.PARAMETER Port
    Local port for the web view. Default 8642.
.PARAMETER AutoPort
    When the port's URL registration is held by another process, take the next free port by itself. Without it Sonar says what
    holds the port (the URL reservation from netsh http show urlacl and the owning process, where Windows reports them) and, in an
    interactive session, asks whether to use the next free port; in a non-interactive session it stops and names the port to give
    as -Port.
.PARAMETER NoAccessToken
    Turns the per-start access token off (also: accessToken: false in the config). The page then answers any account on this
    machine. For a single-user machine only. By default Sonar prints and opens a URL that carries a one-time token.
.PARAMETER TokenFile
    Write the per-start access token, and only the token, to this file so automation (a script, a pipeline step, an agent) can read it
    without scraping the launch output. The file is created readable by the current user only (Windows: an access control list with
    the current user and no inherited entries; Linux: mode 600) and is removed when Sonar stops. The launch output then shows the
    path and not the token; the browser still opens with it. An existing file that is not a Sonar token file is refused unless
    -Force. Overrides tokenFile in the config. Needs the access token, so not with -NoAccessToken.
.PARAMETER Force
    With -TokenFile (or tokenFile): replace an existing file that is not a Sonar token file.
.PARAMETER StableAddress
    On by default: one access token per user in a private file (Windows: %LOCALAPPDATA%\AzlSonar\access.token, readable by the
    current user only) and the browser's sign-in for a year, so the address is always http://localhost:<Port>/ and survives a
    restart. Another account on the machine still has no token. Give the switch to override stableAddress: false in the config.
.PARAMETER NoStableAddress
    Turn the stable address off (also stableAddress: false in the config): a new token at every start and a URL that carries it.
    For a shared machine.
.PARAMETER NewToken
    Make a new stable token now. The old one stops working and every browser signs in again.
.PARAMETER Discover
    Find the Azure Local deployment in the signed-in Azure account (read-only) and follow it. This happens by itself when there is
    no config file and an Azure sign-in, so the switch is only for clarity. Works for a deployment started by hand with Azure CLI
    or the portal, and for one the toolkit scripts started. The cluster, resource group and nodes come from Azure; the toolkit's
    event files are read from the toolkit's default events folder. Several clusters: the one deploying right now wins; if none is,
    Sonar lists them and asks you to pick (or stops in a non-interactive session). Not with -ConfigPath or -InfrastructureFile.
.PARAMETER NoDiscover
    Never discover by itself: with no config, print the ways to configure Sonar instead.
.PARAMETER Cluster
    Discovery: follow this cluster (by name) and do not ask which. Not with -ConfigPath or -InfrastructureFile (a config file wins).
.PARAMETER ResourceGroup
    Discovery: look in this resource group. When no cluster resource exists yet, the Arc machines of the group are the nodes
    (found from the nodes alone; read-only). Without it and without a cluster resource, Arc machines that report an Azure Local
    operating system are found in each subscription and grouped by resource group.
.PARAMETER SubscriptionId
    Discovery: look in this subscription only (default: every subscription the Az context lists).
.PARAMETER EventsPath
    Discovery: folders (or event files) to look in for the ZTP event file (ztp-events.jsonl), the pre-cluster verification file and
    the toolkit's event files. Overrides the default places and the AZLSONAR_EVENTS_PATH environment variable. By default Sonar
    looks in the ZTP data folder (ProgramData\AzureLocalZtp), the toolkit's folder (ProgramData\AzureLocalToolkit) and the current
    folder, and follows the newest file it finds.
.PARAMETER NodeAddress
    Discovery: name=address pairs that override the address Azure reports for a node, for example -NodeAddress node01=192.0.2.11.
    Without it a node's address is the IPv4 address Azure reports for it, else its host name.
.PARAMETER NoBrowser
    Do not open the browser.
.PARAMETER Credential
    Account that reads the deployment logs on the seed node. Overrides credential.source in the config.
.PARAMETER UpdateCredential
    The deployment account (a domain user) that reads the cluster's own update service on one node, read-only. It is not the
    account that reads the logs. Overrides updateAccount.source in the config. Without it and without updateAccount, Sonar shows
    only what Azure reports for updates and the Update tab says that node-side reading is off.
.PARAMETER Record
    Append the run to this recording file (JSON Lines; created if missing, appended to after a restart). Overrides
    recordPath in the config.
.PARAMETER Publishable
    With -Record: also replace every identifier (GUIDs, IP and MAC addresses, host and domain names, subscription,
    resource group, cluster and node names, user names) with stable pseudonyms, so the recording can be shared. Needs a
    new file. The finished file is verified with the identifier detectors; a failed check renames it .NOT-PUBLISHABLE.
.PARAMETER ExtraTerm
    With -Publishable: extra strings that must never appear (for example a company or site name).
.PARAMETER Speed
    Replay: starting speed, recorded seconds per real second (1, 30, 60, 240 are on the page). Default 60.
.PARAMETER StartAt
    Replay: where to start. An offset from the start of the recording (1:42:10, 90m, 1h30m), a UTC time inside the
    recording, or a phase (arc-registration, validation, deployment).
.PARAMETER Autoplay
    Replay: start playing at once instead of paused.
.EXAMPLE
    Connect-AzAccount
    ./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml
.EXAMPLE
    ./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Monitor OsConfiguration
.EXAMPLE
    ./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -Monitor Verification
.EXAMPLE
    ./Start-AzlSonar.ps1 -InfrastructureFile ./infrastructure.yml -NoBrowser -TokenFile ./sonar.token
.EXAMPLE
    Connect-AzAccount
    ./Start-AzlSonar.ps1
    # No config and signed in: Sonar finds the deployment in Azure itself.
.EXAMPLE
    ./Start-AzlSonar.ps1 -Cluster clus01 -NodeAddress node01=192.0.2.11
.EXAMPLE
    ./Start-AzlSonar.ps1 -ConfigPath ./config/my-cluster.json
.EXAMPLE
    ./Start-AzlSonar.ps1 -ConfigPath ./config/my-cluster.json -Record ./recordings/my-cluster.jsonl
.EXAMPLE
    ./Start-AzlSonar.ps1 -ConfigPath ./config/my-cluster.json -Record ./recordings/my-cluster.shareable.jsonl -Publishable
.EXAMPLE
    ./Start-AzlSonar.ps1 -Replay ./recordings/my-cluster.jsonl -Speed 240 -StartAt deployment
.EXAMPLE
    ./Start-AzlSonar.ps1 -ConfigPath ./config/my-cluster.json -Port 9000 -Credential (Get-Credential)
#>

[CmdletBinding(DefaultParameterSetName = 'Live')]
param(
    [Parameter(ParameterSetName = 'Live')]
    [string]$InfrastructureFile,

    [Parameter(ParameterSetName = 'Live')]
    [string]$ConfigPath,

    [Parameter(ParameterSetName = 'Live')]
    [ValidateRange(5, 3600)]
    [int]$PollSeconds,

    [Parameter(Mandatory, ParameterSetName = 'Replay')]
    [string]$Replay,

    [ValidateRange(1, 65535)]
    [int]$Port = 8642,

    [switch]$AutoPort,

    [switch]$NoBrowser,

    [switch]$NoAccessToken,

    [string]$TokenFile,

    [switch]$Force,

    [switch]$StableAddress,

    [switch]$NoStableAddress,

    [switch]$NewToken,

    [Parameter(ParameterSetName = 'Live')]
    [switch]$Discover,

    [Parameter(ParameterSetName = 'Live')]
    [switch]$NoDiscover,

    [Parameter(ParameterSetName = 'Live')]
    [string]$Cluster,

    [Parameter(ParameterSetName = 'Live')]
    [string]$ResourceGroup,

    [Parameter(ParameterSetName = 'Live')]
    [string]$SubscriptionId,

    [Parameter(ParameterSetName = 'Live')]
    [string[]]$EventsPath,

    [Parameter(ParameterSetName = 'Live')]
    [string[]]$NodeAddress,

    [Parameter(ParameterSetName = 'Live')]
    [ValidateSet('Auto', 'Discovery', 'Provisioning', 'OsConfiguration', 'Verification', 'Validate', 'Deployment', 'Update', 'AddNode', 'Repair')]
    [string]$Monitor,

    [Parameter(ParameterSetName = 'Live')]
    [pscredential]$Credential,

    [Parameter(ParameterSetName = 'Live')]
    [pscredential]$UpdateCredential,

    [Parameter(ParameterSetName = 'Live')]
    [string]$Record,

    [Parameter(ParameterSetName = 'Live')]
    [switch]$Publishable,

    [Parameter(ParameterSetName = 'Live')]
    [string[]]$ExtraTerm,

    [Parameter(ParameterSetName = 'Replay')]
    [ValidateRange(0.1, 3600)]
    [double]$Speed = 60,

    [Parameter(ParameterSetName = 'Replay')]
    [string]$StartAt,

    [Parameter(ParameterSetName = 'Replay')]
    [switch]$Autoplay
)

# PowerShell 7.4 or newer (the #Requires line above is the fleet minimum, 7.0): one clear line, then stop.
if ($PSVersionTable.PSVersion -lt [version]'7.4') {
    [Console]::Error.WriteLine("AzL Sonar needs PowerShell 7.4 or newer; this is $($PSVersionTable.PSVersion). Install PowerShell 7 (winget install Microsoft.PowerShell) and start it with pwsh.")
    exit 1
}

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'src/AzlSonar/AzlSonar.psd1') -Force

$serverParameters = @{
    Port      = $Port
    NoBrowser = $NoBrowser
}
if ($AutoPort) { $serverParameters.AutoPort = $true }
if ($NoAccessToken) { $serverParameters.NoAccessToken = $true }
if ($PSBoundParameters.ContainsKey('TokenFile')) { $serverParameters.TokenFile = $TokenFile }
if ($Force) { $serverParameters.Force = $true }
if ($StableAddress) { $serverParameters.StableAddress = $true }
if ($NoStableAddress) { $serverParameters.NoStableAddress = $true }
if ($NewToken) { $serverParameters.NewToken = $true }
if ($PSCmdlet.ParameterSetName -eq 'Replay') {
    $serverParameters.Replay = $Replay
    $serverParameters.Speed = $Speed
    $serverParameters.Autoplay = $Autoplay
    if ($PSBoundParameters.ContainsKey('StartAt')) { $serverParameters.StartAt = $StartAt }
}
else {
    if ($ConfigPath -and $InfrastructureFile) { throw 'Give -InfrastructureFile or -ConfigPath, not both.' }
    if ($Discover -or $Cluster -or $ResourceGroup) {
        if ($ConfigPath -or $InfrastructureFile) { throw '-Discover and -Cluster find the deployment themselves: do not give -ConfigPath or -InfrastructureFile (a config file always wins).' }
        if ($Discover -and $NoDiscover) { throw 'Give -Discover or -NoDiscover, not both.' }
        $serverParameters.Discover = $true
    }
    elseif (-not $ConfigPath -and -not $InfrastructureFile) {
        # No arguments: use a config in the usual place; else, signed in to Azure, find the deployment there; else explain the ways.
        $found = & (Get-Module -Name AzlSonar) { Find-AzlSonarDefaultConfig }
        if ($found) { $ConfigPath = $found; Write-Information -MessageData "No -ConfigPath or -InfrastructureFile given: using $found." -InformationAction Continue }
        elseif (-not $NoDiscover -and (& (Get-Module -Name AzlSonar) { Test-AzlSonarAzSignedIn })) {
            Write-Information -MessageData 'No config found and you are signed in to Azure: looking for the deployment in Azure (read-only). Use -NoDiscover to stop this.' -InformationAction Continue
            $serverParameters.Discover = $true
        }
        else {
            $ConfigPath = & (Get-Module -Name AzlSonar) { Invoke-AzlSonarNoConfigGuide }
            if (-not $ConfigPath) { return }
        }
    }
    if ($ConfigPath) { $serverParameters.ConfigPath = $ConfigPath }
    if ($InfrastructureFile) { $serverParameters.InfrastructureFile = $InfrastructureFile }
    if ($NoDiscover) { $serverParameters.NoDiscover = $true }
    if ($PSBoundParameters.ContainsKey('Cluster')) { $serverParameters.Cluster = $Cluster }
    foreach ($name in 'ResourceGroup', 'SubscriptionId', 'EventsPath') { if ($PSBoundParameters.ContainsKey($name)) { $serverParameters[$name] = (Get-Variable -Name $name -ValueOnly) } }
    if ($PSBoundParameters.ContainsKey('NodeAddress')) { $serverParameters.NodeAddress = $NodeAddress }
    if ($PSBoundParameters.ContainsKey('PollSeconds')) { $serverParameters.PollSeconds = $PollSeconds }
    if ($PSBoundParameters.ContainsKey('Monitor')) { $serverParameters.Monitor = $Monitor }
    if ($PSBoundParameters.ContainsKey('Credential')) { $serverParameters.Credential = $Credential }
    if ($PSBoundParameters.ContainsKey('UpdateCredential')) { $serverParameters.UpdateCredential = $UpdateCredential }
    if ($PSBoundParameters.ContainsKey('Record')) { $serverParameters.Record = $Record }
    if ($Publishable) { $serverParameters.Publishable = $true }
    if ($PSBoundParameters.ContainsKey('ExtraTerm')) { $serverParameters.ExtraTerm = $ExtraTerm }
}

Start-AzlSonarServer @serverParameters
