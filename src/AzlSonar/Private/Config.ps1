Set-StrictMode -Version Latest

# Live on the seed node during Deploy (10 Oct 2026): CloudDeployment\Logs appears only mid-deployment;
# CloudContent\MASLogs, MASLogs, Observability and Bootstrap\Logs are written from the start.
$script:AzlSonarDefaultLogPaths = @(
    'C:\CloudContent\MASLogs',
    'C:\MASLogs',
    'C:\CloudDeployment\Logs',
    'C:\Observability',
    'C:\Windows\System32\Bootstrap\Logs'
)
$script:AzlSonarDefaultLogInclude = @('*.log', '*.txt', '*.xml')
$script:AzlSonarDefaultLogExclude = @('*.etl')

function Test-AzlSonarConfig {
    <#
    .SYNOPSIS
        Validates a parsed Sonar config object and returns the list of problems (empty when valid).
    .DESCRIPTION
        Pure function: no file, Azure or node access. Read-AzlSonarConfig calls it before normalising.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Config')]
    [OutputType([string[]], [object[]])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Config')]
        [AllowNull()]
        [object]$Config,

        [Parameter(Mandatory, ParameterSetName = 'Path')]
        [string]$Path,

        [Parameter(Mandatory, ParameterSetName = 'InfrastructureFile')]
        [string]$InfrastructureFile
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    if ($PSCmdlet.ParameterSetName -eq 'Path') {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @("Sonar config file not found: $Path") }
        try { $Config = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Path -Raw) -Depth 32 }
        catch { return @("The config is not valid JSON: $($_.Exception.Message)") }
    }
    elseif ($PSCmdlet.ParameterSetName -eq 'InfrastructureFile') {
        if (-not (Test-Path -LiteralPath $InfrastructureFile -PathType Leaf)) { return @("Infrastructure file not found: $InfrastructureFile") }
        $full = (Resolve-Path -LiteralPath $InfrastructureFile).ProviderPath
        try { $tree = ConvertFrom-AzlSonarYaml -Text (Get-Content -LiteralPath $full -Raw) }
        catch { return @("The infrastructure file is not valid YAML: $($_.Exception.Message)") }
        $mapped = ConvertFrom-AzlSonarInfrastructureTree -Tree $tree -BaseDirectory ([System.IO.Path]::GetDirectoryName($full)) -PollSeconds $null
        if ($mapped.Problems.Count -gt 0) { return $mapped.Problems }
        $Config = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $mapped.Config -Depth 32)
    }
    if ($null -eq $Config) {
        $problems.Add('The config is empty.')
        return $problems.ToArray()
    }

    $guidPattern = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    $subscriptionId = [string](Get-AzlSonarMember $Config 'subscriptionId' '')
    if ($subscriptionId -notmatch $guidPattern) {
        $problems.Add('subscriptionId must be a GUID.')
    }

    $resourceGroup = [string](Get-AzlSonarMember $Config 'resourceGroup' '')
    if ($resourceGroup -notmatch '^[-\w\.\(\)]{1,90}$' -or $resourceGroup.EndsWith('.')) {
        $problems.Add('resourceGroup must be a valid resource group name (1-90 characters: letters, digits, - _ . ( ), not ending in a period).')
    }

    $clusterName = [string](Get-AzlSonarMember $Config 'clusterName' '')
    if ([string]::IsNullOrWhiteSpace($clusterName) -or $clusterName -match '[/\\?#]') {
        $problems.Add('clusterName is required and must not contain / \ ? #.')
    }

    foreach ($versionKey in 'apiVersion', 'apiVersionFallback', 'edgeApiVersion') {
        $version = Get-AzlSonarMember $Config $versionKey
        if ($null -ne $version -and [string]$version -notmatch '^\d{4}-\d{2}-\d{2}(-preview)?$') {
            $problems.Add("$versionKey must look like 2025-09-15 or 2025-09-15-preview.")
        }
    }

    $patternValue = Get-AzlSonarMember $Config 'clusterPattern'
    if ($null -ne $patternValue -and ([string]$patternValue).ToLowerInvariant() -notin 'standard', 'rackaware') {
        $problems.Add('clusterPattern must be Standard or RackAware.')
    }
    $architectureValue = Get-AzlSonarMember $Config 'architecture'
    if ($null -ne $architectureValue -and ([string]$architectureValue).ToLowerInvariant() -notin 'hyperconverged', 'disaggregated') {
        $problems.Add('architecture must be hyperconverged or disaggregated.')
    }
    $trackValue = Get-AzlSonarMember $Config 'track'
    if ($null -ne $trackValue -and ([string]$trackValue).ToLowerInvariant() -notin 'auto', 'deployment', 'update', 'add-node', 'repair', 'health') {
        $problems.Add('track must be auto, deployment, update, add-node or repair.')
    }
    $monitorValue = Get-AzlSonarMember $Config 'monitor'
    if ($null -ne $monitorValue -and (Get-AzlSonarMonitorName -Value ([string]$monitorValue)) -eq '') {
        $problems.Add("monitor must be one of: $((Get-AzlSonarMonitorNameList) -join ', ').")
    }
    $updateTrackValue = Get-AzlSonarMember $Config 'updateTrack'
    if ($null -ne $updateTrackValue -and ([string]$updateTrackValue).ToLowerInvariant() -notin 'auto', 'off') {
        $problems.Add('updateTrack must be auto or off.')
    }

    $identityModel = [string](Get-AzlSonarMember $Config 'identityModel' '')
    if ($identityModel -notin @('LocalIdentity', 'ActiveDirectory')) {
        $problems.Add('identityModel must be LocalIdentity or ActiveDirectory.')
    }

    $route = Get-AzlSonarMember $Config 'provisioningRoute'
    if ($null -ne $route -and [string]$route -notin @('auto', 'simplified', 'oem-image')) {
        $problems.Add('provisioningRoute must be auto, simplified or oem-image.')
    }

    $pollSeconds = Get-AzlSonarMember $Config 'pollSeconds'
    if ($null -ne $pollSeconds) {
        $pollValue = 0
        if (-not [int]::TryParse([string]$pollSeconds, [ref]$pollValue) -or $pollValue -lt 5 -or $pollValue -gt 3600) {
            $problems.Add('pollSeconds must be a whole number from 5 to 3600.')
        }
    }

    $recordPath = Get-AzlSonarMember $Config 'recordPath'
    if ($null -ne $recordPath -and ($recordPath -isnot [string] -or [string]::IsNullOrWhiteSpace($recordPath))) {
        $problems.Add('recordPath must be a file path (a recording, for example ./recordings/clus01.jsonl) when given.')
    }

    $ztpEvents = Get-AzlSonarMember $Config 'ztpEvents'
    if ($null -ne $ztpEvents) {
        $ztpPath = Get-AzlSonarMember $ztpEvents 'path'
        if ($ztpPath -isnot [string] -or [string]::IsNullOrWhiteSpace($ztpPath)) {
            $problems.Add('ztpEvents.path must be the path of the ZTP event file (JSON Lines written by azurelocal-ztp), for example ./ztp-events.jsonl.')
        }
    }

    $osConfigEventsPath = Get-AzlSonarMember $Config 'osConfigEventsPath'
    if ($null -ne $osConfigEventsPath -and ($osConfigEventsPath -isnot [string] -or [string]::IsNullOrWhiteSpace($osConfigEventsPath))) {
        $problems.Add('osConfigEventsPath must be the path of the OS configuration event file (JSON Lines written by the toolkit''s Invoke-AzureLocalOsConfiguration.ps1; a folder of per-run files or a pattern such as ./os-configuration-events*.jsonl also works), for example ./os-configuration-events.jsonl.')
    }

    $discoveryPath = Get-AzlSonarMember $Config 'discoveryPath'
    if ($null -ne $discoveryPath -and ($discoveryPath -isnot [string] -or [string]::IsNullOrWhiteSpace($discoveryPath))) {
        $problems.Add('discoveryPath must be the folder the toolkit''s Invoke-HardwareDiscovery.ps1 wrote (-OutputPath: one <ServiceTag>.json per node and discovery-summary.json), or one of those files, for example ./discovery.')
    }

    $armEventsPath = Get-AzlSonarMember $Config 'armEventsPath'
    if ($null -ne $armEventsPath -and ($armEventsPath -isnot [string] -or [string]::IsNullOrWhiteSpace($armEventsPath))) {
        $problems.Add('armEventsPath must be the path of the ARM deployment event file (JSON Lines written by the toolkit''s Invoke-AzureLocalArmDeployment.ps1), for example ./arm-deployment-events.jsonl.')
    }

    $updateEventsPath = Get-AzlSonarMember $Config 'updateEventsPath'
    if ($null -ne $updateEventsPath -and ($updateEventsPath -isnot [string] -or [string]::IsNullOrWhiteSpace($updateEventsPath))) {
        $problems.Add('updateEventsPath must be the path of the solution update event file (JSON Lines written by the toolkit''s update scripts), for example ./update-events.jsonl.')
    }

    $verificationEventsPath = Get-AzlSonarMember $Config 'verificationEventsPath'
    if ($null -ne $verificationEventsPath -and ($verificationEventsPath -isnot [string] -or [string]::IsNullOrWhiteSpace($verificationEventsPath))) {
        $problems.Add('verificationEventsPath must be the path of the pre-cluster verification event file (JSON Lines, precluster-verification-events.jsonl, written by the toolkit''s verification gate) or the folder that holds it, for example ./arm-report/verification/live/precluster-verification-events.jsonl.')
    }

    # logAccounts: the accounts that read the node logs, by name; the passwords are never in the file (a keyvault:// reference only).
    $logAccounts = Get-AzlSonarMember $Config 'logAccounts'
    if ($null -ne $logAccounts) {
        if ($logAccounts -isnot [System.Collections.IDictionary] -and $logAccounts -isnot [pscustomobject]) { $problems.Add('logAccounts must be an object with local and domain.') }
        else {
            foreach ($path in 'local.username', 'domain.netbios', 'domain.username') {
                $value = Get-AzlSonarMember $logAccounts $path
                if ($null -ne $value -and ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value))) { $problems.Add("logAccounts.$path must be text.") }
            }
            $ref = Get-AzlSonarMember $logAccounts 'domain.passwordRef'
            if ($null -ne $ref) {
                $why = if ($ref -isnot [string]) { 'is not a keyvault:// reference' } else { Get-AzlSonarKeyVaultReferenceProblem -Reference $ref }
                if ($why) { $problems.Add("logAccounts.domain.passwordRef $why.") }
            }
            $max = Get-AzlSonarMember $logAccounts 'domain.maxRejections'
            if ($null -ne $max -and -not ("$max" -match '\A[1-5]\z')) { $problems.Add('logAccounts.domain.maxRejections must be a whole number from 1 to 5.') }
            foreach ($forbidden in 'password', 'secret', 'secretValue') {
                if ($null -ne (Get-AzlSonarMember $logAccounts "domain.$forbidden") -or $null -ne (Get-AzlSonarMember $logAccounts "local.$forbidden")) { $problems.Add("logAccounts: '$forbidden' is refused; secrets never go in the file.") }
            }
        }
    }

    # updateAccount: the deployment account that reads the cluster's own update service on one node; names only (NodeUpdate.ps1).
    foreach ($updateProblem in @(Get-AzlSonarUpdateAccountProblem -Account (Get-AzlSonarMember $Config 'updateAccount'))) { $problems.Add([string]$updateProblem) }

    $nodes = ConvertTo-AzlSonarArray (Get-AzlSonarMember $Config 'nodes')
    if ($nodes.Count -eq 0) {
        $problems.Add('nodes must list at least one node.')
    }
    $names = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $seedCount = 0
    for ($i = 0; $i -lt $nodes.Count; $i++) {
        $node = $nodes[$i]
        $name = [string](Get-AzlSonarMember $node 'name' '')
        if ([string]::IsNullOrWhiteSpace($name)) {
            $problems.Add("nodes[$i].name is required.")
        }
        elseif (-not $names.Add($name)) {
            $problems.Add("nodes[$i].name '$name' is listed more than once.")
        }
        $address = [string](Get-AzlSonarMember $node 'address' '')
        if ([string]::IsNullOrWhiteSpace($address) -or $address -match '\s') {
            $problems.Add("nodes[$i].address is required (host name or IP address).")
        }
        $arcName = Get-AzlSonarMember $node 'arcMachineName'
        if ($null -ne $arcName -and ([string]::IsNullOrWhiteSpace([string]$arcName) -or [string]$arcName -match '[/\\?#]')) {
            $problems.Add("nodes[$i].arcMachineName must be a resource name when given.")
        }
        $seed = Get-AzlSonarMember $node 'seed'
        if ($null -ne $seed) {
            if ($seed -isnot [bool]) { $problems.Add("nodes[$i].seed must be true or false.") }
            elseif ($seed) { $seedCount++ }
        }
    }
    if ($seedCount -gt 1) {
        $problems.Add('Only one node can be the seed node (seed: true).')
    }

    $logs = Get-AzlSonarMember $Config 'logs'
    if ($null -ne $logs) {
        $paths = Get-AzlSonarMember $logs 'paths'
        if ($null -ne $paths) {
            $pathList = ConvertTo-AzlSonarArray $paths
            if ($pathList.Count -eq 0 -or @($pathList | Where-Object { [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0) {
                $problems.Add('logs.paths must be a list of non-empty paths.')
            }
        }
        foreach ($patternKey in 'include', 'exclude') {
            $patterns = Get-AzlSonarMember $logs $patternKey
            if ($null -ne $patterns) {
                $patternList = ConvertTo-AzlSonarArray $patterns
                $isEmptyAllowed = $patternKey -eq 'exclude'
                if ((-not $isEmptyAllowed -and $patternList.Count -eq 0) -or @($patternList | Where-Object { [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0) {
                    $problems.Add("logs.$patternKey must be a list of file name patterns such as *.log.")
                }
            }
        }
        $limits = @(
            @{ Key = 'maxLinesPerPoll'; Min = 1; Max = 10000 },
            @{ Key = 'recurseDepth'; Min = 0; Max = 10 },
            @{ Key = 'pollSeconds'; Min = 1; Max = 3600 },
            @{ Key = 'activeWindowMinutes'; Min = 1; Max = 10080 }
        )
        foreach ($limit in $limits) {
            $value = Get-AzlSonarMember $logs $limit.Key
            if ($null -ne $value) {
                $number = 0
                if (-not [int]::TryParse([string]$value, [ref]$number) -or $number -lt $limit.Min -or $number -gt $limit.Max) {
                    $problems.Add("logs.$($limit.Key) must be a whole number from $($limit.Min) to $($limit.Max).")
                }
            }
        }
        $transport = Get-AzlSonarMember $logs 'transport'
        if ($null -ne $transport -and [string]$transport -notin @('auto', 'winrm', 'ssh')) {
            $problems.Add('logs.transport must be auto, winrm or ssh.')
        }
    }

    $accessToken = Get-AzlSonarMember $Config 'accessToken'
    if ($null -ne $accessToken -and $accessToken -isnot [bool]) {
        $problems.Add('accessToken must be true or false (false is for a single-user machine only).')
    }
    $stableAddress = Get-AzlSonarMember $Config 'stableAddress'
    if ($null -ne $stableAddress -and $stableAddress -isnot [bool]) {
        $problems.Add('stableAddress must be true or false (false: a new access token at every start, for a shared machine).')
    }
    $tokenFile = Get-AzlSonarMember $Config 'tokenFile'
    if ($null -ne $tokenFile) {
        if ($tokenFile -isnot [string] -or [string]::IsNullOrWhiteSpace($tokenFile) -or $tokenFile.IndexOf([char]0) -ge 0) {
            $problems.Add('tokenFile must be the path of the file Sonar writes the access token to (readable by the current user only, removed at stop), for example ./sonar.token.')
        }
        elseif ($accessToken -eq $false) {
            $problems.Add('tokenFile needs the access token: it cannot be set together with accessToken false.')
        }
    }
    $maxStreams = Get-AzlSonarMember $Config 'maxEventStreams'
    if ($null -ne $maxStreams) {
        $number = 0
        if (-not [int]::TryParse([string]$maxStreams, [ref]$number) -or $number -lt 1 -or $number -gt 50) {
            $problems.Add('maxEventStreams must be a whole number from 1 to 50.')
        }
    }

    $credential = Get-AzlSonarMember $Config 'credential'
    if ($null -ne $credential) {
        $source = [string](Get-AzlSonarMember $credential 'source' 'prompt')
        if ($source -notin @('prompt', 'parameter', 'keyvault')) {
            $problems.Add('credential.source must be prompt, parameter or keyvault.')
        }
        if ($source -eq 'keyvault') {
            foreach ($key in 'vault', 'usernameSecret', 'passwordSecret') {
                if ([string]::IsNullOrWhiteSpace([string](Get-AzlSonarMember $credential $key ''))) {
                    $problems.Add("credential.$key is required when credential.source is keyvault.")
                }
            }
        }
        foreach ($forbidden in 'password', 'secret', 'secretValue') {
            if ($null -ne (Get-AzlSonarMember $credential $forbidden)) {
                $problems.Add("credential.$forbidden is not allowed: never put secrets in the config. Use prompt, -Credential or Key Vault.")
            }
        }
    }

    return $problems.ToArray()
}

function Read-AzlSonarConfig {
    <#
    .SYNOPSIS
        Reads, validates and normalises a Sonar config file (sonar.config.json).
    .DESCRIPTION
        Applies the documented defaults (apiVersion, edgeApiVersion, provisioningRoute, pollSeconds, log paths, include and
        exclude patterns, recurseDepth, activeWindowMinutes, maxLinesPerPoll, logs.pollSeconds, logs.transport, credential
        source) and marks the seed node. nodes[].arcMachineName is optional: when it is missing, arcMachineName holds the
        node name and arcMachineNameSet is $false, so the poller may resolve the real Arc machine (simplified machine
        provisioning names it <device-id>-1, read from the edge machine's arcMachineResourceId). Throws one error listing every problem
        when the config is not valid. Never reads secrets: Key Vault secret names are kept as names only.
    .PARAMETER Path
        Path to the JSON config file.
    .PARAMETER Json
        The config as a JSON string (useful for tests).
    .EXAMPLE
        $config = Read-AzlSonarConfig -Path ./config/clus01.json
    .OUTPUTS
        PSCustomObject with subscriptionId, resourceGroup, clusterName, apiVersion, edgeApiVersion, provisioningRoute,
        identityModel, pollSeconds, nodes[] (name, address, arcMachineName, arcMachineNameSet, seed), seedNode, logs, recordPath,
        credential.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Path', Position = 0)]
        [string]$Path,

        [Parameter(Mandatory, ParameterSetName = 'Json')]
        [string]$Json,

        [Parameter(Mandatory, ParameterSetName = 'InfrastructureFile')]
        [string]$InfrastructureFile,

        [Nullable[int]]$PollSeconds
    )

    $ErrorActionPreference = 'Stop'
    $source = 'JSON string'
    $sourceKind = 'json'
    $baseDirectory = $null
    if ($PSCmdlet.ParameterSetName -eq 'Path') {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
            throw "Sonar config file not found: $Path"
        }
        $sourceKind = 'config'
        $source = (Resolve-Path -LiteralPath $Path).ProviderPath
        $baseDirectory = [System.IO.Path]::GetDirectoryName($source)
        $Json = Get-Content -LiteralPath $source -Raw
    }
    elseif ($PSCmdlet.ParameterSetName -eq 'InfrastructureFile') {
        $mappedConfig = Read-AzlSonarInfrastructureFile -Path $InfrastructureFile
        $sourceKind = 'infrastructure'
        $source =(Resolve-Path -LiteralPath $InfrastructureFile).ProviderPath
        $baseDirectory = [System.IO.Path]::GetDirectoryName($source)
        $Json = ConvertTo-Json -InputObject $mappedConfig -Depth 32
    }

    try {
        $raw = ConvertFrom-Json -InputObject $Json -Depth 32
    }
    catch {
        throw "Sonar config ($source) is not valid JSON: $($_.Exception.Message)"
    }
    if ($null -ne $PollSeconds -and $null -ne $raw) {
        # -PollSeconds overrides the file: the poll interval of Azure and, unless logs.pollSeconds is set, of the logs.
        $raw | Add-Member -NotePropertyName pollSeconds -NotePropertyValue ([int]$PollSeconds) -Force
        $rawLogs = Get-AzlSonarMember $raw 'logs'
        if ($null -ne $rawLogs -and $null -ne (Get-AzlSonarMember $rawLogs 'pollSeconds')) { $rawLogs.pollSeconds = [int]$PollSeconds }
    }

    $problems = @(Test-AzlSonarConfig -Config $raw)
    if ($problems.Count -gt 0) {
        throw ("Sonar config ($source) is not valid:`n - " + ($problems -join "`n - "))
    }

    $nodes = [System.Collections.Generic.List[object]]::new()
    $seedName = $null
    foreach ($node in (ConvertTo-AzlSonarArray $raw.nodes)) {
        $name = [string]$node.name
        $arcValue = Get-AzlSonarMember $node 'arcMachineName'
        $arcName = if ($null -ne $arcValue) { [string]$arcValue } else { $name }
        $isSeed = [bool](Get-AzlSonarMember $node 'seed' $false)
        if ($isSeed) { $seedName = $name }
        $nodes.Add([pscustomobject]@{
                name              = $name
                address           = [string]$node.address
                arcMachineName    = $arcName
                arcMachineNameSet = $null -ne $arcValue
                seed              = $isSeed
            })
    }
    if (-not $seedName) {
        $nodes[0].seed = $true
        $seedName = $nodes[0].name
        Write-Warning "No node is marked seed: true; using the first node ($seedName) as the seed node for logs."
    }

    $logs = Get-AzlSonarMember $raw 'logs'
    $pollSeconds = [int](Get-AzlSonarMember $raw 'pollSeconds' 20)
    $logPaths = Get-AzlSonarMember $logs 'paths'
    $include = Get-AzlSonarMember $logs 'include'
    $exclude = Get-AzlSonarMember $logs 'exclude'
    $logsNormalised = [pscustomobject]@{
        paths               = [string[]]$(if ($null -ne $logPaths) { ConvertTo-AzlSonarArray $logPaths } else { $script:AzlSonarDefaultLogPaths })
        include             = [string[]]$(if ($null -ne $include) { ConvertTo-AzlSonarArray $include } else { $script:AzlSonarDefaultLogInclude })
        exclude             = [string[]]$(if ($null -ne $exclude) { ConvertTo-AzlSonarArray $exclude } else { $script:AzlSonarDefaultLogExclude })
        maxLinesPerPoll     = [int](Get-AzlSonarMember $logs 'maxLinesPerPoll' 500)
        recurseDepth        = [int](Get-AzlSonarMember $logs 'recurseDepth' 3)
        activeWindowMinutes = [int](Get-AzlSonarMember $logs 'activeWindowMinutes' 30)
        pollSeconds         = [int](Get-AzlSonarMember $logs 'pollSeconds' $pollSeconds)
        transport           = ([string](Get-AzlSonarMember $logs 'transport' 'auto')).ToLowerInvariant()
    }

    $credential = Get-AzlSonarMember $raw 'credential'
    $credentialSource = [string](Get-AzlSonarMember $credential 'source' 'prompt')
    $credentialNormalised = [pscustomobject]@{
        source         = $credentialSource
        vault          = [string](Get-AzlSonarMember $credential 'vault' '')
        usernameSecret = [string](Get-AzlSonarMember $credential 'usernameSecret' '')
        passwordSecret = [string](Get-AzlSonarMember $credential 'passwordSecret' '')
    }

    $identityModel = if ([string]$raw.identityModel -eq 'ActiveDirectory') { 'ActiveDirectory' } else { 'LocalIdentity' }
    # joinTiming: os_configuration (the OS configuration joined the nodes) or deployment (the cluster deployment joins them; the nodes are workgroup until then).
    $joinTiming = if ([string](Get-AzlSonarMember $raw 'joinTiming') -eq 'deployment') { 'deployment' } else { 'os_configuration' }
    $nodeArray = $nodes.ToArray()

    # recordPath: relative to the config file's folder (to the current folder for a JSON string).
    $recordPath = [string](Get-AzlSonarMember $raw 'recordPath' '')
    if ($recordPath -and -not [System.IO.Path]::IsPathRooted($recordPath) -and $baseDirectory) {
        $recordPath = [System.IO.Path]::GetFullPath((Join-Path -Path ($baseDirectory) -ChildPath $recordPath))
    }

    # ztpEvents.path: the event file the ZTP provisioning scripts write; relative to the config file's folder.
    $ztpEventsPath = [string](Get-AzlSonarMember (Get-AzlSonarMember $raw 'ztpEvents') 'path' '')
    if ($ztpEventsPath -and -not [System.IO.Path]::IsPathRooted($ztpEventsPath) -and $baseDirectory) {
        $ztpEventsPath = [System.IO.Path]::GetFullPath((Join-Path -Path ($baseDirectory) -ChildPath $ztpEventsPath))
    }

    $accountsRaw = Get-AzlSonarMember $raw 'logAccounts'
    $logAccountsNormalised = [pscustomobject]@{
        local  = [pscustomobject]@{ username = [string](Get-AzlSonarMember $accountsRaw 'local.username' '') }
        domain = [pscustomobject]@{
            netbios     = [string](Get-AzlSonarMember $accountsRaw 'domain.netbios' '')
            username    = [string](Get-AzlSonarMember $accountsRaw 'domain.username' '')
            passwordRef = [string](Get-AzlSonarMember $accountsRaw 'domain.passwordRef' '')
            maxRejections = $(
                $limit = 0
                $given = Get-AzlSonarMember $accountsRaw 'domain.maxRejections'
                if ($null -ne $given -and "$given" -match '\A[1-5]\z' -and [int]::TryParse("$given", [ref]$limit)) { $limit } else { 2 })
        }
    }

    # updateAccount: names only; configured is false when the section is absent (node-side update reading is then off).
    $updateAccountNormalised = ConvertTo-AzlSonarUpdateAccountSetting -Account (Get-AzlSonarMember $raw 'updateAccount')

    # osConfigEventsPath: the OS configuration event file; relative to the config file's folder.
    $osConfigEventsPath = [string](Get-AzlSonarMember $raw 'osConfigEventsPath' '')
    if ($osConfigEventsPath -and -not [System.IO.Path]::IsPathRooted($osConfigEventsPath) -and $baseDirectory) {
        $osConfigEventsPath = [System.IO.Path]::GetFullPath((Join-Path -Path ($baseDirectory) -ChildPath $osConfigEventsPath))
    }

    # armEventsPath: the ARM Validate and Deploy event file; relative to the config file's folder.
    $armEventsPath = [string](Get-AzlSonarMember $raw 'armEventsPath' '')
    if ($armEventsPath -and -not [System.IO.Path]::IsPathRooted($armEventsPath) -and $baseDirectory) {
        $armEventsPath = [System.IO.Path]::GetFullPath((Join-Path -Path ($baseDirectory) -ChildPath $armEventsPath))
    }
    # updateEventsPath: the solution update event file of the toolkit's update scripts; relative to the config file's folder.
    $updateEventsPath = [string](Get-AzlSonarMember $raw 'updateEventsPath' '')
    if ($updateEventsPath -and -not [System.IO.Path]::IsPathRooted($updateEventsPath) -and $baseDirectory) {
        $updateEventsPath = [System.IO.Path]::GetFullPath((Join-Path -Path ($baseDirectory) -ChildPath $updateEventsPath))
    }
    # verificationEventsPath: the pre-cluster verification gate's event file (or the folder that holds it); relative to the config file's folder.
    $verificationEventsPath = [string](Get-AzlSonarMember $raw 'verificationEventsPath' '')
    if ($verificationEventsPath -and -not [System.IO.Path]::IsPathRooted($verificationEventsPath) -and $baseDirectory) {
        $verificationEventsPath = [System.IO.Path]::GetFullPath((Join-Path -Path ($baseDirectory) -ChildPath $verificationEventsPath))
    }
    # tokenFile: where the access token is written at start; relative to the config file's folder.
    $tokenFile = [string](Get-AzlSonarMember $raw 'tokenFile' '')
    if ($tokenFile -and -not [System.IO.Path]::IsPathRooted($tokenFile) -and $tokenFile -notmatch '^~[\/]' -and $baseDirectory) {
        $tokenFile = [System.IO.Path]::GetFullPath((Join-Path -Path ($baseDirectory) -ChildPath $tokenFile))
    }
    # discoveryPath: the hardware discovery output (a folder or a file); relative to the config file's folder.
    $discoveryPath = [string](Get-AzlSonarMember $raw 'discoveryPath' '')
    if ($discoveryPath -and -not [System.IO.Path]::IsPathRooted($discoveryPath) -and $baseDirectory) {
        $discoveryPath = [System.IO.Path]::GetFullPath((Join-Path -Path ($baseDirectory) -ChildPath $discoveryPath))
    }

    return [pscustomobject]@{
        subscriptionId = ([string]$raw.subscriptionId).ToLowerInvariant()
        resourceGroup  = [string]$raw.resourceGroup
        # The Azure region (optional; shown on the page's Details only, never used to reach Azure).
        location       = [string](Get-AzlSonarMember $raw 'location' '')
        clusterName    = [string]$raw.clusterName
        # GA versions, current on Microsoft Learn for 12.2611 (latest); a preview version stays configurable. The fallback is
        # tried once when the first is not accepted ('' = no fallback).
        apiVersion     = [string](Get-AzlSonarMember $raw 'apiVersion' '2026-10-01')
        apiVersionFallback = [string](Get-AzlSonarMember $raw 'apiVersionFallback' '2025-10-01')
        edgeApiVersion = [string](Get-AzlSonarMember $raw 'edgeApiVersion' '2026-10-01')
        provisioningRoute = ([string](Get-AzlSonarMember $raw 'provisioningRoute' 'auto')).ToLowerInvariant()
        # Which operation is followed once the deployment is done: auto (an update when Azure reports one), update, add-node or repair.
        # The shape of the deployment (release 2609): what the page and the guidance say about it; the steps come from Azure either way.
        clusterPattern = $(if (([string](Get-AzlSonarMember $raw 'clusterPattern' 'Standard')).ToLowerInvariant() -eq 'rackaware') { 'RackAware' } else { 'Standard' })
        architecture   = ([string](Get-AzlSonarMember $raw 'architecture' 'hyperconverged')).ToLowerInvariant()
        internalDns    = [bool](Get-AzlSonarMember $raw 'internalDns' $false)
        track          = $(
            $trackRaw = ([string](Get-AzlSonarMember $raw 'track' 'auto')).ToLowerInvariant()
            # Health was removed (the machine cards show each machine's Arc status in every mode): an old track value maps to auto.
            if ($trackRaw -eq 'health') { Write-Warning 'track "health" is no longer a monitor (there is no Health mode); it is treated as "auto". The machine cards show each machine''s Azure Arc status.'; 'auto' } else { $trackRaw })
        monitor        = $(
            $monitorRaw = Get-AzlSonarMonitorName -Value ([string](Get-AzlSonarMember $raw 'monitor' 'Auto'))
            if ($monitorRaw) { $monitorRaw } else { 'Auto' })
        updateTrack    = ([string](Get-AzlSonarMember $raw 'updateTrack' 'auto')).ToLowerInvariant()
        identityModel  = $identityModel
        joinTiming     = $joinTiming
        pollSeconds    = $pollSeconds
        nodes          = $nodeArray
        seedNode       = @($nodeArray | Where-Object { $_.seed })[0]
        logs           = $logsNormalised
        credential     = $credentialNormalised
        recordPath     = $recordPath
        ztpEventsPath  = $ztpEventsPath
        osConfigEventsPath = $osConfigEventsPath
        armEventsPath  = $armEventsPath
        updateEventsPath = $updateEventsPath
        verificationEventsPath = $verificationEventsPath
        discoveryPath  = $discoveryPath
        logAccounts    = $logAccountsNormalised
        updateAccount  = $updateAccountNormalised
        sourcePath     = $source
        # Where the settings came from: the master infrastructure.yml, a config file, or a JSON string (tests).
        sourceKind     = $sourceKind
        # The per-start access token (on by default; false is for a single-user machine only) and the live streams served at once.
        accessToken    = [bool](Get-AzlSonarMember $raw 'accessToken' $true)
        stableAddress  = [bool](Get-AzlSonarMember $raw 'stableAddress' $true)
        tokenFile      = $tokenFile
        maxEventStreams = [int](Get-AzlSonarMember $raw 'maxEventStreams' 4)
    }
}

function ConvertTo-AzlSonarPublicConfig {
    <#
    .SYNOPSIS
        The config as served by /api/config and the export bundle: no secrets, no secret names, no addresses.
        { clusterName, cluster, resourceGroup, identityModel, provisioningRoute, nodes[{name, seed}], logs{paths[]}, pollSeconds,
          startedAt, serverId }
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)]
        [object]$Config,

        [AllowNull()]
        [object]$StartedAt,

        [AllowNull()]
        [string]$ServerId
    )

    $nodes = foreach ($node in $Config.nodes) {
        [ordered]@{ name = $node.name; seed = [bool]$node.seed }
    }
    return [ordered]@{
        clusterName   = $Config.clusterName
        cluster       = $Config.clusterName
        resourceGroup = $Config.resourceGroup
        identityModel = $Config.identityModel
        provisioningRoute = $Config.provisioningRoute
        nodes         = @($nodes)
        logs          = [ordered]@{ paths = [string[]]@($Config.logs.paths) }
        pollSeconds   = $Config.pollSeconds
        monitor       = [string](Get-AzlSonarMember $Config 'monitor' 'Auto')
        monitorPhases = [string[]]@((Get-AzlSonarMonitorPlan -Monitor ([string](Get-AzlSonarMember $Config 'monitor' 'Auto')) -AzureOffline:(-not [bool](Get-AzlSonarMember $Config 'azureConnected' $true))).phases)
        profile       = $(if ($null -ne (Get-AzlSonarMember $Config 'clusterPattern')) {
                $p = Get-AzlSonarDeploymentProfile -Config $Config
                [ordered]@{ clusterPattern = $p.clusterPattern; architecture = $p.architecture; internalDns = $p.internalDns; notes = [string[]]@($p.notes) }
            } else { $null })
        startedAt     = Format-AzlSonarDate $StartedAt
        serverId      = if ($ServerId) { $ServerId } else { $null }
    }
}
