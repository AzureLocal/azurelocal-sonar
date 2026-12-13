Set-StrictMode -Version Latest

# Standalone monitors (Start-AzlSonar.ps1 -Monitor, or the monitor key of the config): Sonar can watch the whole flow (Auto)
# or just one stage of it. A single monitor shows only its own tile and section, reads only the sources it needs and lists
# only the log access it needs. Health is not a monitor: every machine card shows its Azure Arc status in every mode.

$script:AzlSonarMonitors = [ordered]@{
    Auto            = 'Auto'
    Discovery       = 'Discovery'
    Provisioning    = 'Provisioning'
    OsConfiguration = 'OsConfiguration'
    Verification    = 'Verification'
    Validate        = 'Validate'
    Deployment      = 'Deployment'
    Update          = 'Update'
    AddNode         = 'AddNode'
    Repair          = 'Repair'
}

function Get-AzlSonarMonitorNameList {
    <#
    .SYNOPSIS
        The values -Monitor and the monitor key accept.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    return [string[]]@($script:AzlSonarMonitors.Keys)
}

function Get-AzlSonarMonitorName {
    <#
    .SYNOPSIS
        The canonical monitor name for a value typed in any case (os-configuration, add-node and the like are accepted), or '' when it is none.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return 'Auto' }
    $key = $Value.Trim().ToLowerInvariant() -replace '[^a-z]', ''
    foreach ($name in $script:AzlSonarMonitors.Keys) { if ($name.ToLowerInvariant() -eq $key) { return $name } }
    return ''
}

function Get-AzlSonarMonitorPlan {
    <#
    .SYNOPSIS
        What a monitor needs: which sources are read and which log access is listed.
    .DESCRIPTION
        { monitor, standalone, azure (poll the Azure resources), ztpEvents, osConfigEvents, nodeProbe (OEM image route
        probes), tailer (the seed node's log), updateEvents (the toolkit's update-events.jsonl; Auto and Update only), armEvents (the toolkit's ARM Validate and Deploy event file; Validate and Deployment only), postDeploymentEvents (the toolkit's post-deployment-events.jsonl of phase 06; Auto and Deployment only), verificationEvents (the pre-cluster verification gate's event file; Auto and Verification only), cluster (the cluster resource, for the cluster card of Validate, Deployment, Update, AddNode and Repair), discovery (the discovery files), phases (the log access phases listed) }.
        Auto is today's behaviour: everything. Discovery reads the discovery files only (no Azure sign-in, no node). Provisioning
        reads Azure and the ZTP event file. OsConfiguration reads the OS configuration event file (and the Arc run commands in
        Azure) but not the node logs. Verification reads the gate's event file only (no Azure sign-in, no node, no log tailer). Validate, Deployment, Update, AddNode and Repair read the Azure resources of their
        operation and the seed node's log. With -AzureOffline the Update monitor reads the toolkit's update event file only (no Azure,
        no node, no log tailer, no log access listed): it is what Sonar runs when nobody is signed in to Azure and the update events
        are there to follow. The same goes for the Deployment monitor with the toolkit's post-deployment-events.jsonl (Test-AzlSonarOfflinePostDeployment).
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [AllowNull()][AllowEmptyString()][string]$Monitor = 'Auto',

        [switch]$AzureOffline
    )

    $name = Get-AzlSonarMonitorName -Value $Monitor
    if (-not $name) { $name = 'Auto' }
    $plan = [ordered]@{ monitor = $name; standalone = ($name -ne 'Auto'); azure = $true; ztpEvents = $true; osConfigEvents = $true; nodeProbe = $true; tailer = $true; discovery = $true; armEvents = $true; verificationEvents = $true; updateEvents = $true; postDeploymentEvents = $true; cluster = $true
        phases = @('provisioning', 'arc-registration', 'validation', 'deployment', 'post-deployment', 'update', 'add-node', 'repair') }
    # The toolkit's solution update event file is read by Auto and Update only.
    if ($name -notin 'Auto', 'Update') { $plan.updateEvents = $false }
    # The toolkit's post-deployment event file (phase 06) is read by Auto and Deployment only.
    if ($name -notin 'Auto', 'Deployment') { $plan.postDeploymentEvents = $false }
    switch ($name) {
        'Discovery' { $plan.verificationEvents = $false; $plan.azure = $false; $plan.cluster = $false; $plan.armEvents = $false; $plan.ztpEvents = $false; $plan.osConfigEvents = $false; $plan.nodeProbe = $false; $plan.tailer = $false; $plan.phases = @() }
        'Provisioning' { $plan.verificationEvents = $false; $plan.cluster = $false; $plan.armEvents = $false; $plan.osConfigEvents = $false; $plan.discovery = $false; $plan.tailer = $false; $plan.phases = @('provisioning', 'arc-registration') }
        'OsConfiguration' { $plan.verificationEvents = $false; $plan.cluster = $false; $plan.armEvents = $false; $plan.ztpEvents = $false; $plan.nodeProbe = $false; $plan.discovery = $false; $plan.tailer = $false; $plan.phases = @('provisioning') }
        'Verification' { $plan.azure = $false; $plan.cluster = $false; $plan.armEvents = $false; $plan.ztpEvents = $false; $plan.osConfigEvents = $false; $plan.nodeProbe = $false; $plan.discovery = $false; $plan.tailer = $false; $plan.phases = @() }
        'Validate' { $plan.verificationEvents = $false; $plan.ztpEvents = $false; $plan.osConfigEvents = $false; $plan.nodeProbe = $false; $plan.discovery = $false; $plan.phases = @('validation') }
        'Deployment' { $plan.verificationEvents = $false; $plan.ztpEvents = $false; $plan.osConfigEvents = $false; $plan.nodeProbe = $false; $plan.discovery = $false; $plan.phases = @('deployment', 'post-deployment') }
        'Update' { $plan.verificationEvents = $false; $plan.armEvents = $false; $plan.ztpEvents = $false; $plan.osConfigEvents = $false; $plan.nodeProbe = $false; $plan.discovery = $false; $plan.phases = @('update') }
        'AddNode' { $plan.verificationEvents = $false; $plan.armEvents = $false; $plan.ztpEvents = $false; $plan.osConfigEvents = $false; $plan.nodeProbe = $false; $plan.discovery = $false; $plan.phases = @('add-node') }
        'Repair' { $plan.verificationEvents = $false; $plan.armEvents = $false; $plan.ztpEvents = $false; $plan.osConfigEvents = $false; $plan.nodeProbe = $false; $plan.discovery = $false; $plan.phases = @('repair') }
    }
    if ($AzureOffline -and $name -in 'Update', 'Deployment') {
        $plan.azure = $false; $plan.tailer = $false; $plan.nodeProbe = $false; $plan.cluster = $false; $plan.phases = @()
    }
    return $plan
}

function Test-AzlSonarNeedsLogAccount {
    <#
    .SYNOPSIS
        True when a monitor plan reaches a node and so needs the log account (a prompt, -Credential or Key Vault).
    .DESCRIPTION
        The log tailer, the OEM image route's node probes and the account shown per node in OS configuration use it. The node
        probes run only off the simplified route, so the Provisioning monitor on the simplified route asks for no account: it
        reads Azure and the ZTP event file, and there are no node logs to read yet. That is also how Sonar starts unattended.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][object]$Plan,
        [AllowNull()][AllowEmptyString()][string]$ProvisioningRoute
    )

    $probes = [bool]$Plan.nodeProbe -and $ProvisioningRoute -ne 'simplified'
    return [bool]($Plan.tailer -or $probes -or $Plan.osConfigEvents)
}

function Test-AzlSonarOfflineUpdate {
    <#
    .SYNOPSIS
        True when the Update monitor can run without an Azure sign-in: its config names the toolkit's update event file
        (updateEventsPath, or an update-events.jsonl in the events folder of the other toolkit feeds).
    .DESCRIPTION
        Only the Update monitor does this. Auto also needs Azure for the deployment, so it still asks for the sign-in. The check
        reads the config only: the file itself may not exist yet (the toolkit's update script creates it).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][object]$Config)

    if ((Get-AzlSonarMonitorName -Value ([string](Get-AzlSonarMember $Config 'monitor' 'Auto'))) -ne 'Update') { return $false }
    return [bool](Resolve-AzlSonarUpdateEventsFile -Config $Config)
}
