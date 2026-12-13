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
        throw 'No Azure Local cluster resource was found in the subscriptions this account can read. The cluster resource exists once the Arc registration and the cluster resource step are done; start Sonar again then, or use -ResourceGroup (the Arc machines of that group are the nodes), -InfrastructureFile or -ConfigPath.'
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

function Get-AzlSonarArcMachineAddress {
    <#
    .SYNOPSIS
        The first usable IPv4 address an Arc machine (Microsoft.HybridCompute/machines) reports on its network interfaces, or ''. Pure.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Machine)

    $candidates = foreach ($nic in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $Machine 'properties.networkProfile.networkInterfaces'))) {
        foreach ($entry in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $nic 'ipAddresses'))) { Get-AzlSonarMember $entry 'address' '' }
    }
    return (Get-AzlSonarPreferredAddress -Candidate @($candidates))
}

function Find-AzlSonarNodeOnlyDeployment {
    <#
    .SYNOPSIS
        A deployment found from the Arc machines alone, for when no cluster resource exists yet. Read-only (GET only).
    .DESCRIPTION
        Before the cluster resource exists (machines are Arc-registered, Validate has not made the cluster) Azure lists only the Arc
        machines. With -ResourceGroup, every Arc machine in that group (in -SubscriptionId, else each subscription the Az context
        lists) is a node. Without it, the Arc machines of each subscription are listed and only the ones that report an Azure Local
        or Azure Stack HCI operating system count; they are grouped by resource group. -NodeName (the names the caller knows, for
        example the -NodeAddress keys) keeps only the groups that hold all of them. One result per resource group.
        The cluster name is -ClusterName when given, else the resource group name as a stand-in (Azure has no cluster name yet).
        Each result has NodesOnly = $true. The same shape as Find-AzlSonarDeployment.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param([string[]]$SubscriptionId, [string]$ResourceGroup, [string]$ClusterName, [string[]]$NodeName)

    if (-not $SubscriptionId) {
        $choice = Get-AzlSonarAzChoice
        $SubscriptionId = @($choice.Subscriptions | ForEach-Object { $_.Id })
        if ($SubscriptionId.Count -eq 0 -and $choice.SubscriptionId) { $SubscriptionId = @($choice.SubscriptionId) }
    }
    if (@($SubscriptionId).Count -eq 0) { throw 'No subscription is available in this Az context. Run Connect-AzAccount, and Set-AzContext if needed.' }
    $found = [System.Collections.Generic.List[object]]::new()
    foreach ($sub in $SubscriptionId) {
        $escapedSub = [uri]::EscapeDataString($sub)
        $path = if ($ResourceGroup) { '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.HybridCompute/machines' -f $escapedSub, [uri]::EscapeDataString($ResourceGroup) } else { '/subscriptions/{0}/providers/Microsoft.HybridCompute/machines' -f $escapedSub }
        $list = Invoke-AzlSonarArmGet -Path ($path + '?api-version=' + $script:AzlSonarArcApiVersion)
        if ($list.StatusCode -ge 400) { Write-Warning "Could not list Arc machines in a subscription ($($list.ErrorMessage)); skipped."; continue }
        $groups = [ordered]@{}
        foreach ($machine in (ConvertTo-AzlSonarArray (Get-AzlSonarMember $list.Body 'value'))) {
            $name = [string](Get-AzlSonarMember $machine 'name' '')
            if (-not $name -or $name -match '[/\\?#\s]') { continue }
            $id = [string](Get-AzlSonarMember $machine 'id' '')
            $rg = if ($id -match '/resourceGroups/(?<rg>[^/?#\s]+)/') { $Matches['rg'] } else { $ResourceGroup }
            if (-not $rg) { continue }
            if (-not $ResourceGroup) {
                $os = '{0} {1}' -f (Get-AzlSonarMember $machine 'properties.osSku' ''), (Get-AzlSonarMember $machine 'properties.osName' '')
                if ($os -notmatch 'Azure Stack HCI|Azure Local|AzureStackHCI') { continue }
            }
            if (-not $groups.Contains($rg)) { $groups[$rg] = [System.Collections.Generic.List[object]]::new() }
            $groups[$rg].Add($machine)
        }
        foreach ($rg in $groups.Keys) {
            $nodes = @($groups[$rg] | ForEach-Object { [string](Get-AzlSonarMember $_ 'name' '') } | Sort-Object -Unique)
            if (@($NodeName | Where-Object { $_ -and $_ -notin $nodes }).Count -gt 0) { continue }
            $addresses = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($machine in $groups[$rg]) {
                $ip = Get-AzlSonarArcMachineAddress -Machine $machine
                if ($ip) { $addresses[[string](Get-AzlSonarMember $machine 'name' '')] = $ip }
            }
            $found.Add([pscustomobject]@{
                    SubscriptionId = $sub.ToLowerInvariant()
                    ResourceGroup  = $rg
                    ClusterName    = $(if ($ClusterName) { $ClusterName } else { $rg })
                    State          = ''
                    StateText      = 'Arc machines only: no cluster resource yet'
                    Active         = $false
                    Modified       = ''
                    Nodes          = $nodes
                    Addresses      = $addresses
                    NodesOnly      = $true
                })
        }
    }
    return $found.ToArray()
}

function Resolve-AzlSonarDefaultEventFile {
    <#
    .SYNOPSIS
        Finds an event file a ZTP or toolkit run wrote, with no path given: the newest match in the search folders, or ''.
    .DESCRIPTION
        -Name is the file name (ztp-events.jsonl, precluster-verification-events.jsonl, os-configuration-events.jsonl,
        arm-deployment-events.jsonl, update-events.jsonl). -EventsPath overrides the search: folders (or files), each checked
        directly and one level down. Without it the AZLSONAR_EVENTS_PATH environment variable (folders separated like PATH) is
        used, else the default folders: azurelocal-ztp's data folder (<ProgramData>\AzureLocalZtp, whose site folders hold
        evidence\ztp-events.jsonl and arm-report\verification\live\...), the toolkit's folder (<ProgramData>\AzureLocalToolkit,
        whose cluster folders hold events\...) and the current folder. Folders that do not exist are skipped. The newest file by
        last write time wins; a file named by -EventsPath itself is used when its name matches.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name, [string[]]$EventsPath)

    $roots = @($EventsPath | Where-Object { $_ -and $_.Trim() })
    if ($roots.Count -eq 0 -and $env:AZLSONAR_EVENTS_PATH) { $roots = @($env:AZLSONAR_EVENTS_PATH.Split([System.IO.Path]::PathSeparator) | Where-Object { $_.Trim() }) }
    if ($roots.Count -eq 0) {
        $data = if ($IsWindows -and $env:ProgramData) { $env:ProgramData } else { [System.IO.Path]::GetTempPath() }
        $roots = @((Join-Path -Path $data -ChildPath 'AzureLocalZtp'), (Join-Path -Path $data -ChildPath 'AzureLocalToolkit'), (Get-Location).ProviderPath)
    }
    $hits = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
    $subFolders = @('', 'evidence', 'events', (Join-Path -Path (Join-Path -Path 'arm-report' -ChildPath 'verification') -ChildPath 'live'))
    foreach ($root in $roots) {
        $expanded = [Environment]::ExpandEnvironmentVariables($root.Trim())
        if (Test-Path -LiteralPath $expanded -PathType Leaf) {
            if ((Split-Path -Leaf $expanded) -ieq $Name) { $hits.Add((Get-Item -LiteralPath $expanded)) }
            continue
        }
        if (-not (Test-Path -LiteralPath $expanded -PathType Container)) { continue }
        $levels = [System.Collections.Generic.List[string]]::new()
        $levels.Add($expanded)
        foreach ($child in @(Get-ChildItem -LiteralPath $expanded -Directory -ErrorAction SilentlyContinue | Select-Object -First 200)) { $levels.Add($child.FullName) }
        foreach ($level in $levels) {
            foreach ($sub in $subFolders) {
                $candidate = if ($sub) { Join-Path -Path (Join-Path -Path $level -ChildPath $sub) -ChildPath $Name } else { Join-Path -Path $level -ChildPath $Name }
                if (Test-Path -LiteralPath $candidate -PathType Leaf) { $hits.Add((Get-Item -LiteralPath $candidate)) }
            }
        }
    }
    if ($hits.Count -eq 0) { return '' }
    return ($hits | Sort-Object -Property LastWriteTimeUtc -Descending | Select-Object -First 1).FullName
}

function New-AzlSonarDiscoveredConfigJson {
    <#
    .SYNOPSIS
        The Sonar config (JSON text, for Read-AzlSonarConfig -Json) for a discovered deployment. Pure.
    .DESCRIPTION
        Route auto, identity model LocalIdentity, no log account stored (credential.source parameter: the log tailer uses the
        -Credential given or the current Windows identity, and never prompts). A node's address is -NodeAddress, else the IPv4 address Azure reports, else its host name. The toolkit's
        default events folder supplies the event-file paths, and an event file a ZTP or toolkit run already wrote (Resolve-AzlSonarDefaultEventFile, overridable with -EventsPath) wins. Nothing here is a secret.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Returns JSON text only; changes nothing.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Deployment, [AllowNull()][string[]]$NodeAddress, [string[]]$EventsPath)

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
    # Event files found without a path given (S-21): a file a run already wrote wins over the toolkit's default folder.
    $feed = { param($name) $f = Resolve-AzlSonarDefaultEventFile -Name $name -EventsPath $EventsPath; if ($f) { $f } else { Join-Path -Path $events -ChildPath $name } }
    $config = [ordered]@{
        subscriptionId     = $Deployment.SubscriptionId
        resourceGroup      = $Deployment.ResourceGroup
        clusterName        = $Deployment.ClusterName
        provisioningRoute  = 'auto'
        identityModel      = 'LocalIdentity'
        nodes              = $nodes
        osConfigEventsPath = & $feed 'os-configuration-events.jsonl'
        armEventsPath      = & $feed 'arm-deployment-events.jsonl'
        updateEventsPath   = & $feed 'update-events.jsonl'
    }
    # ZTP: only a file that exists is followed (its folder is named by the ZTP site, which Azure does not know). The pre-cluster
    # verification gate writes beside the ZTP evidence folder (arm-report\verification\live), so that is followed too.
    $ztpFile = Resolve-AzlSonarDefaultEventFile -Name 'ztp-events.jsonl' -EventsPath $EventsPath
    if ($ztpFile) { $config['ztpEvents'] = [ordered]@{ path = $ztpFile } }
    $verificationFile = Resolve-AzlSonarDefaultEventFile -Name 'precluster-verification-events.jsonl' -EventsPath $EventsPath
    if (-not $verificationFile -and $ztpFile) {
        $evidenceParent = Split-Path -Parent (Split-Path -Parent $ztpFile)
        if ($evidenceParent) { $verificationFile = [System.IO.Path]::Combine($evidenceParent, 'arm-report', 'verification', 'live', 'precluster-verification-events.jsonl') }
    }
    if ($verificationFile) { $config['verificationEventsPath'] = $verificationFile }
    $config['credential'] = [ordered]@{ source = 'parameter' }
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
                            $ip = Get-AzlSonarArcMachineAddress -Machine $machine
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
