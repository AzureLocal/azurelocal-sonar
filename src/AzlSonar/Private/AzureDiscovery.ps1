Set-StrictMode -Version Latest

# S-21 and S-22: find the Azure Local deployment from Azure itself, with no config file (Start-AzlSonar.ps1 -Discover).
# Read-only: ARM GETs through the signed-in Az context (cluster resources, their deploymentSettings, and the Arc machines of a
# resource group). The deployment can have been started by hand (Azure CLI, the portal, an ARM template) or by the toolkit
# scripts: Azure is the source, so both look the same. The toolkit's event files are then read from the toolkit's default events
# folder, so a toolkit run adds its own steps and checks when it writes there.
# Behaviour built from the ARM reference only: unverified against a live run (plan item S-22).

$script:AzlSonarDiscoveryApiVersions = @('2026-10-01', '2025-10-01')
# provisioningState values that mean the deployment settings resource is finished.
$script:AzlSonarDeploymentTerminalStates = @('Succeeded', 'Failed', 'Canceled', 'Cancelled')
$script:AzlSonarDiscoveryMaxClusters = 200

function ConvertTo-AzlSonarDiscoveredDeployment {
    <#
    .SYNOPSIS
        One cluster resource and its deploymentSettings (either may be $null) as a discovered deployment. Pure.
    .OUTPUTS
        { SubscriptionId, ResourceGroup, ClusterName, State, StateText, Active, Modified, Nodes[] }
        Nodes are host names taken from deploymentSettings.arcNodeResourceIds, else the cluster's reported nodes.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ClusterId,
        [AllowNull()][object]$Settings,
        [AllowNull()][object]$Cluster
    )

    if ($ClusterId -notmatch '^/subscriptions/(?<sub>[^/?#\s]+)/resourceGroups/(?<rg>[^/?#\s]+)/providers/Microsoft\.AzureStackHCI/clusters/(?<name>[^/?#\s]+)$') {
        throw 'The cluster resource id is not an Azure Local cluster id.'
    }
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($id in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $Settings 'properties.arcNodeResourceIds'))) {
        $leaf = ([string]$id).TrimEnd('/').Split('/')[-1]
        if ($leaf -and $leaf -notmatch '[\\?#\s]' -and -not $names.Contains($leaf)) { $names.Add($leaf) }
    }
    if ($names.Count -eq 0) {
        foreach ($node in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $Cluster 'properties.reportedProperties.nodes'))) {
            $n = [string](Get-AzlSonarMember $node 'name' '')
            if ($n -and $n -notmatch '[/\\?#\s]' -and -not $names.Contains($n)) { $names.Add($n) }
        }
    }
    $state = [string](Get-AzlSonarMember $Settings 'properties.provisioningState' '')
    $validation = [string](Get-AzlSonarMember $Settings 'properties.reportedProperties.validationStatus.status' '')
    $deployment = [string](Get-AzlSonarMember $Settings 'properties.reportedProperties.deploymentStatus.status' '')
    $hasSettings = $null -ne $Settings
    $active = $hasSettings -and ($state -notin $script:AzlSonarDeploymentTerminalStates -or $validation -eq 'InProgress' -or $deployment -eq 'InProgress')
    $modified = [string](Get-AzlSonarMember $Settings 'systemData.lastModifiedAt' '')
    $text = if (-not $hasSettings) { 'no deployment submitted yet' } elseif ($active) { 'deploying now' } elseif ($state) { "last deployment: $state" } else { 'deployment settings found' }
    return [pscustomobject]@{
        SubscriptionId = $Matches['sub'].ToLowerInvariant()
        ResourceGroup  = $Matches['rg']
        ClusterName    = $Matches['name']
        State          = $state
        StateText      = $text
        Active         = [bool]$active
        Modified       = $modified
        Nodes          = $names.ToArray()
    }
}

function Select-AzlSonarDiscoveredDeployment {
    <#
    .SYNOPSIS
        Picks the deployment to follow from the discovered ones. Pure.
    .DESCRIPTION
        One cluster: that one. Several: the one deploying right now (the newest when more than one); when none is, the newest
        deployment settings change only when exactly one cluster has settings; otherwise it throws and lists the candidates
        (cluster and resource group names only) so the operator can say which with a config file.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object[]]$Deployment)

    $all = @($Deployment | Where-Object { $null -ne $_ })
    if ($all.Count -eq 0) {
        throw 'No Azure Local cluster resource was found in the subscriptions this account can read. The cluster resource exists once the Arc registration and the cluster resource step are done; start Sonar again then, or use -InfrastructureFile or -ConfigPath.'
    }
    if ($all.Count -eq 1) { return $all[0] }
    $active = @($all | Where-Object { $_.Active } | Sort-Object -Property @{ Expression = { $_.Modified }; Descending = $true })
    if ($active.Count -ge 1) { return $active[0] }
    $withSettings = @($all | Where-Object { $_.State })
    if ($withSettings.Count -eq 1) { return $withSettings[0] }
    $list = ($all | Sort-Object -Property ClusterName | ForEach-Object { "$($_.ClusterName) (resource group $($_.ResourceGroup); $($_.StateText))" }) -join '; '
    throw "More than one Azure Local cluster was found and none is deploying right now: $list. Start Sonar with -InfrastructureFile or -ConfigPath for the one you want."
}

function New-AzlSonarDiscoveredConfigJson {
    <#
    .SYNOPSIS
        The Sonar config (JSON text, for Read-AzlSonarConfig -Json) for a discovered deployment. Pure.
    .DESCRIPTION
        Route auto, identity model LocalIdentity, no log account stored (credential.source parameter: the log tailer uses the
        -Credential given or the current Windows identity, and never prompts). A node's address is its host name. The toolkit's
        default events folder supplies the event-file paths. Nothing here is a secret.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Returns JSON text only; changes nothing.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Deployment)

    $nodes = @($Deployment.Nodes | ForEach-Object { [ordered]@{ name = $_; address = $_ } })
    if ($nodes.Count -eq 0) { throw "No machines were found for cluster '$($Deployment.ClusterName)' in Azure yet. Arc-register the machines first, or use -InfrastructureFile or -ConfigPath." }
    $nodes[0]['seed'] = $true
    $events = Get-AzlSonarEventsDirectory -Tree $null -ClusterName $Deployment.ClusterName
    $config = [ordered]@{
        subscriptionId     = $Deployment.SubscriptionId
        resourceGroup      = $Deployment.ResourceGroup
        clusterName        = $Deployment.ClusterName
        provisioningRoute  = 'auto'
        identityModel      = 'LocalIdentity'
        nodes              = $nodes
        osConfigEventsPath = Join-Path -Path $events -ChildPath 'os-configuration-events.jsonl'
        armEventsPath      = Join-Path -Path $events -ChildPath 'arm-deployment-events.jsonl'
        updateEventsPath   = Join-Path -Path $events -ChildPath 'update-events.jsonl'
        credential         = [ordered]@{ source = 'parameter' }
    }
    return (ConvertTo-Json -InputObject $config -Depth 8)
}

function Invoke-AzlSonarDiscoveryGet {
    # A GET that tries the GA api-version, then the previous one. Returns the first answer below 400, else the last answer.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $answer = $null
    foreach ($version in $script:AzlSonarDiscoveryApiVersions) {
        $sep = if ($Path.Contains('?')) { '&' } else { '?' }
        $answer = Invoke-AzlSonarArmGet -Path ($Path + $sep + 'api-version=' + $version)
        if ($answer.StatusCode -lt 400) { return $answer }
        if ($answer.StatusCode -notin 400, 404 -or $answer.ErrorCode -notmatch 'NoRegisteredProviderFound|InvalidApiVersionParameter|NoRegisteredResourceProviderFound') { return $answer }
    }
    return $answer
}

function Find-AzlSonarDeployment {
    <#
    .SYNOPSIS
        Every Azure Local cluster the signed-in account can read, with its deployment state. Read-only (GET only).
    .PARAMETER SubscriptionId
        Subscriptions to search; default: the ones the Az context can list, else the context's own subscription.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param([string[]]$SubscriptionId)

    if (-not $SubscriptionId) {
        $choice = Get-AzlSonarAzChoice
        $SubscriptionId = @($choice.Subscriptions | ForEach-Object { $_.Id })
        if ($SubscriptionId.Count -eq 0 -and $choice.SubscriptionId) { $SubscriptionId = @($choice.SubscriptionId) }
    }
    if (@($SubscriptionId).Count -eq 0) { throw 'No subscription is available in this Az context. Run Connect-AzAccount, and Set-AzContext if needed.' }
    $found = [System.Collections.Generic.List[object]]::new()
    foreach ($sub in $SubscriptionId) {
        $list = Invoke-AzlSonarDiscoveryGet -Path ('/subscriptions/{0}/providers/Microsoft.AzureStackHCI/clusters' -f [uri]::EscapeDataString($sub))
        if ($list.StatusCode -ge 400) { Write-Warning "Could not list Azure Local clusters in a subscription ($($list.ErrorMessage)); skipped."; continue }
        foreach ($cluster in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $list.Body 'value'))) {
            if ($found.Count -ge $script:AzlSonarDiscoveryMaxClusters) { break }
            $id = [string](Get-AzlSonarMember $cluster 'id' '')
            if ($id -notmatch '^/subscriptions/[^/?#\s]+/resourceGroups/[^/?#\s]+/providers/Microsoft\.AzureStackHCI/clusters/[^/?#\s]+$') { continue }
            $settings = Invoke-AzlSonarDiscoveryGet -Path ($id + '/deploymentSettings/default')
            $settingsBody = if ($settings.StatusCode -lt 400) { $settings.Body } else { $null }
            $item = ConvertTo-AzlSonarDiscoveredDeployment -ClusterId $id -Settings $settingsBody -Cluster $cluster
            if (@($item.Nodes).Count -eq 0) {
                # No node names in Azure yet: the Arc machines of the resource group (names only).
                $machines = Invoke-AzlSonarArmGet -Path ('/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.HybridCompute/machines?api-version={2}' -f [uri]::EscapeDataString($item.SubscriptionId), [uri]::EscapeDataString($item.ResourceGroup), $script:AzlSonarArcApiVersion)
                if ($machines.StatusCode -lt 400) {
                    $machineNames = [System.Collections.Generic.List[string]]::new()
                    foreach ($machine in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $machines.Body 'value'))) {
                        $machineName = [string](Get-AzlSonarMember $machine 'name' '')
                        if ($machineName -and $machineName -notmatch '[/\\?#\s]') { $machineNames.Add($machineName) }
                    }
                    $item.Nodes = $machineNames.ToArray()
                }
            }
            $found.Add($item)
        }
    }
    return $found.ToArray()
}
