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

function Get-AzlSonarPreferredAddress {
    <#
    .SYNOPSIS
        The first usable IPv4 address in a list (not loopback, not link-local, not 0.0.0.0), or '' when there is none. Pure.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object[]]$Candidate)

    foreach ($item in @($Candidate)) {
        $text = ([string]$item).Trim()
        $ip = $null
        if ([System.Net.IPAddress]::TryParse($text, [ref]$ip) -and $ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
            $bytes = $ip.GetAddressBytes()
            if ($bytes[0] -in 0, 127 -or ($bytes[0] -eq 169 -and $bytes[1] -eq 254)) { continue }
            return $ip.ToString()
        }
    }
    return ''
}

function ConvertTo-AzlSonarDiscoveredDeployment {
    <#
    .SYNOPSIS
        One cluster resource and its deploymentSettings (either may be $null) as a discovered deployment. Pure.
    .OUTPUTS
        { SubscriptionId, ResourceGroup, ClusterName, State, StateText, Active, Modified, Nodes[], Addresses }
        Nodes are host names taken from deploymentSettings.arcNodeResourceIds, else the cluster's reported nodes. Addresses maps a
        node name to the IPv4 address Azure reports for it (when it does).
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
    $namesFromSettings = $names.Count -gt 0
    $addresses = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    # The cluster's reported nodes: names (used when the settings name none) and, when Azure has them, IPv4 addresses.
    foreach ($node in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $Cluster 'properties.reportedProperties.nodes'))) {
        $n = [string](Get-AzlSonarMember $node 'name' '')
        if (-not $n -or $n -match '[/\\?#\s]') { continue }
        if (-not $namesFromSettings -and -not $names.Contains($n)) { $names.Add($n) }
        $ip = Get-AzlSonarPreferredAddress -Candidate (ConvertTo-AzlSonarArray (Get-AzlSonarMember $node 'ipv4Addresses'))
        if ($ip) { $addresses[$n] = $ip }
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
        Addresses      = $addresses
    }
}

function Select-AzlSonarDiscoveredDeployment {
    <#
    .SYNOPSIS
        Picks the deployment to follow from the discovered ones.
    .DESCRIPTION
        -ClusterName wins: that cluster (by name; more than one resource group with it is an error). Otherwise one cluster: that
        one. Several: the one deploying right now (the newest when more than one). When none is, and exactly one has deployment
        settings, that one. Otherwise the candidates are listed and, with -Ask in an interactive session, the user picks one by
        number; without it the function throws the list.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object[]]$Deployment, [string]$ClusterName, [switch]$Ask)

    $all = @($Deployment | Where-Object { $null -ne $_ })
    if ($all.Count -eq 0) {
        throw 'No Azure Local cluster resource was found in the subscriptions this account can read. The cluster resource exists once the Arc registration and the cluster resource step are done; start Sonar again then, or use -InfrastructureFile or -ConfigPath.'
    }
    if ($ClusterName) {
        $named = @($all | Where-Object { $_.ClusterName -ieq $ClusterName })
        if ($named.Count -eq 0) { throw "No Azure Local cluster named '$ClusterName' was found. Found: $((@($all | ForEach-Object { $_.ClusterName } | Sort-Object) -join ', '))." }
        if ($named.Count -gt 1) { throw "More than one cluster is named '$ClusterName' (resource groups: $((@($named | ForEach-Object { $_.ResourceGroup }) -join ', '))). Use -ConfigPath or -InfrastructureFile." }
        return $named[0]
    }
    if ($all.Count -eq 1) { return $all[0] }
    $active = @($all | Where-Object { $_.Active } | Sort-Object -Property @{ Expression = { $_.Modified }; Descending = $true })
    if ($active.Count -ge 1) { return $active[0] }
    $withSettings = @($all | Where-Object { $_.State })
    if ($withSettings.Count -eq 1) { return $withSettings[0] }
    $ordered = @($all | Sort-Object -Property ClusterName, ResourceGroup)
    if ($Ask) {
        Write-Information -MessageData 'More than one Azure Local cluster was found and none is deploying right now:' -InformationAction Continue
        for ($i = 0; $i -lt $ordered.Count; $i++) { Write-Information -MessageData ('  {0}. {1} (resource group {2}; {3})' -f ($i + 1), $ordered[$i].ClusterName, $ordered[$i].ResourceGroup, $ordered[$i].StateText) -InformationAction Continue }
        $answer = ([string](Read-Host -Prompt 'Which one (number)')).Trim()
        if ($answer -match '^\d+$' -and [int]$answer -ge 1 -and [int]$answer -le $ordered.Count) { return $ordered[[int]$answer - 1] }
        throw "No cluster was picked ('$answer' is not a number from 1 to $($ordered.Count))."
    }
    $list = ($ordered | ForEach-Object { "$($_.ClusterName) (resource group $($_.ResourceGroup); $($_.StateText))" }) -join '; '
    throw "More than one Azure Local cluster was found and none is deploying right now: $list. Start Sonar with -Cluster <name>, -InfrastructureFile or -ConfigPath for the one you want."
}

function ConvertFrom-AzlSonarNodeAddressPair {
    <#
    .SYNOPSIS
        Turns name=address pairs (-NodeAddress) into a case-insensitive dictionary. Pure. Throws on a pair that is not name=address.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, string]])]
    param([AllowNull()][string[]]$Pair)

    $map = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in @($Pair)) {
        if ([string]::IsNullOrWhiteSpace($item)) { continue }
        $parts = $item.Split('=', 2)
        $name = $parts[0].Trim()
        $address = if ($parts.Count -eq 2) { $parts[1].Trim() } else { '' }
        if (-not $name -or -not $address -or $name -match '[/\\?#\s]' -or $address -match '\s') {
            throw "-NodeAddress takes name=address pairs (for example node01=192.0.2.11): '$item' is not one."
        }
        $map[$name] = $address
    }
    return $map
}

function New-AzlSonarDiscoveredConfigJson {
    <#
    .SYNOPSIS
        The Sonar config (JSON text, for Read-AzlSonarConfig -Json) for a discovered deployment. Pure.
    .DESCRIPTION
        Route auto, identity model LocalIdentity, no log account stored (credential.source parameter: the log tailer uses the
        -Credential given or the current Windows identity, and never prompts). A node's address is -NodeAddress, else the IPv4 address Azure reports, else its host name. The toolkit's
        default events folder supplies the event-file paths. Nothing here is a secret.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Returns JSON text only; changes nothing.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Deployment, [AllowNull()][string[]]$NodeAddress)

    $override = ConvertFrom-AzlSonarNodeAddressPair -Pair $NodeAddress
    $known = @($Deployment.Nodes)
    $unknown = @($override.Keys | Where-Object { $_ -notin $known })
    if ($unknown.Count -gt 0) { throw "-NodeAddress names a machine Azure does not list for this cluster: $($unknown -join ', '). Machines found: $($known -join ', ')." }
    $reported = if ($Deployment.PSObject.Properties['Addresses']) { $Deployment.Addresses } else { @{} }
    $nodes = @($Deployment.Nodes | ForEach-Object {
            # -NodeAddress wins, then the IPv4 address Azure reports, then the host name.
            $address = if ($override.ContainsKey($_)) { $override[$_] } elseif ($null -ne $reported -and $reported.ContainsKey($_) -and $reported[$_]) { $reported[$_] } else { $_ }
            [ordered]@{ name = $_; address = $address }
        })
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
            $missing = @($item.Nodes | Where-Object { -not $item.Addresses.ContainsKey($_) })
            if (@($item.Nodes).Count -eq 0 -or $missing.Count -gt 0) {
                # Names or addresses Azure has not given yet: the Arc machines of the resource group (name and reported IPv4 address).
                $machines = Invoke-AzlSonarArmGet -Path ('/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.HybridCompute/machines?api-version={2}' -f [uri]::EscapeDataString($item.SubscriptionId), [uri]::EscapeDataString($item.ResourceGroup), $script:AzlSonarArcApiVersion)
                if ($machines.StatusCode -lt 400) {
                    $machineNames = [System.Collections.Generic.List[string]]::new()
                    foreach ($machine in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $machines.Body 'value'))) {
                        $machineName = [string](Get-AzlSonarMember $machine 'name' '')
                        if (-not $machineName -or $machineName -match '[/\\?#\s]') { continue }
                        $machineNames.Add($machineName)
                        if (-not $item.Addresses.ContainsKey($machineName)) {
                            $candidates = foreach ($nic in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $machine 'properties.networkProfile.networkInterfaces'))) {
                                foreach ($entry in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $nic 'ipAddresses'))) { Get-AzlSonarMember $entry 'address' '' }
                            }
                            $ip = Get-AzlSonarPreferredAddress -Candidate @($candidates)
                            if ($ip) { $item.Addresses[$machineName] = $ip }
                        }
                    }
                    if (@($item.Nodes).Count -eq 0) { $item.Nodes = $machineNames.ToArray() }
                }
            }
            $found.Add($item)
        }
    }
    return $found.ToArray()
}
