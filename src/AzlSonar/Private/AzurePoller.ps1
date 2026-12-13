Set-StrictMode -Version Latest

# Microsoft.HybridCompute machines and machines/extensions: the current GA version on Microsoft Learn (no property changes since 2024-07-10).
$script:AzlSonarArcApiVersion = '2026-07-15'

# After ZTP (simplified route): the OS configuration guide (azurelocal-toolkit Phase 03), linked by the page.
$script:AzlSonarOsConfigurationGuide = 'https://azurelocal.cloud'
# The mandatory Arc extensions of an Azure Local machine (extension resource names on the Arc machine).
$script:AzlSonarMandatoryExtensions = @('AzureEdgeDeviceManagement', 'AzureEdgeLifecycleManager', 'AzureEdgeRemoteSupport', 'AzureEdgeTelemetryAndDiagnostics')
# An Arc machine resource id Sonar will GET (ids read from Azure are checked against it before use).
$script:AzlSonarArcIdPattern = '^/subscriptions/[^/?#\s]+/resourceGroups/[^/?#\s]+/providers/Microsoft\.HybridCompute/machines/[^/?#\s]+$'

function Invoke-AzlSonarArmGet {
    <#
    .SYNOPSIS
        One read-only ARM GET through the signed-in Az PowerShell context (Invoke-AzRestMethod).
    .OUTPUTS
        { StatusCode, Body (parsed JSON or $null), ErrorMessage }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $response = Invoke-AzRestMethod -Method GET -Path $Path -ErrorAction Stop
    $code = [int](Get-AzlSonarMember $response 'StatusCode' 0)
    $content = [string](Get-AzlSonarMember $response 'Content' '')
    $body = $null
    if (-not [string]::IsNullOrWhiteSpace($content)) {
        try { $body = ConvertFrom-Json -InputObject $content -Depth 64 } catch { $body = $null }
    }
    $message = $null
    $errorCode = ''
    if ($code -ge 400) {
        $message = [string](Get-AzlSonarMember $body 'error.message' '')
        $errorCode = [string](Get-AzlSonarMember $body 'error.code' '')
        if (-not $message) { $message = "HTTP $code" }
    }
    return [pscustomobject]@{ StatusCode = $code; Body = $body; ErrorMessage = $message; ErrorCode = $errorCode }
}

function Get-AzlSonarResourceGroupPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Config)

    return '/subscriptions/{0}/resourceGroups/{1}' -f [uri]::EscapeDataString($Config.subscriptionId), [uri]::EscapeDataString($Config.resourceGroup)
}

function Get-AzlSonarArcResourcePath {
    <#
    .SYNOPSIS
        A Microsoft.HybridCompute/machines resource id that is safe to GET, or $null when it is not one.
    .DESCRIPTION
        Accepts only /subscriptions/{s}/resourceGroups/{rg}/providers/Microsoft.HybridCompute/machines/{name} (any
        case, trailing slash removed), so an id read from Azure can never turn into another request path.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$ResourceId
    )

    if ([string]::IsNullOrWhiteSpace($ResourceId)) { return $null }
    $id = $ResourceId.Trim().TrimEnd('/')
    if ($id -notmatch $script:AzlSonarArcIdPattern) { return $null }
    return $id
}

function Get-AzlSonarResourceLeaf {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$ResourceId)

    if ([string]::IsNullOrWhiteSpace($ResourceId)) { return $null }
    return $ResourceId.TrimEnd('/').Split('/')[-1]
}

function Resolve-AzlSonarArcTarget {
    <#
    .SYNOPSIS
        Works out which Arc machine to read for every configured node.
    .DESCRIPTION
        An explicit nodes[].arcMachineName always wins (resource group of the config; the edge machine's resource id
        is used instead when its name matches). Otherwise, on the simplified route, the Arc machine comes from the
        node's edge machine: the target of its ProvisionOs job (provisioningRequest.onboardingConfiguration.resourceId,
        the <device-id>-1 machine), else properties.arcMachineResourceId (while the OS installs this is the maintenance
        environment's Arc machine). On the OEM image route, or when there is no edge machine, the Arc machine carries
        the node name (Invoke-AzStackHciArcInitialization names it after the host).
        Returns one ordered dictionary per node: name, arcMachineName, arcMachineResourceId, arcSource
        (config | edgeMachine.job | edgeMachine | nodeName).
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)]
        [object]$Config,

        [Parameter(Mandatory)]
        [ValidateSet('simplified', 'oem-image')]
        [string]$Route,

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$EdgeMachines
    )

    $rgPath = Get-AzlSonarResourceGroupPath -Config $Config
    foreach ($node in $Config.nodes) {
        $edge = $null
        foreach ($machine in (ConvertTo-AzlSonarArray $EdgeMachines)) {
            if ($machine.node -eq $node.name) { $edge = $machine; break }
        }
        $edgeId = if ($null -ne $edge) { $edge.targetArcMachineResourceId } else { $null }
        $explicit = [bool](Get-AzlSonarMember $node 'arcMachineNameSet' $true)
        $byName = '{0}/providers/Microsoft.HybridCompute/machines/{1}' -f $rgPath, [uri]::EscapeDataString($node.arcMachineName)

        if ($explicit) {
            $id = if ($edgeId -and (Get-AzlSonarResourceLeaf $edgeId) -eq $node.arcMachineName) { $edgeId } else { $byName }
            [ordered]@{ name = $node.name; arcMachineName = $node.arcMachineName; arcMachineResourceId = $id; arcSource = 'config' }
        }
        elseif ($Route -eq 'simplified' -and $edgeId) {
            [ordered]@{ name = $node.name; arcMachineName = (Get-AzlSonarResourceLeaf $edgeId); arcMachineResourceId = $edgeId; arcSource = $edge.arcSource }
        }
        else {
            [ordered]@{ name = $node.name; arcMachineName = $node.name; arcMachineResourceId = ('{0}/providers/Microsoft.HybridCompute/machines/{1}' -f $rgPath, [uri]::EscapeDataString($node.name)); arcSource = 'nodeName' }
        }
    }
}

function Get-AzlSonarArcMachineStatus {
    <#
    .SYNOPSIS
        Reads the Arc machine of every configured node (Connected/Disconnected, last change, agent version).
    .DESCRIPTION
        -Target comes from Resolve-AzlSonarArcTarget (one entry per node, with the Arc machine's resource id). Without
        it every node is read by its configured arcMachineName in the config's resource group.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)]
        [object]$Config,

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Target,

        [System.Collections.Generic.List[string]]$Warnings
    )

    $rgPath = Get-AzlSonarResourceGroupPath -Config $Config
    foreach ($node in $Config.nodes) {
        $resolved = $null
        foreach ($t in (ConvertTo-AzlSonarArray $Target)) { if ($t.name -eq $node.name) { $resolved = $t; break } }
        if ($null -eq $resolved) {
            $resolved = [ordered]@{
                name                 = $node.name
                arcMachineName       = $node.arcMachineName
                arcMachineResourceId = '{0}/providers/Microsoft.HybridCompute/machines/{1}' -f $rgPath, [uri]::EscapeDataString($node.arcMachineName)
                arcSource            = 'config'
            }
        }
        $result = [ordered]@{
            name                 = $node.name
            arcMachineName       = $resolved.arcMachineName
            arcMachineResourceId = $resolved.arcMachineResourceId
            arcSource            = $resolved.arcSource
            seed                 = [bool]$node.seed
            arcStatus            = 'Unknown'
            lastStatusChange     = $null
            agentVersion         = $null
            registeredAt         = $null
        }
        try {
            $path = '{0}?api-version={1}' -f $resolved.arcMachineResourceId, $script:AzlSonarArcApiVersion
            $response = Invoke-AzlSonarArmGet -Path $path
            if ($response.StatusCode -eq 200) {
                $result.arcStatus = [string](Get-AzlSonarMember $response.Body 'properties.status' 'Unknown')
                $result.lastStatusChange = Format-AzlSonarDate (ConvertTo-AzlSonarUtcDate (Get-AzlSonarMember $response.Body 'properties.lastStatusChange'))
                $result.agentVersion = Get-AzlSonarMember $response.Body 'properties.agentVersion'
                $result.registeredAt = Format-AzlSonarDate (ConvertTo-AzlSonarUtcDate (Get-AzlSonarMember $response.Body 'systemData.createdAt'))
            }
            elseif ($response.StatusCode -eq 404) {
                $result.arcStatus = 'NotFound'
            }
            elseif ($null -ne $Warnings) {
                $Warnings.Add("Arc machine $($resolved.arcMachineName): $($response.ErrorMessage)")
            }
        }
        catch {
            if ($null -ne $Warnings) { $Warnings.Add("Arc machine $($resolved.arcMachineName): $($_.Exception.Message)") }
        }
        $result
    }
}

function Get-AzlSonarArcExtension {
    <#
    .SYNOPSIS
        The mandatory Azure Local extensions of one Arc machine (OEM image route; read once a validation exists:
        the extensions install during cluster Validate, not during Arc registration).
    .DESCRIPTION
        GETs {arc machine}/extensions (api 2026-07-15) and returns one entry per mandatory extension
        (AzureEdgeDeviceManagement, AzureEdgeLifecycleManager, AzureEdgeRemoteSupport, AzureEdgeTelemetryAndDiagnostics):
        { name, present, rawStatus (properties.provisioningState), status (normalised), message
        (properties.instanceView.status.message), start (systemData.createdAt), end (systemData.lastModifiedAt or
        instanceView.status.time once finished) }. A 404 or 400 means no extensions yet. Read-only.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)]
        [string]$ArcMachineResourceId,

        [string]$ArcMachineName = '',

        [System.Collections.Generic.List[string]]$Warnings
    )

    $found = @{}
    try {
        $response = Invoke-AzlSonarArmGet -Path ('{0}/extensions?api-version={1}' -f $ArcMachineResourceId, $script:AzlSonarArcApiVersion)
        if ($response.StatusCode -eq 200) {
            foreach ($ext in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $response.Body 'value'))) {
                $extName = [string](Get-AzlSonarMember $ext 'name' '')
                if ($extName) { $found[$extName] = $ext }
            }
        }
        elseif ($response.StatusCode -notin 400, 404 -and $null -ne $Warnings) {
            $Warnings.Add("Arc machine $ArcMachineName extensions: $($response.ErrorMessage)")
        }
    }
    catch {
        if ($null -ne $Warnings) { $Warnings.Add("Arc machine $ArcMachineName extensions: $($_.Exception.Message)") }
    }

    foreach ($name in $script:AzlSonarMandatoryExtensions) {
        $ext = $null
        foreach ($key in $found.Keys) { if ($key -eq $name) { $ext = $found[$key] } }
        if ($null -eq $ext) {
            [ordered]@{ name = $name; present = $false; rawStatus = $null; status = 'notstarted'; message = $null; start = $null; end = $null }
            continue
        }
        $raw = Get-AzlSonarMember $ext 'properties.provisioningState'
        $status = ConvertTo-AzlSonarStepStatus $raw
        if ($status -eq 'notstarted') { $status = 'running' }
        $message = [string](Get-AzlSonarMember $ext 'properties.instanceView.status.message' '')
        $start = ConvertTo-AzlSonarUtcDate (Get-AzlSonarMember $ext 'systemData.createdAt')
        $end = $null
        if ($status -in 'success', 'error') {
            $end = ConvertTo-AzlSonarUtcDate (Get-AzlSonarMember $ext 'systemData.lastModifiedAt')
            if ($null -eq $end) { $end = ConvertTo-AzlSonarUtcDate (Get-AzlSonarMember $ext 'properties.instanceView.status.time') }
        }
        [ordered]@{
            name      = $name
            present   = $true
            rawStatus = if ($null -eq $raw) { $null } else { [string]$raw }
            status    = $status
            message   = if ($message) { Protect-AzlSonarText -Text $message } else { $null }
            start     = Format-AzlSonarDate $start
            end       = Format-AzlSonarDate $end
        }
    }
}

function ConvertTo-AzlSonarIndexedStep {
    <#
    .SYNOPSIS
        Copies a raw step-like object (step, lifecycle stage) into the deploymentSettings step shape with a fixed id.
    .DESCRIPTION
        Lifecycle stages use subStages; job steps use steps. Ids are set here (fullStepIndex) so every provisioning
        tree node has a stable, unique id whatever the source reports.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [object]$Step,

        [Parameter(Mandatory)]
        [string]$Id,

        [string]$ChildKey = 'steps'
    )

    $children = ConvertTo-AzlSonarArray (Get-AzlSonarMember $Step $ChildKey)
    $mapped = for ($i = 0; $i -lt $children.Count; $i++) {
        ConvertTo-AzlSonarIndexedStep -Step $children[$i] -Id "$Id.$i" -ChildKey $ChildKey
    }
    return [pscustomobject]@{
        name          = Get-AzlSonarMember $Step 'name'
        description   = Get-AzlSonarMember $Step 'description'
        fullStepIndex = $Id
        startTimeUtc  = Get-AzlSonarMember $Step 'startTimeUtc'
        endTimeUtc    = Get-AzlSonarMember $Step 'endTimeUtc'
        status        = Get-AzlSonarMember $Step 'status'
        exception     = Get-AzlSonarMember $Step 'exception'
        steps         = @($mapped | Where-Object { $null -ne $_ })
    }
}

function Get-AzlSonarJobErrorText {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$JobProperties)

    $code = [string](Get-AzlSonarMember $JobProperties 'error.code' '')
    $message = [string](Get-AzlSonarMember $JobProperties 'error.message' '')
    if (-not $code -and -not $message) { return $null }
    $text = if ($code -and $message) { "${code}: $message" } elseif ($message) { $message } else { $code }
    return (Protect-AzlSonarText -Text $text)
}

function Get-AzlSonarEdgeMachine {
    <#
    .SYNOPSIS
        Best effort: the resource group's edge machines (simplified machine provisioning) and their ProvisionOs job.
    .DESCRIPTION
        Ignores 404 and 400 (the resource type exists only from edgeApiVersion 2025-12-01-preview, and a resource
        group without edge machines is normal). Each edge machine is matched to a configured node by its name, its
        host name (siteDetails.deviceConfiguration.hostName or the job's provisioningRequest), or its Arc machine name
        against an explicit nodes[].arcMachineName. The job's validationStatus and deploymentStatus are converted with
        ConvertTo-AzlSonarStepTree; the lifecycle stages and the job become the node's provisioning tree.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)]
        [object]$Config,

        [datetime]$Now = [datetime]::UtcNow,

        [System.Collections.Generic.List[string]]$Warnings
    )

    $rgPath = Get-AzlSonarResourceGroupPath -Config $Config
    $apiVersion = $Config.edgeApiVersion
    try {
        $list = Invoke-AzlSonarArmGet -Path ('{0}/providers/Microsoft.AzureStackHCI/edgeMachines?api-version={1}' -f $rgPath, $apiVersion)
    }
    catch {
        if ($null -ne $Warnings) { $Warnings.Add("edgeMachines: $($_.Exception.Message)") }
        return
    }
    if ($list.StatusCode -in 400, 404) { return }
    if ($list.StatusCode -ne 200) {
        if ($null -ne $Warnings) { $Warnings.Add("edgeMachines: $($list.ErrorMessage)") }
        return
    }

    foreach ($machine in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $list.Body 'value'))) {
        $name = [string](Get-AzlSonarMember $machine 'name' '')
        $id = [string](Get-AzlSonarMember $machine 'id' '')
        $properties = Get-AzlSonarMember $machine 'properties'
        $reportedArcId = Get-AzlSonarArcResourcePath ([string](Get-AzlSonarMember $properties 'arcMachineResourceId' ''))

        $jobProperties = $null
        $jobExists = $false
        if ($id) {
            try {
                $jobResponse = Invoke-AzlSonarArmGet -Path ('{0}/jobs/ProvisionOs?api-version={1}' -f $id, $apiVersion)
                if ($jobResponse.StatusCode -eq 200) {
                    $jobProperties = Get-AzlSonarMember $jobResponse.Body 'properties'
                    $jobExists = $true
                }
                elseif ($jobResponse.StatusCode -notin 400, 404 -and $null -ne $Warnings) {
                    $Warnings.Add("edgeMachines/$name/jobs/ProvisionOs: $($jobResponse.ErrorMessage)")
                }
            }
            catch {
                if ($null -ne $Warnings) { $Warnings.Add("edgeMachines/$name/jobs/ProvisionOs: $($_.Exception.Message)") }
            }
        }

        $targetArcId = Get-AzlSonarArcResourcePath ([string](Get-AzlSonarMember $jobProperties 'provisioningRequest.onboardingConfiguration.resourceId' ''))
        $arcSource = 'edgeMachine.job'
        if (-not $targetArcId) { $targetArcId = $reportedArcId; $arcSource = 'edgeMachine' }
        $arcName = Get-AzlSonarResourceLeaf $targetArcId
        $reportedArcName = Get-AzlSonarResourceLeaf $reportedArcId
        $hostName = [string](Get-AzlSonarMember $properties 'siteDetails.deviceConfiguration.hostName' '')
        if (-not $hostName) { $hostName = [string](Get-AzlSonarMember $jobProperties 'provisioningRequest.deviceConfiguration.hostName' '') }

        $nodeName = $null
        foreach ($node in $Config.nodes) {
            $explicit = [bool](Get-AzlSonarMember $node 'arcMachineNameSet' $true)
            if ($node.name -eq $name -or ($hostName -and $node.name -eq $hostName) -or
                ($explicit -and (($arcName -and $node.arcMachineName -eq $arcName) -or ($reportedArcName -and $node.arcMachineName -eq $reportedArcName)))) {
                $nodeName = $node.name
                break
            }
        }

        $job = [ordered]@{
            exists            = $jobExists
            status            = $null
            provisioningState = $null
            operationStatus   = $null
            percentComplete   = $null
            start             = $null
            end               = $null
            error             = $null
            validation        = [ordered]@{ status = 'notstarted'; tree = @() }
            deployment        = [ordered]@{ status = 'notstarted'; tree = @() }
        }
        if ($jobExists) {
            $reported = Get-AzlSonarMember $jobProperties 'reportedProperties'
            $job.status = Get-AzlSonarMember $jobProperties 'status'
            $job.provisioningState = Get-AzlSonarMember $jobProperties 'provisioningState'
            $job.percentComplete = Get-AzlSonarMember $reported 'percentComplete'
            $job.start = Format-AzlSonarDate (ConvertTo-AzlSonarUtcDate (Get-AzlSonarMember $jobProperties 'startTimeUtc'))
            $job.end = Format-AzlSonarDate (ConvertTo-AzlSonarUtcDate (Get-AzlSonarMember $jobProperties 'endTimeUtc'))
            $job.error = Get-AzlSonarJobErrorText -JobProperties $jobProperties
            foreach ($kind in 'validation', 'deployment') {
                $statusObject = Get-AzlSonarMember $reported "${kind}Status"
                if ($null -eq $statusObject) { $statusObject = Get-AzlSonarMember $jobProperties "${kind}Status" }
                $tree = @(ConvertTo-AzlSonarStepTree -StatusObject $statusObject -Now $Now)
                $job[$kind] = [ordered]@{
                    status = Get-AzlSonarRollupStatus -RawStatus (Get-AzlSonarMember $statusObject 'status') -Tree $tree
                    tree   = $tree
                    raw    = $statusObject
                }
            }
        }
        else {
            # Before the job is readable, operationDetails still carries its state.
            foreach ($op in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $properties 'operationDetails'))) {
                if ([string](Get-AzlSonarMember $op 'name' '') -eq 'ProvisionOs') { $job.operationStatus = Get-AzlSonarMember $op 'status' }
            }
        }

        $extensions = @{}
        foreach ($ext in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $properties 'reportedProperties.extensionProfile.extensions'))) {
            $leaf = Get-AzlSonarResourceLeaf ([string](Get-AzlSonarMember $ext 'extensionResourceId' ''))
            if ($leaf) { $extensions[$leaf] = Get-AzlSonarMember $ext 'state' }
        }

        [ordered]@{
            name                       = $name
            node                       = $nodeName
            hostName                   = if ($hostName) { $hostName } else { $null }
            provisioningState          = Get-AzlSonarMember $properties 'provisioningState'
            lifecycle                  = Get-AzlSonarMember $properties 'lifecycleDetails.lifecycleStatus.status'
            lifecycleMessage           = Get-AzlSonarMember $properties 'lifecycleDetails.lifecycleStatus.message'
            lifecycleStages            = Get-AzlSonarMember $properties 'lifecycleDetails.lifecycleStages'
            machineState               = Get-AzlSonarMember $properties 'machineState'
            connectivityStatus         = Get-AzlSonarMember $properties 'connectivityStatus'
            arcMachineName             = $arcName
            arcMachineResourceId       = $reportedArcId
            targetArcMachineResourceId = $targetArcId
            arcSource                  = if ($targetArcId) { $arcSource } else { $null }
            extensions                 = $extensions
            provisionOsJob             = $job
        }
    }
}

function Get-AzlSonarProvisioningPercent {
    <#
    .SYNOPSIS
        Sonar's progress estimate for one simplified-provisioning node (0-100), from the lifecycle and the job steps.
    .DESCRIPTION
        Creating 0, AwaitingConnection 5, Provisioning 15, ReadyForOs 25, InstallingOs 25 + 70 x (finished ProvisionOs
        steps / reported steps), Provisioned 100. The job's own percentComplete is kept separately (reportedPercent):
        recorded live responses showed 50 both mid-run and after DeploymentSuccess, so it is not used for the bar.
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [AllowNull()][string]$Lifecycle,
        [AllowNull()][AllowEmptyCollection()][object[]]$JobSteps,
        [AllowNull()][string]$JobStatus
    )

    $steps = ConvertTo-AzlSonarArray $JobSteps
    $ratio = $null
    if ($steps.Count -gt 0) {
        $done = @($steps | Where-Object { [string]$_['status'] -in 'success', 'skipped' }).Count
        $ratio = $done / $steps.Count
    }
    if ($JobStatus -eq 'success') { $ratio = 1.0 }
    $key = ([string]$Lifecycle -replace '[\s_\-]', '').ToLowerInvariant()
    switch ($key) {
        'provisioned' { return 100 }
        'creating' { return 0 }
        'awaitingconnection' { return 5 }
        'provisioning' { return 15 }
        'readyforos' { return 25 }
        'installingos' {
            if ($null -eq $ratio) { return 25 }
            return [int][Math]::Min(95, [Math]::Round(25 + 70 * $ratio))
        }
    }
    if ($null -ne $ratio) { return [int][Math]::Round(100 * $ratio) }
    return $null
}

function Get-AzlSonarTreeHasStatus {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyCollection()][object[]]$Tree, [Parameter(Mandatory)][string]$Status)

    foreach ($n in (ConvertTo-AzlSonarArray $Tree)) {
        if ([string]$n['status'] -eq $Status) { return $true }
        if (Get-AzlSonarTreeHasStatus -Tree $n['children'] -Status $Status) { return $true }
    }
    return $false
}

function ConvertTo-AzlSonarSimplifiedNode {
    <#
    .SYNOPSIS
        The provisioning entry of one node on the simplified route: lifecycle, percent, ProvisionOs job and tree.
    .DESCRIPTION
        tree = the edge machine's lifecycle stages (ProvisionMachine, InstallOs, ... with their sub-stages) followed by
        one 'ProvisionOs job' node whose children are the job's steps (CreatedTargetArcMachine ... DeleteUnusedArcMachine)
        with their exception[] text; the job's properties.error is the job node's error. Every tree node has the
        ConvertTo-AzlSonarStepTree shape.
        With -ZtpTracked (the config follows a ZTP event file) the tree also has azurelocal-ztp's per-node steps:
        'Management address (maintenance environment)' (Device, before the claim) first, and 'Management address on the
        management NIC' (Network, after the OS install) and 'BIOS restored' (Restore) last. The machine is then done
        (ztp.complete) only when Azure
        reports it Provisioned and its Network step succeeded; until then a Provisioned machine is running at 95%.
        A failed Device or Network step is a machine error. Before the edge machine exists the Device step is shown alone.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][object]$Node,
        [AllowNull()][object]$Edge,
        [AllowNull()][object]$Arc,
        [datetime]$Now = [datetime]::UtcNow,
        [switch]$ZtpTracked,
        [AllowNull()][AllowEmptyCollection()][object[]]$DeviceEvents = @(),
        [AllowNull()][AllowEmptyCollection()][object[]]$NetworkEvents = @(),
        [AllowNull()][AllowEmptyCollection()][object[]]$RestoreEvents = @(),
        # The Restore stage is over for the run (StageCompleted or Handoff): a node without Restore events needs none.
        [switch]$RestoreOver,
        # The run-wide events of the last stage (Sbe: the toolkit side-loads the SBE and installs the network drivers), or none.
        [AllowNull()][AllowEmptyCollection()][object[]]$SbeEvents = @()
    )

    $entry = [ordered]@{
        name                 = $Node.name
        route                = 'simplified'
        exists               = $null -ne $Edge
        edgeMachineName      = $null
        lifecycle            = 'NotCreated'
        lifecycleMessage     = 'No edge machine for this node in the resource group yet.'
        status               = 'notstarted'
        percent              = $null
        reportedPercent      = $null
        provisioningState    = $null
        machineState         = $null
        connectivityStatus   = $null
        arcMachineName       = Get-AzlSonarMember $Arc 'arcMachineName'
        arcMachineResourceId = Get-AzlSonarMember $Arc 'arcMachineResourceId'
        arcSource            = Get-AzlSonarMember $Arc 'arcSource'
        arcStatus            = Get-AzlSonarMember $Arc 'arcStatus'
        job                  = $null
        extensions           = @()
        start                = $null
        end                  = $null
        errors               = @()
        previousErrors       = @()
        ztp                  = $null
        tree                 = @()
    }
    $device = $null
    $network = $null
    $restore = $null
    $sbe = $null
    if ($ZtpTracked) {
        $device = ConvertTo-AzlSonarZtpStageStep -Stage Device -Events $DeviceEvents -Now $Now
        $network = ConvertTo-AzlSonarZtpStageStep -Stage Network -Events $NetworkEvents -Now $Now
        $restore = ConvertTo-AzlSonarZtpStageStep -Stage Restore -Events $RestoreEvents -Now $Now -NotApplicable:$RestoreOver
        $entry.ztp = [ordered]@{
            complete = $false
            device   = [ordered]@{ status = $device.status; state = $device.state; message = $device.message }
            network  = [ordered]@{ status = $network.status; state = $network.state; message = $network.message }
            restore  = [ordered]@{ status = $restore.status; state = $restore.state; message = $restore.message }
        }
        # An older ZTP run has no last stage: the step appears only once the run has written its Sbe events.
        if (@($SbeEvents | Where-Object { $null -ne $_ }).Count -gt 0) {
            $sbe = ConvertTo-AzlSonarZtpStageStep -Stage Sbe -Events $SbeEvents -Now $Now
            $entry.ztp.sbe = [ordered]@{ status = $sbe.status; state = $sbe.state; message = $sbe.message }
        }
    }
    if ($null -eq $Edge) {
        # The Device stage runs before the claim creates the edge machine: show its progress already.
        if ($null -ne $device -and $device.status -ne 'notstarted') {
            $entry.tree = @($device.node)
            $entry.start = $device.node['start']
            if ($device.status -eq 'error') {
                $entry.status = 'error'
                $entry.errors = @("Management address (maintenance environment): $($device.message)")
            }
            else { $entry.status = 'running' }
        }
        return $entry
    }

    $job = $Edge.provisionOsJob
    $tree = [System.Collections.Generic.List[object]]::new()
    if ($null -ne $device) { $tree.Add($device.node) }
    $stages = ConvertTo-AzlSonarArray $Edge.lifecycleStages
    for ($i = 0; $i -lt $stages.Count; $i++) {
        $raw = ConvertTo-AzlSonarIndexedStep -Step $stages[$i] -Id "lifecycle.$i" -ChildKey 'subStages'
        foreach ($n in @(ConvertTo-AzlSonarStepTree -StatusObject @($raw) -Now $Now)) { $tree.Add($n) }
    }

    $jobNode = $null
    if ($job.exists -or $job.operationStatus) {
        $jobSteps = [System.Collections.Generic.List[object]]::new()
        $k = 0
        foreach ($kind in 'validation', 'deployment') {
            $raw = Get-AzlSonarMember $job[$kind] 'raw'
            foreach ($step in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $raw 'steps'))) {
                $prefix = if ($kind -eq 'validation') { 'job.v' } else { 'job.' }
                $jobSteps.Add((ConvertTo-AzlSonarIndexedStep -Step $step -Id "$prefix$k"))
                $k++
            }
        }
        $jobRawStatus = if ($job.status) { $job.status } elseif ($job.operationStatus) { $job.operationStatus } else { Get-AzlSonarMember $job.deployment 'raw.status' }
        # Azure ends the job's step list with a step named like the job ("ProvisionOs": "Initialization of Job Type
        # ProvisionOs is done successfully") and reports it Success as soon as the job starts. Shown as Azure sends it, a green
        # check closes a job that has barely begun. While the job is running and another step is unfinished, the marker is
        # shown as not started; it turns green with the job.
        $marker = @($jobSteps | Where-Object { [string]$_.name -eq 'ProvisionOs' -and [string]$_.description -match 'Initialization of Job Type' }) | Select-Object -Last 1
        if ($null -ne $marker -and (ConvertTo-AzlSonarStepStatus $jobRawStatus) -notin 'success', 'error') {
            $unfinished = @($jobSteps | Where-Object { $_ -ne $marker -and (ConvertTo-AzlSonarStepStatus $_.status) -notin 'success', 'skipped' })
            if ($unfinished.Count -gt 0) { $marker.status = 'NotStarted' }
        }
        # Azure keeps properties.error from an earlier attempt after the job is resubmitted, while it runs and after it
        # succeeds. The error is current only while the job itself reports failure.
        $jobFailedNow = [string]$job.provisioningState -eq 'Failed' -or (ConvertTo-AzlSonarStepStatus $jobRawStatus) -eq 'error'
        $jobRaw = [pscustomobject]@{
            name          = 'ProvisionOs job'
            description   = 'edgeMachines/jobs/ProvisionOs'
            fullStepIndex = 'job'
            startTimeUtc  = $job.start
            endTimeUtc    = $job.end
            status        = $jobRawStatus
            exception     = @($(if ($jobFailedNow) { $job.error }) | Where-Object { $_ })
            steps         = $jobSteps.ToArray()
        }
        $jobNode = @(ConvertTo-AzlSonarStepTree -StatusObject @($jobRaw) -Now $Now)[0]
        $tree.Add($jobNode)
    }

    $lifecycle = [string]$Edge.lifecycle
    $failures = [System.Collections.Generic.List[string]]::new()
    $previousErrors = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $jobNode) { $jobFailedNow = [string]$job.provisioningState -eq 'Failed' }
    if ($lifecycle -match 'Fail') {
        $failures.Add(('Lifecycle {0}: {1}' -f $lifecycle, [string]$Edge.lifecycleMessage).TrimEnd(' ', ':'))
    }
    if ([string]$Edge.provisioningState -eq 'Failed') { $failures.Add('Edge machine provisioningState Failed.') }
    if ([string]$Edge.machineState -eq 'Failed') { $failures.Add('Edge machine machineState Failed: provision the machine again to recover.') }
    if ($job.error -and $jobFailedNow) { $failures.Add("ProvisionOs: $($job.error)") }
    elseif ($job.error) { $previousErrors.Add("ProvisionOs, earlier attempt (the job was resubmitted): $($job.error)") }
    if ([string]$job.provisioningState -eq 'Failed' -and -not $job.error) { $failures.Add('ProvisionOs job provisioningState Failed.') }

    $jobStatus = if ($null -ne $jobNode) { [string]$jobNode['status'] } else { $null }
    $status = 'running'
    if ($failures.Count -gt 0 -or $jobStatus -eq 'error' -or (Get-AzlSonarTreeHasStatus -Tree $tree.ToArray() -Status 'error')) { $status = 'error' }
    elseif ($lifecycle -eq 'Provisioned' -and ($null -eq $jobNode -or $jobStatus -eq 'success')) { $status = 'success' }

    # azurelocal-ztp's Network stage runs after Azure reports Provisioned: it moves the management address to the port
    # with the management MAC; Restore then puts back the final BIOS values where the install needed temporary ones. When
    # the run is followed, the machine isn't done until Network succeeded and Restore succeeded or is not applicable.
    $provisioned = $status -eq 'success'
    if ($null -ne $device) {
        $tree.Add($network.node)
        if ($device.status -eq 'error') { $failures.Add("Management address (maintenance environment): $($device.message)"); $status = 'error' }
        if ($network.status -eq 'error') { $failures.Add("Management address on the management NIC: $($network.message)"); $status = 'error' }
        $tree.Add($restore.node)
        if ($restore.status -eq 'error') { $failures.Add("BIOS restored: $($restore.message)"); $status = 'error' }
        if ($null -ne $sbe) {
            $tree.Add($sbe.node)
            if ($sbe.status -eq 'error') { $failures.Add("SBE and network drivers: $($sbe.message)"); $status = 'error' }
        }
        if ($status -eq 'success' -and ($network.status -ne 'success' -or $restore.status -notin 'success', 'skipped' -or ($null -ne $sbe -and $sbe.status -notin 'success', 'skipped'))) { $status = 'running' }
    }

    $starts = @($tree | ForEach-Object { ConvertTo-AzlSonarUtcDate $_['start'] } | Where-Object { $null -ne $_ } | Sort-Object)
    $ends = @($tree | ForEach-Object { ConvertTo-AzlSonarUtcDate $_['end'] } | Where-Object { $null -ne $_ } | Sort-Object)

    $extensions = foreach ($name in $script:AzlSonarMandatoryExtensions) {
        $raw = $null
        foreach ($key in $Edge.extensions.Keys) { if ($key -eq $name) { $raw = $Edge.extensions[$key] } }
        $extStatus = if ($null -eq $raw) { 'notstarted' } else { ConvertTo-AzlSonarStepStatus $raw }
        [ordered]@{ name = $name; present = $null -ne $raw; rawStatus = $raw; status = $extStatus; message = $null; start = $null; end = $null }
    }

    $entry.edgeMachineName = $Edge.name
    $entry.lifecycle = if ($lifecycle) { $lifecycle } else { 'Unknown' }
    $entry.lifecycleMessage = $Edge.lifecycleMessage
    $entry.status = $status
    $entry.percent = Get-AzlSonarProvisioningPercent -Lifecycle $lifecycle -JobSteps $(if ($null -ne $jobNode) { $jobNode['children'] } else { @() }) -JobStatus $jobStatus
    $entry.reportedPercent = $job.percentComplete
    $entry.provisioningState = $Edge.provisioningState
    $entry.machineState = $Edge.machineState
    $entry.connectivityStatus = $Edge.connectivityStatus
    $entry.job = [ordered]@{ status = $job.status; operationStatus = $job.operationStatus; provisioningState = $job.provisioningState; start = $job.start; end = $job.end; error = $job.error }
    $entry.extensions = @($extensions)
    $entry.start = if ($starts.Count) { Format-AzlSonarDate $starts[0] } else { $null }
    $entry.end = if ($status -in 'success', 'error' -and $ends.Count) { Format-AzlSonarDate $ends[-1] } else { $null }
    $entry.errors = $failures.ToArray()
    if ($null -ne $network) {
        $entry.ztp.complete = $provisioned -and $status -eq 'success' -and $network.status -eq 'success' -and $restore.status -in 'success', 'skipped' -and ($null -eq $sbe -or $sbe.status -in 'success', 'skipped')
        if (-not $entry.ztp.complete -and $null -ne $entry.percent -and $entry.percent -ge 100) { $entry.percent = 95 }
    }
    $entry.previousErrors = $previousErrors.ToArray()
    $entry.tree = $tree.ToArray()
    return $entry
}

function Get-AzlSonarNodeErrorText {
    <#
    .SYNOPSIS
        The texts of a node-reported Errors[] (strings, or objects with a message), masked with Protect-AzlSonarText.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowNull()][object]$Errors,
        [AllowNull()][AllowEmptyCollection()][object[]]$Secret = @()
    )

    $texts = foreach ($item in (ConvertTo-AzlSonarArray $Errors)) {
        $text = $null
        if ($item -is [string]) { $text = $item }
        else {
            foreach ($key in 'Message', 'ErrorMessage', 'Exception', 'Description', 'Detail') {
                $value = Get-AzlSonarMember $item $key
                if ($null -ne $value -and [string]$value) { $text = [string]$value; break }
            }
            if (-not $text) { $text = ConvertTo-Json -InputObject $item -Depth 6 -Compress -WarningAction SilentlyContinue }
        }
        $text = Protect-AzlSonarText -Text ([string]$text) -Secret $Secret
        if (-not [string]::IsNullOrWhiteSpace($text)) { $text.Trim() }
    }
    return , [string[]]@($texts)
}

function ConvertTo-AzlSonarNodeStatusStep {
    <#
    .SYNOPSIS
        One entry a node status cmdlet reports ({ Name, Status, Message, Errors[], DetailedResponse[], StartTime,
        EndTime }) as a raw step for ConvertTo-AzlSonarStepTree; DetailedResponse[] become the nested steps.
    .DESCRIPTION
        The node's own step names are kept (-Name overrides only the top entry). NotStarted entries get no times:
        their StartTime is the time of the call. A failed entry carries Errors[] (or its Message when Errors[] is
        empty) as exception; other entries show Message in the description. Messages and errors are masked.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Entry,
        [Parameter(Mandatory)][string]$Id,
        [string]$Name,
        [string]$Description,
        [AllowNull()][AllowEmptyCollection()][object[]]$Secret = @()
    )

    $rawStatus = Get-AzlSonarMember $Entry 'Status'
    $status = ConvertTo-AzlSonarStepStatus $rawStatus
    $message = [string](Get-AzlSonarMember $Entry 'Message' '')
    $message = if ($message) { (Protect-AzlSonarText -Text $message -Secret $Secret).Trim() } else { '' }
    $errors = [string[]](Get-AzlSonarNodeErrorText -Errors (Get-AzlSonarMember $Entry 'Errors') -Secret $Secret)
    if ($null -eq $errors) { $errors = [string[]]@() }
    if ($status -eq 'error' -and $errors.Count -eq 0 -and $message) { $errors = @($message) }
    $children = ConvertTo-AzlSonarArray (Get-AzlSonarMember $Entry 'DetailedResponse')
    $steps = for ($i = 0; $i -lt $children.Count; $i++) {
        ConvertTo-AzlSonarNodeStatusStep -Entry $children[$i] -Id "$Id.$i" -Secret $Secret
    }
    $entryName = [string](Get-AzlSonarMember $Entry 'Name' '')
    $parts = @($Description, $(if ($message -and $status -ne 'error') { $message })) | Where-Object { $_ }
    return [pscustomobject]@{
        name          = if ($Name) { $Name } elseif ($entryName) { $entryName } else { "Step $Id" }
        description   = (@($parts) -join ' - ')
        fullStepIndex = $Id
        startTimeUtc  = if ($status -eq 'notstarted') { $null } else { Get-AzlSonarMember $Entry 'StartTime' }
        endTimeUtc    = if ($status -in 'success', 'error', 'skipped') { Get-AzlSonarMember $Entry 'EndTime' } else { $null }
        status        = $rawStatus
        exception     = @($errors)
        steps         = @($steps | Where-Object { $null -ne $_ })
    }
}

function Measure-AzlSonarLeafProgress {
    <#
    .SYNOPSIS
        Leaf steps of a tree node: { done (success/skipped), total, current } where current is the path of names
        (below the node) to the deepest running step, or $null.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()][System.Collections.IDictionary]$Node)

    $result = @{ done = 0; total = 0; current = $null }
    if ($null -eq $Node) { return $result }
    $best = @{ depth = -1; path = $null }
    $walk = {
        param($Items, [string[]]$Path)
        foreach ($n in (ConvertTo-AzlSonarArray $Items)) {
            $here = @($Path + [string]$n['name'])
            if ([string]$n['status'] -eq 'running' -and $here.Count -gt $best.depth) { $best.depth = $here.Count; $best.path = $here }
            $kids = ConvertTo-AzlSonarArray $n['children']
            if ($kids.Count -eq 0) {
                $result.total++
                if ([string]$n['status'] -in 'success', 'skipped') { $result.done++ }
            }
            else { & $walk $kids $here }
        }
    }
    & $walk $Node['children'] @()
    if ($null -ne $best.path) { $result.current = $best.path -join ' > ' }
    return $result
}

function Get-AzlSonarFailedStepText {
    <#
    .SYNOPSIS
        'Group > Step: error' for every failed step under a tree node that carries error text (the node itself too).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][System.Collections.IDictionary]$Node)

    if ($null -eq $Node) { return , [string[]]@() }
    $out = [System.Collections.Generic.List[string]]::new()
    $walk = {
        param($N, [string[]]$Path)
        $here = @($Path + [string]$N['name'])
        if ([string]$N['status'] -eq 'error') {
            foreach ($e in (ConvertTo-AzlSonarArray $N['errors'])) { $out.Add(('{0}: {1}' -f ($here -join ' > '), $e)) }
        }
        foreach ($c in (ConvertTo-AzlSonarArray $N['children'])) { & $walk $c $here }
    }
    & $walk $Node @()
    if ($out.Count -eq 0 -and [string]$Node['status'] -eq 'error') { $out.Add("$($Node['name']): Failed") }
    return , [string[]]$out.ToArray()
}

function New-AzlSonarArcProbeGroup {
    <#
    .SYNOPSIS
        The 'OS image update' or 'Bootstrap' group of one node on the OEM image route: the tree the node reports
        (Get-ArcZeroDaySolutionUpdateStatus or Get-ArcBootstrapStatus), or a placeholder that says why it is missing.
    .OUTPUTS
        Hashtable { Node (tree node); State (read | notAvailable | noData | notRead) }
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an in-memory record only.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][ValidateSet('update', 'bootstrap')][string]$Kind,
        [AllowNull()][System.Collections.IDictionary]$Probe,
        [AllowNull()][AllowEmptyCollection()][object[]]$Secret = @(),
        [datetime]$Now = [datetime]::UtcNow
    )

    $command = if ($Kind -eq 'update') { $script:AzlSonarProbe.UpdateCommand } else { $script:AzlSonarProbe.BootstrapCommand }
    $label = if ($Kind -eq 'update') { 'OS image update' } else { 'Bootstrap' }
    $available = if ($null -ne $Probe -and $Probe.Contains("${Kind}Available")) { $Probe["${Kind}Available"] } else { $null }
    $json = if ($null -ne $Probe -and $Probe.Contains("${Kind}Json")) { [string]$Probe["${Kind}Json"] } else { '' }
    $response = Get-AzlSonarNodeStatusResponse -Json $json
    if ($null -ne $response) {
        $about = if ($Kind -eq 'update') { "$command (zero-day solution update; runs only when the OEM image is not the latest)" } else { $command }
        $raw = ConvertTo-AzlSonarNodeStatusStep -Entry $response -Id $Kind -Name $label -Description $about -Secret $Secret
        $state = 'read'
    }
    else {
        $failure = if ($null -ne $Probe -and $Probe.Contains("${Kind}Error") -and $Probe["${Kind}Error"]) { Protect-AzlSonarText -Text ([string]$Probe["${Kind}Error"]) -Secret $Secret } else { $null }
        if ($available -eq $false) {
            $state = 'notAvailable'; $rawStatus = 'NotAvailable'
            $about = "$command is not on this node (not an OEM image with the AzureEdgeBootstrap module)."
        }
        elseif ($null -ne $Probe -and $Probe['lastSuccessUtc']) {
            $state = 'noData'; $rawStatus = 'NoData'
            $about = "$command gave no status" + $(if ($failure) { ": $failure" } else { '.' })
        }
        else {
            $state = 'notRead'; $rawStatus = 'NotRead'
            $why = if ($null -ne $Probe -and $Probe['reason']) { ': ' + (Protect-AzlSonarText -Text ([string]$Probe['reason']) -Secret $Secret) } else { '.' }
            $about = "$command not read from the node yet$why"
        }
        $raw = [pscustomobject]@{ name = $label; description = $about; fullStepIndex = $Kind; status = $rawStatus; startTimeUtc = $null; endTimeUtc = $null; exception = @(); steps = @() }
    }
    return @{ Node = @(ConvertTo-AzlSonarStepTree -StatusObject @($raw) -Now $Now)[0]; State = $state }
}

function ConvertTo-AzlSonarOemNode {
    <#
    .SYNOPSIS
        The arc-registration entry of one node on the OEM image route: what Invoke-AzStackHciArcInitialization does,
        in three groups - OS image update, Bootstrap, Azure registration.
    .DESCRIPTION
        OS image update: Get-ArcZeroDaySolutionUpdateStatus read on the node (Scan, Download, Install; only when the
        OEM image is not the latest - Learn: 40-45 minutes, then a reboot, then Invoke-AzStackHciArcInitialization runs
        again). Bootstrap: Get-ArcBootstrapStatus read on the node (NetworkConfig ... ArcConfiguration with
        ArtifactsUpload, ConnectivityValidation, ArcRegistration, ArcExtensionInstall). Both come from -Probe (the node
        probe record, see Update-AzlSonarNodeProbeEntry) and keep the node's own step names. Azure registration: the
        Arc machine exists and its agent is Connected (-Arc, read from Azure).
        lifecycle: NotStarted, UpdatingOsImage, Bootstrapping, Registered (Arc Connected and bootstrap Succeeded, or
        the bootstrap status cannot be read on this node), Failed (errors inline) or Unknown (Arc machine unreadable
        and nothing read on the node). A node that stops answering keeps its last data and says since when.
        The mandatory extensions are not part of this phase: they install during cluster Validate.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][object]$Node,
        [AllowNull()][object]$Arc,
        [AllowNull()][System.Collections.IDictionary]$Probe,
        [AllowNull()][AllowEmptyCollection()][object[]]$Secret = @(),
        [datetime]$Now = [datetime]::UtcNow
    )

    $arcStatus = [string](Get-AzlSonarMember $Arc 'arcStatus' 'Unknown')
    $present = $arcStatus -notin 'NotFound', 'Unknown'
    $arcName = [string](Get-AzlSonarMember $Arc 'arcMachineName' $Node.name)
    $connected = $arcStatus -eq 'Connected'

    # Azure registration: the Arc machine and its agent status.
    $connectStatus = if (-not $present) { 'notstarted' } elseif ($connected) { 'Success' } elseif ($arcStatus -eq 'Expired') { 'Error' } else { $arcStatus }
    $connectErrors = if ($arcStatus -eq 'Expired') { @("Arc agent status Expired on $arcName.") } else { @() }
    $groupStatus = if ($arcStatus -eq 'Unknown') { 'Unknown' } elseif (-not $present) { 'NotStarted' } elseif ($connected) { 'Succeeded' } elseif ($arcStatus -eq 'Expired') { 'Failed' } else { 'InProgress' }
    $arcRaw = [pscustomobject]@{
        name = 'Azure registration'; description = "Microsoft.HybridCompute/machines/$arcName"; fullStepIndex = 'arc'; status = $groupStatus
        startTimeUtc = $null; endTimeUtc = $(if ($connected) { Get-AzlSonarMember $Arc 'lastStatusChange' } else { $null }); exception = @()
        steps = @(
            [pscustomobject]@{
                name = 'Arc machine registered'; description = "Microsoft.HybridCompute/machines/$arcName in the configured resource group"
                fullStepIndex = 'arc.machine'; status = $(if ($present) { 'Success' } elseif ($arcStatus -eq 'Unknown') { $null } else { 'NotStarted' })
                startTimeUtc = $null; endTimeUtc = Get-AzlSonarMember $Arc 'registeredAt'
            }
            [pscustomobject]@{
                name = 'Arc agent Connected'; description = 'Microsoft.HybridCompute/machines properties.status'
                fullStepIndex = 'arc.connected'; status = $connectStatus
                startTimeUtc = $null; endTimeUtc = $(if ($connected) { Get-AzlSonarMember $Arc 'lastStatusChange' } else { $null })
                exception = $connectErrors
            }
        )
    }
    $arcNode = @(ConvertTo-AzlSonarStepTree -StatusObject @($arcRaw) -Now $Now)[0]
    $update = New-AzlSonarArcProbeGroup -Kind update -Probe $Probe -Secret $Secret -Now $Now
    $boot = New-AzlSonarArcProbeGroup -Kind bootstrap -Probe $Probe -Secret $Secret -Now $Now
    $tree = @($update.Node, $boot.Node, $arcNode)

    $updStatus = [string]$update.Node['status']
    $bootStatus = [string]$boot.Node['status']
    $updProgress = Measure-AzlSonarLeafProgress -Node $update.Node
    $bootProgress = Measure-AzlSonarLeafProgress -Node $boot.Node
    $probeState = if ($null -ne $Probe -and $Probe['state']) { [string]$Probe['state'] } else { 'pending' }
    $unreachableSince = if ($probeState -eq 'unreachable' -and $null -ne $Probe) { $Probe['unreachableSince'] } else { $null }

    $errors = [System.Collections.Generic.List[string]]::new()
    if ($updStatus -eq 'error') { foreach ($e in (Get-AzlSonarFailedStepText -Node $update.Node)) { $errors.Add($e) } }
    if ($bootStatus -eq 'error') { foreach ($e in (Get-AzlSonarFailedStepText -Node $boot.Node)) { $errors.Add($e) } }
    foreach ($e in $connectErrors) { $errors.Add($e) }

    $bootUnreadable = $boot.State -ne 'read'
    $lifecycle = if ($errors.Count -gt 0) { 'Failed' }
    elseif ($connected -and ($bootStatus -eq 'success' -or $bootUnreadable)) { 'Registered' }
    elseif ($updStatus -eq 'running') { 'UpdatingOsImage' }
    elseif ($bootStatus -in 'running', 'success' -or $present -or ($updStatus -eq 'success' -and $bootStatus -eq 'notstarted')) { 'Bootstrapping' }
    elseif ($arcStatus -eq 'Unknown' -and $update.State -ne 'read' -and $boot.State -ne 'read') { 'Unknown' }
    else { 'NotStarted' }

    $message = switch ($lifecycle) {
        'Unknown' { "The Arc machine $arcName could not be read (see the warnings) and nothing was read on the node yet." }
        'NotStarted' { 'Nothing started yet: run Invoke-AzStackHciArcInitialization on the node.' }
        'UpdatingOsImage' {
            $at = if ($updProgress.current) { ": $($updProgress.current)" } else { '' }
            "Updating the OS image (zero-day solution update)$at. Learn: typically 40-45 minutes, then a reboot; Invoke-AzStackHciArcInitialization is run again after the reboot."
        }
        'Bootstrapping' {
            if ($bootStatus -eq 'running' -and $bootProgress.current) { "Bootstrapping: $($bootProgress.current)." }
            elseif ($bootStatus -eq 'success') { "Bootstrap Succeeded; Arc machine $arcName is $(if ($present) { $arcStatus } else { 'not in the resource group yet' })." }
            elseif ($updStatus -eq 'success' -and $bootStatus -eq 'notstarted') { 'OS image updated: run Invoke-AzStackHciArcInitialization again (Learn: after the update reboot).' }
            elseif ($present -and -not $connected) { "Arc machine $arcName exists; agent status $arcStatus." }
            else { "Arc machine $arcName Connected; waiting for the bootstrap to finish." }
        }
        'Registered' {
            if ($bootUnreadable) {
                $why = if ($boot.State -eq 'notAvailable') { 'Get-ArcBootstrapStatus is not on this node' } else { 'the bootstrap status was not read from the node' }
                "Arc machine $arcName Connected ($why)."
            }
            else { "Arc machine $arcName Connected and bootstrap Succeeded." }
        }
        'Failed' { "Failed: $($errors[0])" }
    }
    if ($probeState -eq 'unreachable') {
        $message += " Rebooting / unreachable since $(if ($unreachableSince) { $unreachableSince } else { 'the last poll' })."
    }
    $status = switch ($lifecycle) { 'Unknown' { 'unknown' } 'NotStarted' { 'notstarted' } 'Registered' { 'success' } 'Failed' { 'error' } default { 'running' } }

    $arcProgress = Measure-AzlSonarLeafProgress -Node $arcNode
    $done = $bootProgress.done + $arcProgress.done
    $total = $bootProgress.total + $arcProgress.total
    if ($updStatus -notin 'notstarted', 'unknown') { $done += $updProgress.done; $total += $updProgress.total }
    $percent = if ($lifecycle -eq 'Registered') { 100 } else { [int][Math]::Min(99, [Math]::Round(100 * $done / [Math]::Max(1, $total))) }

    $starts = @($tree | ForEach-Object { ConvertTo-AzlSonarUtcDate $_['start'] } | Where-Object { $null -ne $_ })
    $registeredAt = ConvertTo-AzlSonarUtcDate (Get-AzlSonarMember $Arc 'registeredAt')
    if ($null -ne $registeredAt) { $starts += $registeredAt }
    $starts = @($starts | Sort-Object)
    $ends = @($tree | ForEach-Object { ConvertTo-AzlSonarUtcDate $_['end'] } | Where-Object { $null -ne $_ } | Sort-Object)

    $summary = {
        param($Group, $Progress)
        [ordered]@{
            available = $(if ($Group.State -eq 'notAvailable') { $false } elseif ($Group.State -eq 'notRead') { $null } else { $true })
            state     = $Group.State
            status    = [string]$Group.Node['status']
            rawStatus = $Group.Node['rawStatus']
            done      = $Progress.done
            total     = $Progress.total
            current   = $Progress.current
            start     = $Group.Node['start']
            end       = $Group.Node['end']
        }
    }
    $probeOut = [ordered]@{
        state            = $probeState
        reason           = $(if ($null -ne $Probe -and $Probe['reason']) { Protect-AzlSonarText -Text ([string]$Probe['reason']) -Secret $Secret } else { $null })
        transport        = $(if ($null -ne $Probe) { $Probe['transport'] } else { $null })
        lastProbeUtc     = $(if ($null -ne $Probe) { $Probe['lastProbeUtc'] } else { $null })
        lastSuccessUtc   = $(if ($null -ne $Probe) { $Probe['lastSuccessUtc'] } else { $null })
        unreachableSince = $unreachableSince
    }

    return [ordered]@{
        name                 = $Node.name
        route                = 'oem-image'
        exists               = $present
        edgeMachineName      = $null
        lifecycle            = $lifecycle
        lifecycleMessage     = $message
        status               = $status
        percent              = $percent
        reportedPercent      = $null
        provisioningState    = $null
        machineState         = $null
        connectivityStatus   = $arcStatus
        arcMachineName       = $arcName
        arcMachineResourceId = Get-AzlSonarMember $Arc 'arcMachineResourceId'
        arcSource            = Get-AzlSonarMember $Arc 'arcSource'
        arcStatus            = $arcStatus
        job                  = $null
        extensions           = @()
        update               = & $summary $update $updProgress
        bootstrap            = & $summary $boot $bootProgress
        probe                = $probeOut
        start                = if ($starts.Count) { Format-AzlSonarDate $starts[0] } else { $null }
        end                  = if ($status -in 'success', 'error' -and $ends.Count) { Format-AzlSonarDate $ends[-1] } else { $null }
        errors               = $errors.ToArray()
        tree                 = $tree
    }
}

function ConvertTo-AzlSonarExtensionNode {
    <#
    .SYNOPSIS
        One machine of the 'Extensions (installed during Validate)' group (OEM image route): the four mandatory
        extensions of its Arc machine as steps. Shown only once a validation or deployment exists.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][object]$Node,
        [AllowNull()][object]$Arc,
        [AllowNull()][AllowEmptyCollection()][object[]]$Extensions,
        [datetime]$Now = [datetime]::UtcNow
    )

    $list = ConvertTo-AzlSonarArray $Extensions
    $raw = foreach ($ext in $list) {
        $extRawStatus = if ($ext['present']) { if ($ext['rawStatus']) { $ext['rawStatus'] } else { 'InProgress' } } else { 'NotStarted' }
        [pscustomobject]@{
            name = $ext['name']; description = 'Mandatory Azure Local extension'
            fullStepIndex = "ext.$($ext['name'])"; status = $extRawStatus
            startTimeUtc = $ext['start']; endTimeUtc = $ext['end']
            exception = @($ext['message'] | Where-Object { $_ -and $ext['status'] -eq 'error' })
        }
    }
    $tree = @(ConvertTo-AzlSonarStepTree -StatusObject @($raw) -Now $Now)
    $failed = @($list | Where-Object { $_['status'] -eq 'error' })
    $succeeded = @($list | Where-Object { $_['status'] -eq 'success' })
    $started = @($list | Where-Object { $_['present'] })
    $status = if ($failed.Count) { 'error' } elseif ($list.Count -and $succeeded.Count -eq $list.Count) { 'success' } elseif ($started.Count) { 'running' } else { 'notstarted' }
    return [ordered]@{
        name           = $Node.name
        arcMachineName = [string](Get-AzlSonarMember $Arc 'arcMachineName' $Node.name)
        status         = $status
        ready          = $succeeded.Count
        total          = $list.Count
        extensions     = @($list)
        errors         = @($failed | ForEach-Object { if ($_['message']) { "$($_['name']): $($_['message'])" } else { "$($_['name']): Failed" } })
        tree           = $tree
    }
}

function Get-AzlSonarProvisioningRollup {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyCollection()][object[]]$Nodes)

    $list = ConvertTo-AzlSonarArray $Nodes
    $statuses = @($list | ForEach-Object { [string]$_['status'] })
    if ($statuses.Count -eq 0) { return 'notstarted' }
    if ($statuses -contains 'error') { return 'error' }
    if (@($statuses | Where-Object { $_ -eq 'success' }).Count -eq $statuses.Count) { return 'success' }
    if (@($statuses | Where-Object { $_ -in 'running', 'success' }).Count -gt 0) { return 'running' }
    return 'notstarted'
}

function Get-AzlSonarInitialState {
    <#
    .SYNOPSIS
        The state served before the first successful poll (and the base when a poll fails with no earlier state).
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)]
        [object]$Config,

        [AllowNull()]
        [System.Collections.IDictionary]$DiscoveryCache,

        # Shared.VerificationEvents (Add-AzlSonarVerificationEvent): the pre-cluster verification gate's latest run.
        [AllowNull()]
        [System.Collections.IDictionary]$VerificationEvents,

        # Shared.PostDeploymentEvents: the toolkit's post-deployment run (phase 06).
        [AllowNull()]
        [System.Collections.IDictionary]$PostDeploymentEvents
    )

    $nodes = foreach ($node in $Config.nodes) {
        [ordered]@{ name = $node.name; arcMachineName = $node.arcMachineName; arcMachineResourceId = $null; arcSource = $null; seed = [bool]$node.seed; arcStatus = 'Unknown'; lastStatusChange = $null; agentVersion = $null; registeredAt = $null }
    }
    $configured = [string](Get-AzlSonarMember $Config 'provisioningRoute' 'auto')
    $route = if ($configured -in 'simplified', 'oem-image') { $configured } else { $null }
    $phase = if ($route -eq 'oem-image') { 'arc-registration' } else { 'provisioning' }
    $emptyCounts = Measure-AzlSonarStepTree -Tree @()
    return [ordered]@{
        cluster           = $Config.clusterName
        resourceGroup     = $Config.resourceGroup
        mode              = $null
        provisioningState = $null
        phase             = $phase
        activePhase       = $phase
        provisioning      = [ordered]@{ manualInstall = [bool](Test-AzlSonarManualInstall -Config $Config -Route $route); route = $route; routeSource = $(if ($route) { 'config' } else { 'auto' }); phase = $phase; status = 'notstarted'; readyForValidate = $false; ztpComplete = $false; nextStep = $null; nodes = @() }
        monitor           = [string](Get-AzlSonarMember $Config 'monitor' 'Auto')
        clusterResource   = Get-AzlSonarClusterObject -Config $Config -Resource $null
        discovery         = Get-AzlSonarDiscoveryState -Config $Config -Cache $DiscoveryCache
        osConfiguration   = Get-AzlSonarOsConfigurationState -Store $null -Config $Config -ExpectedRoute $(if ($route) { $route } else { '' })
        arm               = Get-AzlSonarArmState -Store $null -Config $Config
        verification      = Get-AzlSonarVerificationState -Store $VerificationEvents -Config $Config
        postDeployment    = Get-AzlSonarPostDeploymentSection -Config $Config -Store $PostDeploymentEvents
        extensions        = [ordered]@{ shown = $false; status = 'notstarted'; nodes = @() }
        validation        = [ordered]@{ status = 'notstarted'; tree = @(); counts = $emptyCounts }
        deployment        = [ordered]@{ status = 'notstarted'; tree = @(); counts = (Measure-AzlSonarStepTree -Tree @()) }
        nodes             = @($nodes)
        edgeMachines      = @()
        current           = [ordered]@{ phase = $phase; stepPath = @(); stepNames = @(); stepName = $null; stepId = $null; status = $null }
        warnings          = @()
        pollError         = $null
        polledAt          = $null
    }
}

function Get-AzlSonarDeploymentState {
    <#
    .SYNOPSIS
        Reads the deployment state of an Azure Local instance from Azure (read-only) and normalises it.
    .DESCRIPTION
        GETs deploymentSettings/default (validation and deployment step trees, mode, provisioning state), the edge
        machines of the resource group with their ProvisionOs job (simplified machine provisioning; skipped when
        provisioningRoute is oem-image) and the Arc machine of every node. On the OEM image route the arc-registration
        entry of each node also shows what the node itself reports (OS image update and bootstrap, from -NodeProbe,
        which the node probe fills; see ConvertTo-AzlSonarOemNode); once a validation or deployment exists, each Arc
        machine's mandatory extensions are read into the separate extensions group (they install during Validate).
        Uses Invoke-AzRestMethod with the signed-in Az PowerShell context. Never writes to Azure.
        A 404 on deploymentSettings is not an error: the machines are still being prepared.
        The route: provisioningRoute simplified or oem-image as configured; auto picks simplified when edge machines
        for the configured nodes exist, else oem-image. The phase: deployment > validation > provisioning (simplified)
        or arc-registration (OEM image). On the OEM image route provisioning.readyForValidate is true when every node
        is Registered and no validation has started yet; it is always false on the simplified route. There, with a ZTP
        event file, provisioning.ztpComplete is true when every machine is Provisioned, its ZTP Network step succeeded
        and its Restore step succeeded or is not applicable: ZTP is done and OS configuration comes next, named in
        provisioning.nextStep { name, guide }.
    .PARAMETER OsConfigEvents
        With osConfigEventsPath: the OS configuration events per node (Shared.OsConfigEvents). They become the osConfiguration
        object of the state (the mode between Provisioning and Validate). With events from a node reached over Arc Run Command,
        the run commands of its Arc machine are read (read-only GET) to show their state and flag one stuck in Creating.
    .PARAMETER ZtpStages
        Simplified route with ztpEventsPath: the Device and Network events per node (Shared.ZtpStages,
        Add-AzlSonarZtpStageEvent).
    .PARAMETER Config
        A config object from Read-AzlSonarConfig.
    .PARAMETER ConfigPath
        Path to a config file (read with Read-AzlSonarConfig).
    .PARAMETER Now
        The poll time (UTC); used for polledAt and running-step durations. Defaults to now.
    .PARAMETER NodeProbe
        OEM image route: the node probe records by node name (Shared.NodeProbe; Update-AzlSonarNodeProbeEntry shape).
    .PARAMETER Secret
        Exact secret values to mask in the text the nodes report.
    .EXAMPLE
        Get-AzlSonarDeploymentState -ConfigPath ./config/clus01.json | ConvertTo-Json -Depth 20
    .OUTPUTS
        Ordered dictionary: cluster, resourceGroup, mode, provisioningState, phase, activePhase, discovery{configured,status,state,nodes[]},
        provisioning{manualInstall,route,routeSource,phase,status,readyForValidate,ztpComplete,nextStep,nodes[]}, osConfiguration{configured,status,state,ready,run,nodesTotal,nodesConverged,wipe,nodes[]}, extensions{shown,status,nodes[]},
        validation{status,tree,counts},
        deployment{status,tree,counts}, nodes[], edgeMachines[], current{phase,stepPath(ids),stepNames,stepName,stepId,status},
        warnings[], pollError, polledAt.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Config')]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Config', Position = 0)]
        [object]$Config,

        [Parameter(Mandatory, ParameterSetName = 'Path')]
        [string]$ConfigPath,

        [datetime]$Now = [datetime]::UtcNow,

        [AllowNull()]
        [System.Collections.IDictionary]$NodeProbe,

        # azurelocal-ztp Device and Network events per node (Add-AzlSonarZtpStageEvent). Used when the config follows a ZTP event file.
        [AllowNull()]
        [System.Collections.IDictionary]$ZtpStages,

        # OS configuration events per node (Shared.OsConfigEvents, Add-AzlSonarOsConfigEvent). Used when the config follows an OS configuration event file.
        [AllowNull()]
        [System.Collections.IDictionary]$OsConfigEvents,

        # ARM Validate and Deploy events (Shared.ArmEvents, Add-AzlSonarArmEvent). Used when the config follows an ARM event file.
        [AllowNull()]
        [System.Collections.IDictionary]$ArmEvents,
        # Pre-cluster verification gate events (Shared.VerificationEvents, Add-AzlSonarVerificationEvent). Used when the config follows the gate's event file.
        [AllowNull()]
        [System.Collections.IDictionary]$VerificationEvents,
        # The toolkit's solution update events (Shared.UpdateEvents, Add-AzlSonarUpdateEvent). Read by the Auto and Update monitors.
        [AllowNull()]
        [System.Collections.IDictionary]$UpdateEvents,
        # The toolkit's post-deployment events (Shared.PostDeploymentEvents, Add-AzlSonarPostDeploymentEvent). Read by the Auto and Deployment monitors.
        [AllowNull()]
        [System.Collections.IDictionary]$PostDeploymentEvents,
        # Shared.DiscoveryCache: the hardware discovery files already parsed (Get-AzlSonarDiscoveryState).
        [AllowNull()]
        [System.Collections.IDictionary]$DiscoveryCache,

        # Shared.LogAccount (the nodes that rejected the domain account) and the local account's name, for the account shown per node.
        [AllowNull()]
        [System.Collections.IDictionary]$LogAccount,

        [string]$LocalUserName = '',

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Secret = @(),

        # What the newest node log lines say (Get-AzlSonarLogHint): used to label an Azure state that lags behind the node.
        [AllowNull()]
        [System.Collections.IDictionary]$LogHint,

        # Shared.UpdateLocal: the update account, the last good read of the cluster's own update service and its breaker (NodeUpdate.ps1).
        [AllowNull()]
        [System.Collections.IDictionary]$UpdateContext
    )

    $ErrorActionPreference = 'Stop'
    if ($PSCmdlet.ParameterSetName -eq 'Path') { $Config = Read-AzlSonarConfig -Path $ConfigPath }
    $Now = $Now.ToUniversalTime()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $rgPath = Get-AzlSonarResourceGroupPath -Config $Config

    # A standalone Update monitor (-Monitor Update) follows a cluster that is already running: no deployment, provisioning or event file is read.
    if ((Get-AzlSonarMonitorPlan -Monitor ([string](Get-AzlSonarMember $Config 'monitor' 'Auto'))).monitor -eq 'Update') {
        $monitorState = Get-AzlSonarUpdateMonitorState -Config $Config -Now $Now -UpdateContext $UpdateContext
        # The toolkit's update events (K9, N7): the Update view comes from them when Azure reports no update run.
        $updateEvents = Get-AzlSonarUpdateEventSection -Config $Config -Store $UpdateEvents
        $monitorState['updateEvents'] = $updateEvents
        if ($null -ne $updateEvents -and $updateEvents.hasData) { $monitorState['update'] = Merge-AzlSonarUpdateEvent -Update $monitorState['update'] -Events $updateEvents }
        return $monitorState
    }

    $settingsPath = '{0}/providers/Microsoft.AzureStackHCI/clusters/{1}/deploymentSettings/default?api-version={2}' -f $rgPath, [uri]::EscapeDataString($Config.clusterName), $Config.apiVersion
    $settings = Invoke-AzlSonarArmGet -Path $settingsPath
    $fallback = [string](Get-AzlSonarMember $Config 'apiVersionFallback' '')
    if ($settings.StatusCode -eq 400 -and $settings.ErrorCode -in 'InvalidApiVersionParameter', 'NoRegisteredProviderFound' -and $fallback -and $fallback -ne $Config.apiVersion) {
        # The configured api-version is not served here (a preview that is not rolled out, or a new GA): try the fallback once.
        $retry = Invoke-AzlSonarArmGet -Path ($settingsPath -replace 'api-version=[^&]+$', "api-version=$fallback")
        if ($retry.StatusCode -ne 400) {
            $settings = $retry
            $warnings.Add("api-version $($Config.apiVersion) was not accepted for deploymentSettings; used $fallback. Set apiVersion in the config to stop this warning.")
        }
    }
    $properties = $null
    if ($settings.StatusCode -eq 200) {
        $properties = Get-AzlSonarMember $settings.Body 'properties'
    }
    elseif ($settings.StatusCode -eq 404) {
        $warnings.Add("deploymentSettings for $($Config.clusterName) not found yet (instance not created or deployment not started).")
    }
    else {
        throw "GET deploymentSettings for $($Config.clusterName) failed: $($settings.ErrorMessage)"
    }

    $validationObject = Get-AzlSonarMember $properties 'reportedProperties.validationStatus'
    $deploymentObject = Get-AzlSonarMember $properties 'reportedProperties.deploymentStatus'
    $validationTree = @(ConvertTo-AzlSonarStepTree -StatusObject $validationObject -Now $Now)
    $deploymentTree = @(ConvertTo-AzlSonarStepTree -StatusObject $deploymentObject -Now $Now)
    $validationStatus = Get-AzlSonarRollupStatus -RawStatus (Get-AzlSonarMember $validationObject 'status') -Tree $validationTree
    $deploymentStatus = Get-AzlSonarRollupStatus -RawStatus (Get-AzlSonarMember $deploymentObject 'status') -Tree $deploymentTree

    # Route: simplified machine provisioning (edge machines) or OEM image + Arc registration.
    $configuredRoute = [string](Get-AzlSonarMember $Config 'provisioningRoute' 'auto')
    $edgeMachines = @()
    if ($configuredRoute -ne 'oem-image') {
        $edgeMachines = @(Get-AzlSonarEdgeMachine -Config $Config -Now $Now -Warnings $warnings)
    }
    $route = $configuredRoute
    $routeSource = 'config'
    if ($configuredRoute -notin 'simplified', 'oem-image') {
        $routeSource = 'auto'
        $route = if (@($edgeMachines | Where-Object { $_.node }).Count -gt 0) { 'simplified' } else { 'oem-image' }
        if ($route -eq 'oem-image' -and $edgeMachines.Count -gt 0) {
            $warnings.Add("$($edgeMachines.Count) edge machine(s) in the resource group match no configured node; following the OEM image route. Set provisioningRoute to simplified, or name the nodes after the edge machines.")
        }
    }
    $provisioningPhase = if ($route -eq 'simplified') { 'provisioning' } else { 'arc-registration' }

    $targets = @(Resolve-AzlSonarArcTarget -Config $Config -Route $route -EdgeMachines $edgeMachines)
    $nodes = @(Get-AzlSonarArcMachineStatus -Config $Config -Target $targets -Warnings $warnings)

    # With a ZTP event file, a simplified-route machine is done only after azurelocal-ztp's Network and Restore stages.
    $ztpTracked = [bool][string](Get-AzlSonarMember $Config 'ztpEventsPath' '')
    $runFacts = if ($null -ne $ZtpStages -and $ZtpStages.Contains($script:AzlSonarZtpRunKey)) { $ZtpStages[$script:AzlSonarZtpRunKey] } else { $null }
    $restoreOver = $null -ne $runFacts -and $runFacts.Contains('Restore') -and [bool]$runFacts['Restore']
    $provisioningNodes = foreach ($node in $Config.nodes) {
        $arc = $null
        foreach ($n in $nodes) { if ($n.name -eq $node.name) { $arc = $n; break } }
        if ($route -eq 'simplified') {
            $edge = $null
            foreach ($machine in $edgeMachines) { if ($machine.node -eq $node.name) { $edge = $machine; break } }
            $stages = if ($null -ne $ZtpStages -and $ZtpStages.Contains($node.name)) { $ZtpStages[$node.name] } else { $null }
            $deviceEvents = if ($null -ne $stages -and $stages.Contains('Device')) { @($stages['Device']) } else { @() }
            $networkEvents = if ($null -ne $stages -and $stages.Contains('Network')) { @($stages['Network']) } else { @() }
            $restoreEvents = if ($null -ne $stages -and $stages.Contains('Restore')) { @($stages['Restore']) } else { @() }
            $sbeEvents = if ($null -ne $runFacts -and $runFacts.Contains('SbeEvents')) { @($runFacts['SbeEvents']) } else { @() }
            ConvertTo-AzlSonarSimplifiedNode -Node $node -Edge $edge -Arc $arc -Now $Now -ZtpTracked:$ztpTracked -DeviceEvents $deviceEvents -NetworkEvents $networkEvents -RestoreEvents $restoreEvents -RestoreOver:$restoreOver -SbeEvents $sbeEvents
        }
        else {
            $probe = if ($null -ne $NodeProbe -and $NodeProbe.Contains($node.name)) { $NodeProbe[$node.name] } else { $null }
            ConvertTo-AzlSonarOemNode -Node $node -Arc $arc -Probe $probe -Secret $Secret -Now $Now
        }
    }
    $provisioningNodes = @($provisioningNodes)
    $provisioningStatus = Get-AzlSonarProvisioningRollup -Nodes $provisioningNodes
    $clusterStarted = $validationTree.Count -gt 0 -or $deploymentTree.Count -gt 0
    # ztpComplete: every machine Provisioned with its management address on the management NIC and its final BIOS values
    # (restored, or none to restore). The next step is OS configuration, not Validate, so readyForValidate stays false on
    # the simplified route (OEM image route only). The page links nextStep.guide; the URL comes from here because the web
    # files carry no URL.
    $ztpComplete = $route -eq 'simplified' -and $ztpTracked -and $provisioningNodes.Count -gt 0 -and @($provisioningNodes | Where-Object { $null -ne $_['ztp'] -and $_['ztp'].complete }).Count -eq $provisioningNodes.Count
    $ztpNodeNames = if ($null -ne $ZtpStages) { @($ZtpStages.Keys | Where-Object { $_ -ne $script:AzlSonarZtpRunKey }) } else { @() }
    $runCommands = if ($null -ne $OsConfigEvents -and [bool][string](Get-AzlSonarMember $Config 'osConfigEventsPath' '')) {
        Get-AzlSonarOsConfigRunCommandMap -Store $OsConfigEvents -ArcNode $nodes -Warnings $warnings -Now $Now
    } else { @{} }
    $osConfiguration = Get-AzlSonarOsConfigurationState -Store $OsConfigEvents -Config $Config -ExpectedRoute $route -ZtpNode $ztpNodeNames -RunCommand $runCommands -LogAccount $LogAccount -LocalUserName $LocalUserName
    $arm = Get-AzlSonarArmState -Store $ArmEvents -Config $Config -Now $Now
    $verification = Get-AzlSonarVerificationState -Store $VerificationEvents -Config $Config -Now $Now
    $postDeployment = Get-AzlSonarPostDeploymentSection -Config $Config -Store $PostDeploymentEvents
    $nextStep = if ($ztpComplete) { [ordered]@{ name = 'OS configuration'; guide = $script:AzlSonarOsConfigurationGuide } } else { $null }
    $readyForValidate = $route -eq 'oem-image' -and $provisioningStatus -eq 'success' -and -not $clusterStarted

    # OEM image route: the mandatory extensions install during cluster Validate, so they are read only from then on.
    $extensionsSection = [ordered]@{ shown = $false; status = 'notstarted'; nodes = @() }
    if ($route -eq 'oem-image' -and $clusterStarted) {
        $extensionNodes = foreach ($node in $Config.nodes) {
            $arc = $null
            foreach ($n in $nodes) { if ($n.name -eq $node.name) { $arc = $n; break } }
            $extensions = if ($null -ne $arc -and $arc.arcStatus -notin 'NotFound', 'Unknown') {
                @(Get-AzlSonarArcExtension -ArcMachineResourceId $arc.arcMachineResourceId -ArcMachineName $arc.arcMachineName -Warnings $warnings)
            }
            else {
                @(foreach ($name in $script:AzlSonarMandatoryExtensions) { [ordered]@{ name = $name; present = $false; rawStatus = $null; status = 'notstarted'; message = $null; start = $null; end = $null } })
            }
            ConvertTo-AzlSonarExtensionNode -Node $node -Arc $arc -Extensions $extensions -Now $Now
        }
        $extensionNodes = @($extensionNodes)
        $extensionsSection = [ordered]@{ shown = $true; status = (Get-AzlSonarProvisioningRollup -Nodes $extensionNodes); nodes = $extensionNodes }
    }

    # Keep the job's raw status objects out of the state (they are already converted into trees).
    $edgeOut = foreach ($machine in $edgeMachines) {
        $copy = [ordered]@{}
        foreach ($key in $machine.Keys) { if ($key -notin 'lifecycleStages', 'extensions') { $copy[$key] = $machine[$key] } }
        $job = [ordered]@{}
        foreach ($key in $machine.provisionOsJob.Keys) { $job[$key] = $machine.provisionOsJob[$key] }
        foreach ($kind in 'validation', 'deployment') { $job[$kind] = [ordered]@{ status = $job[$kind].status; tree = $job[$kind].tree } }
        $copy.provisionOsJob = $job
        $copy
    }

    $phaseInfo = Get-AzlSonarPhase -ValidationTree $validationTree -ValidationStatus $validationStatus -DeploymentTree $deploymentTree -DeploymentStatus $deploymentStatus -ProvisioningPhase $provisioningPhase -ProvisioningStatus $provisioningStatus
    $active = $phaseInfo.activePhase
    $current = switch ($active) {
        'deployment' { Get-AzlSonarCurrentStep -Tree $deploymentTree -Phase 'deployment' }
        'validation' { Get-AzlSonarCurrentStep -Tree $validationTree -Phase 'validation' }
        default {
            # Provisioning or Arc registration: one synthetic parent per node so stepPath starts with the node name.
            $machineTree = foreach ($p in $provisioningNodes) {
                if (@($p.tree).Count -gt 0) {
                    [ordered]@{ id = $p.name; name = $p.name; status = 'notstarted'; start = $null; end = $null; children = @($p.tree) }
                }
            }
            Get-AzlSonarCurrentStep -Tree @($machineTree) -Phase $active
        }
    }

    # Azure lag and the Environment Checker stage (gap 4), and the update track (gap 5). All read-only and best effort.
    $modeValue = Get-AzlSonarMember $properties 'deploymentMode'
    $provisioningStateValue = Get-AzlSonarMember $properties 'provisioningState'
    # The cluster card (Validate, Deployment, Update, Add node, Repair): the cluster resource is read once a deployment settings object
    # exists (it is a child of the cluster, so the cluster exists too); before that the cluster does not exist yet.
    $clusterPlan = Get-AzlSonarMonitorPlan -Monitor ([string](Get-AzlSonarMember $Config 'monitor' 'Auto'))
    $clusterResource = if ($clusterPlan.cluster -and $null -ne $properties) { Get-AzlSonarClusterResource -Config $Config } else { $null }
    $clusterState = if ($clusterPlan.cluster) { Get-AzlSonarClusterObject -Config $Config -Resource $clusterResource -DeploymentState ([string]$provisioningStateValue) -DeploymentMode ([string]$modeValue) -SettingsMissing:($null -eq $properties) } else { Get-AzlSonarClusterObject -Config $Config -Resource $null }
    foreach ($profileWarning in @((Get-AzlSonarDeploymentProfile -Config $Config).warnings)) { $warnings.Add([string]$profileWarning) }
    $armDeployment = if ($provisioningStateValue -ne 'Succeeded') { Get-AzlSonarRunningArmDeployment -Config $Config } else { $null }
    $lag = Get-AzlSonarLagStatus -Mode $modeValue -DeploymentTree $deploymentTree -ProvisioningState $provisioningStateValue -SettingsModifiedAt ([string](Get-AzlSonarMember $settings.Body 'systemData.lastModifiedAt' '')) -LogHint $LogHint -ArmDeployment $armDeployment -Now $Now
    # The newest source wins: a deployment submitted by hand and still running makes an older toolkit run stale (issue 191).
    if ($null -ne $armDeployment) { $arm = Get-AzlSonarArmState -Store $ArmEvents -Config $Config -Now $Now -AzureDeployment $armDeployment }
    $environmentChecker = Get-AzlSonarEnvironmentCheckerStage -Mode $modeValue -DeploymentTree $deploymentTree -DeploymentStatus $deploymentStatus -ProvisioningState $provisioningStateValue -LogHint $LogHint
    if ($lag.detected -and $lag.kind -eq 'deploy-not-reported') {
        # Azure has no step yet: show the role:interface that runs on the seed node as the live step, marked as read from the node log.
        $current = [ordered]@{ phase = 'deployment'; stepPath = @(); stepNames = @($lag.nodeStep); stepName = [string]$lag.nodeStep; stepId = $null; status = 'running'; source = 'node log' }
    }
    $trackSetting = ([string](Get-AzlSonarMember $Config 'track' 'auto')).ToLowerInvariant()
    $updateSetting = ([string](Get-AzlSonarMember $Config 'updateTrack' 'auto')).ToLowerInvariant()
    $update = $null
    $phaseOut = $phaseInfo.phase
    $activeOut = $active
    if ($updateSetting -ne 'off' -and ($phaseInfo.phase -eq 'done' -or $trackSetting -eq 'update')) {
        $update = Get-AzlSonarUpdateState -Config $Config -Now $Now -Warnings $warnings -UpdateContext $UpdateContext
        $move = Resolve-AzlSonarUpdatePhase -Update $update -Phase $phaseOut -ActivePhase $activeOut -DeploymentEnd (Get-AzlSonarTreeEnd -Tree $deploymentTree) -Now $Now
        if ($move.follow) {
            $phaseOut = $move.phase
            $activeOut = $move.activePhase
            $current = Get-AzlSonarCurrentStep -Tree @($update.tree) -Phase 'update'
        }
    }
    # add-node and repair have no resource of their own in the REST reference: the track is declared in the config and
    # Sonar follows the Arc machines and the node log (guidance card, phase label); unverified against a live run.
    if ($trackSetting -in 'add-node', 'repair' -and $phaseOut -eq 'done') {
        $phaseOut = $trackSetting
        $activeOut = $trackSetting
    }
    # The toolkit's update events (Auto and Update): the Update view comes from them when Azure reports no update run.
    $updateEvents = Get-AzlSonarUpdateEventSection -Config $Config -Store $UpdateEvents
    if ($null -ne $updateEvents -and $updateEvents.hasData) { $update = Merge-AzlSonarUpdateEvent -Update $update -Events $updateEvents }

    return [ordered]@{
        cluster           = $Config.clusterName
        resourceGroup     = $Config.resourceGroup
        mode              = $modeValue
        provisioningState = $provisioningStateValue
        phase             = $phaseOut
        activePhase       = $activeOut
        provisioning      = [ordered]@{ manualInstall = [bool](Test-AzlSonarManualInstall -Config $Config -Route $route); route = $route; routeSource = $routeSource; phase = $provisioningPhase; status = $provisioningStatus; readyForValidate = $readyForValidate; ztpComplete = $ztpComplete; nextStep = $nextStep; nodes = $provisioningNodes }
        monitor           = [string](Get-AzlSonarMember $Config 'monitor' 'Auto')
        clusterResource   = $clusterState
        discovery         = Get-AzlSonarDiscoveryState -Config $Config -Cache $DiscoveryCache
        osConfiguration   = $osConfiguration
        arm               = $arm
        verification      = $verification
        postDeployment    = $postDeployment
        extensions        = $extensionsSection
        validation        = [ordered]@{ status = $validationStatus; tree = $validationTree; counts = (Measure-AzlSonarStepTree -Tree $validationTree) }
        deployment        = [ordered]@{ status = $deploymentStatus; tree = $deploymentTree; counts = (Measure-AzlSonarStepTree -Tree $deploymentTree) }
        nodes             = $nodes
        edgeMachines      = @($edgeOut)
        update            = $update
        updateEvents      = $updateEvents
        track             = $trackSetting
        lag               = $lag
        environmentChecker = $environmentChecker
        current           = $current
        warnings          = $warnings.ToArray()
        pollError         = $null
        polledAt          = Format-AzlSonarDate $Now
    }
}

function Publish-AzlSonarState {
    <#
    .SYNOPSIS
        Stores a state in the shared table (as JSON), bumps the version and adds it to the timeline when it changed.
    .DESCRIPTION
        The timeline keeps a snapshot only when something other than polledAt and running-step durations changed,
        so a long deployment does not fill memory with identical snapshots. At most TimelineMax (5000) snapshots are
        kept; older ones are dropped and counted in TimelineDropped (reported in the export metadata). The latest
        state is always kept separately (StateJson), so it is never lost to the cap.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Shared,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$State
    )

    $json = ConvertTo-AzlSonarJson $State
    $key = $json -replace '"(polledAt|readAt)":(null|"[^"]*")', '' -replace '"(durationSeconds|elapsedSeconds|ageSeconds|lagMinutes)":\d+', ''
    [System.Threading.Monitor]::Enter($Shared.Lock)
    try {
        if ($key -ne $Shared.LastStateKey) {
            $Shared.Timeline.Add($json)
            while ($Shared.Timeline.Count -gt $Shared.TimelineMax) {
                $Shared.Timeline.RemoveAt(0)
                if ($Shared.Contains('TimelineDropped')) { $Shared.TimelineDropped = [long]$Shared.TimelineDropped + 1 }
            }
            $Shared.LastStateKey = $key
        }
        $Shared.State = $State
        $Shared.StateJson = $json
        $Shared.StateVersion = [long]$Shared.StateVersion + 1
    }
    finally {
        [System.Threading.Monitor]::Exit($Shared.Lock)
    }
}

function Add-AzlSonarEventSection {
    <#
    .SYNOPSIS
        Rebuilds the sections that come from the toolkit's event files and the discovery files (osConfiguration, arm,
        verification, discovery) into a state, from the shared stores. No Azure call.
    .DESCRIPTION
        Used when an Azure poll fails: the previous state keeps its Azure-derived sections (step trees, machines, update)
        while these sections still follow their files, so a monitor with no Azure context shows the OS configuration run,
        the ARM Validate and Deploy events and the gate as they arrive. The route is the one the previous state named (or
        the configured one); the Arc run commands, which come from Azure, are left out.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$State,

        [Parameter(Mandatory)]
        [object]$Config,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Shared,

        [datetime]$Now = [datetime]::UtcNow
    )

    $stores = $Shared
    $get = { param($name) if ($stores.Contains($name)) { $stores[$name] } else { $null } }
    $route = ''
    $provisioning = if ($State.Contains('provisioning')) { $State['provisioning'] } else { $null }
    if ($null -ne $provisioning) { $route = [string](Get-AzlSonarMember $provisioning 'route' '') }
    if ($route -notin 'simplified', 'oem-image') {
        $configured = [string](Get-AzlSonarMember $Config 'provisioningRoute' 'auto')
        $route = if ($configured -in 'simplified', 'oem-image') { $configured } else { '' }
    }
    $ztpStages = & $get 'ZtpStages'
    $ztpNodeNames = if ($null -ne $ztpStages) { [string[]]@($ztpStages.Keys | Where-Object { $_ -ne $script:AzlSonarZtpRunKey }) } else { [string[]]@() }
    $localName = [string](& $get 'LocalUserName')
    $State['osConfiguration'] = Get-AzlSonarOsConfigurationState -Store (& $get 'OsConfigEvents') -Config $Config -ExpectedRoute $route -ZtpNode $ztpNodeNames -RunCommand @{} -LogAccount (& $get 'LogAccount') -LocalUserName $localName
    # The deployment running in Azure was read by the Azure poll and rides in the previous arm object; keep comparing against it.
    $previousAzure = $null
    if ($State.Contains('arm') -and $State['arm'] -is [System.Collections.IDictionary] -and $State['arm'].Contains('azureDeployment') -and $State['arm']['azureDeployment'] -is [System.Collections.IDictionary]) {
        $held = $State['arm']['azureDeployment']
        $previousAzure = @{ name = [string]$held['name']; timestamp = $held['timestamp']; mode = [string]$held['mode'] }
    }
    $State['arm'] = Get-AzlSonarArmState -Store (& $get 'ArmEvents') -Config $Config -Now $Now -AzureDeployment $previousAzure
    $State['verification'] = Get-AzlSonarVerificationState -Store (& $get 'VerificationEvents') -Config $Config -Now $Now
    $State['postDeployment'] = Get-AzlSonarPostDeploymentSection -Config $Config -Store (& $get 'PostDeploymentEvents')
    $State['discovery'] = Get-AzlSonarDiscoveryState -Config $Config -Cache (& $get 'DiscoveryCache') -Now $Now
    # The update events: the previous update object keeps Azure's track when it had one, else it is built from the events again.
    $updateEvents = Get-AzlSonarUpdateEventSection -Config $Config -Store (& $get 'UpdateEvents')
    $State['updateEvents'] = $updateEvents
    if ($null -ne $updateEvents -and $updateEvents.hasData) {
        $current = if ($State.Contains('update')) { $State['update'] } else { $null }
        $State['update'] = Merge-AzlSonarUpdateEvent -Update $current -Events $updateEvents
    }
}

function Get-AzlSonarUpdateEventSection {
    <#
    .SYNOPSIS
        The updateEvents object of the state (the toolkit's update-events.jsonl, Get-AzlSonarUpdateEventState) for the Auto and
        Update monitors, or $null for any other monitor. No Azure call.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Config,
        [AllowNull()][System.Collections.IDictionary]$Store
    )

    if (-not (Get-AzlSonarMonitorPlan -Monitor ([string](Get-AzlSonarMember $Config 'monitor' 'Auto'))).updateEvents) { return $null }
    return (Get-AzlSonarUpdateEventState -Store $Store -Config $Config)
}

function Invoke-AzlSonarPollerLoop {
    <#
    .SYNOPSIS
        Background loop: polls Azure every pollSeconds and publishes the state until the shared stop flag is set.
    .DESCRIPTION
        The node probe records (Shared.NodeProbe, OEM image route) and the secrets to mask (Shared.Redact) are passed
        to Get-AzlSonarDeploymentState on every poll.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Shared,

        [Parameter(Mandatory)]
        [object]$Config
    )

    while (-not $Shared.Stop) {
        try {
            $probe = if ($Shared.Contains('NodeProbe')) { $Shared['NodeProbe'] } else { $null }
            $secret = if ($Shared.Contains('Redact')) { [object[]]@($Shared['Redact'] | Where-Object { $_ }) } else { [object[]]@() }
            $hint = try { Get-AzlSonarLogHint -Shared $Shared } catch { $null }
            $ztpStages = if ($Shared.Contains('ZtpStages')) { $Shared['ZtpStages'] } else { $null }
            $osEvents = if ($Shared.Contains('OsConfigEvents')) { $Shared['OsConfigEvents'] } else { $null }
            $armEvents = if ($Shared.Contains('ArmEvents')) { $Shared['ArmEvents'] } else { $null }
            $verificationEvents = if ($Shared.Contains('VerificationEvents')) { $Shared['VerificationEvents'] } else { $null }
            $updateEvents = if ($Shared.Contains('UpdateEvents')) { $Shared['UpdateEvents'] } else { $null }
            $postDeploymentEvents = if ($Shared.Contains('PostDeploymentEvents')) { $Shared['PostDeploymentEvents'] } else { $null }
            $logAccount = if ($Shared.Contains('LogAccount')) { $Shared['LogAccount'] } else { $null }
            $localName = if ($Shared.Contains('LocalUserName')) { [string]$Shared['LocalUserName'] } else { '' }
            $updateContext = if ($Shared.Contains('UpdateLocal')) { $Shared['UpdateLocal'] } else { $null }
            $discoveryCache = if ($Shared.Contains('DiscoveryCache')) { $Shared['DiscoveryCache'] } else { $null }
            # The Discovery monitor reads the discovery files only: no Azure call, no sign-in, no node.
            # The Update monitor with no Azure sign-in (azureConnected false, set at start) follows the toolkit's update events only.
            $pollPlan = Get-AzlSonarMonitorPlan -Monitor ([string](Get-AzlSonarMember $Config 'monitor' 'Auto')) -AzureOffline:(-not [bool](Get-AzlSonarMember $Config 'azureConnected' $true))
            $state = if ($pollPlan.monitor -eq 'Update' -and -not $pollPlan.azure) { Get-AzlSonarUpdateOfflineState -Config $Config -UpdateEvents $updateEvents } elseif ($pollPlan.monitor -eq 'Deployment' -and -not $pollPlan.azure) { Get-AzlSonarPostDeploymentOfflineState -Config $Config -PostDeploymentEvents $postDeploymentEvents -ArmEvents $armEvents } elseif (-not $pollPlan.azure) { Get-AzlSonarInitialState -Config $Config -DiscoveryCache $discoveryCache -VerificationEvents $verificationEvents -PostDeploymentEvents $postDeploymentEvents } else {
            Get-AzlSonarDeploymentState -Config $Config -NodeProbe $probe -Secret $secret -LogHint $hint -ZtpStages $ztpStages -OsConfigEvents $osEvents -ArmEvents $armEvents -VerificationEvents $verificationEvents -UpdateEvents $updateEvents -PostDeploymentEvents $postDeploymentEvents -DiscoveryCache $discoveryCache -LogAccount $logAccount -LocalUserName $localName -UpdateContext $updateContext }
            Publish-AzlSonarState -Shared $Shared -State $state
            try { Register-AzlSonarUpdateRedaction -Shared $Shared } catch { Write-Verbose "Update account redaction: $($_.Exception.Message)" }
        }
        catch {
            $pollError = $_.Exception.Message
            $previous = $Shared.State
            $state = [ordered]@{}
            if ($null -eq $previous) { $previous = Get-AzlSonarInitialState -Config $Config }
            foreach ($key in $previous.Keys) { $state[$key] = $previous[$key] }
            # The event-file sections never depend on Azure: a failed poll keeps only the Azure-derived sections of the
            # previous state and rebuilds OS configuration, ARM, verification and discovery from their stores.
            try { Add-AzlSonarEventSection -State $state -Config $Config -Shared $Shared }
            catch { Write-Verbose "Event sections after a failed poll: $($_.Exception.Message)" }
            $state.pollError = [ordered]@{ message = $pollError; at = Format-AzlSonarDate ([datetime]::UtcNow) }
            Publish-AzlSonarState -Shared $Shared -State $state
        }
        # With no Azure call to pace, the events-only Update view follows its file as fast as the file loop reads it (2 seconds).
        $eventsOnly = (Get-AzlSonarMonitorName -Value ([string](Get-AzlSonarMember $Config 'monitor' 'Auto'))) -in 'Update', 'Deployment' -and -not [bool](Get-AzlSonarMember $Config 'azureConnected' $true)
        Wait-AzlSonarInterval -Shared $Shared -Seconds $(if ($eventsOnly) { [Math]::Min([double]$Config.pollSeconds, 2) } else { $Config.pollSeconds })
    }
}
