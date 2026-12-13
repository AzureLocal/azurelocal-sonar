#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
Set-StrictMode -Version Latest

# S-21 / S-22: Start-AzlSonar.ps1 -Discover finds the deployment from Azure with no config file, including one started by hand.
# Every ARM call is mocked; documentation values only.

BeforeAll {
    Set-StrictMode -Version Latest
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    Import-SonarTestModule
    $script:Sub = '00000000-0000-0000-0000-000000000001'
    $script:ClusterId = "/subscriptions/$($script:Sub)/resourceGroups/rg-example/providers/Microsoft.AzureStackHCI/clusters/clus01"
}

Describe 'ConvertTo-AzlSonarDiscoveredDeployment' {
    It 'reads a deployment that is running now (started by hand: only Azure knows it)' {
        $settings = [pscustomobject]@{
            properties = [pscustomobject]@{
                provisioningState  = 'Provisioning'
                arcNodeResourceIds = @("/subscriptions/$($script:Sub)/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/node01", "/subscriptions/$($script:Sub)/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/node02")
            }
            systemData = [pscustomobject]@{ lastModifiedAt = '2026-12-12T10:00:00Z' }
        }
        $d = InModuleScope AzlSonar -Parameters @{ Id = $script:ClusterId; S = $settings } { param($Id, $S) ConvertTo-AzlSonarDiscoveredDeployment -ClusterId $Id -Settings $S -Cluster $null }
        $d.ClusterName | Should -Be 'clus01'
        $d.ResourceGroup | Should -Be 'rg-example'
        $d.SubscriptionId | Should -Be $script:Sub
        $d.Active | Should -BeTrue
        $d.Nodes | Should -Be @('node01', 'node02')
    }

    It 'is not active when the settings are finished, nor when there are none' {
        $done = [pscustomobject]@{ properties = [pscustomobject]@{ provisioningState = 'Succeeded' } }
        (InModuleScope AzlSonar -Parameters @{ Id = $script:ClusterId; S = $done } { param($Id, $S) ConvertTo-AzlSonarDiscoveredDeployment -ClusterId $Id -Settings $S -Cluster $null }).Active | Should -BeFalse
        $none = InModuleScope AzlSonar -Parameters @{ Id = $script:ClusterId } { param($Id) ConvertTo-AzlSonarDiscoveredDeployment -ClusterId $Id -Settings $null -Cluster $null }
        $none.Active | Should -BeFalse
        $none.StateText | Should -Be 'no deployment submitted yet'
    }

    It 'is active while a validation or deployment status says InProgress even if the state looks finished' {
        $s = [pscustomobject]@{ properties = [pscustomobject]@{ provisioningState = 'Succeeded'; reportedProperties = [pscustomobject]@{ deploymentStatus = [pscustomobject]@{ status = 'InProgress' } } } }
        (InModuleScope AzlSonar -Parameters @{ Id = $script:ClusterId; S = $s } { param($Id, $S) ConvertTo-AzlSonarDiscoveredDeployment -ClusterId $Id -Settings $S -Cluster $null }).Active | Should -BeTrue
    }

    It 'takes the node names from the cluster when the settings name none' {
        $cluster = [pscustomobject]@{ properties = [pscustomobject]@{ reportedProperties = [pscustomobject]@{ nodes = @([pscustomobject]@{ name = 'node01' }) } } }
        (InModuleScope AzlSonar -Parameters @{ Id = $script:ClusterId; C = $cluster } { param($Id, $C) ConvertTo-AzlSonarDiscoveredDeployment -ClusterId $Id -Settings $null -Cluster $C }).Nodes | Should -Be @('node01')
    }

    It 'refuses an id that is not an Azure Local cluster' {
        { InModuleScope AzlSonar { ConvertTo-AzlSonarDiscoveredDeployment -ClusterId '/subscriptions/x/resourceGroups/y/providers/Microsoft.Compute/virtualMachines/z' -Settings $null -Cluster $null } } | Should -Throw '*not an Azure Local cluster id*'
    }
}

Describe 'Select-AzlSonarDiscoveredDeployment' {
    BeforeAll {
        function Get-FakeDeployment { param($Name, [bool]$Active, $State = '', $Modified = '') [pscustomobject]@{ ClusterName = $Name; ResourceGroup = "rg-$Name"; Active = $Active; State = $State; StateText = 'x'; Modified = $Modified; Nodes = @('n1') } }
    }

    It 'takes the only cluster' {
        (InModuleScope AzlSonar -Parameters @{ D = @(Get-FakeDeployment 'a' $false) } { param($D) Select-AzlSonarDiscoveredDeployment -Deployment $D }).ClusterName | Should -Be 'a'
    }

    It 'takes the one deploying now, the newest first' {
        $d = @((Get-FakeDeployment 'a' $false 'Succeeded'), (Get-FakeDeployment 'b' $true 'Provisioning' '2026-12-12T09:00:00Z'), (Get-FakeDeployment 'c' $true 'Provisioning' '2026-12-12T10:00:00Z'))
        (InModuleScope AzlSonar -Parameters @{ D = $d } { param($D) Select-AzlSonarDiscoveredDeployment -Deployment $D }).ClusterName | Should -Be 'c'
    }

    It 'lists the candidates and stops when it cannot tell' {
        $d = @((Get-FakeDeployment 'a' $false 'Succeeded'), (Get-FakeDeployment 'b' $false 'Failed'))
        { InModuleScope AzlSonar -Parameters @{ D = $d } { param($D) Select-AzlSonarDiscoveredDeployment -Deployment $D } } | Should -Throw '*More than one*a (resource group rg-a*b (resource group rg-b*'
    }

    It 'says so when there is no cluster' {
        { InModuleScope AzlSonar { Select-AzlSonarDiscoveredDeployment -Deployment @() } } | Should -Throw '*No Azure Local cluster resource was found*'
    }
}

Describe 'New-AzlSonarDiscoveredConfigJson' {
    It 'makes a config the normal reader accepts, with no secret and no prompt' {
        $d = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = 'rg-example'; ClusterName = 'clus01'; Nodes = @('node01', 'node02') }
        $json = InModuleScope AzlSonar -Parameters @{ D = $d } { param($D) New-AzlSonarDiscoveredConfigJson -Deployment $D }
        $config = Read-AzlSonarConfig -Json $json
        $config.clusterName | Should -Be 'clus01'
        $config.seedNode.name | Should -Be 'node01'
        $config.credential.source | Should -Be 'parameter'
        $config.armEventsPath | Should -BeLike '*arm-deployment-events.jsonl'
        $json | Should -Not -Match '(?i)password|secret'
    }

    It 'stops when Azure names no machine yet' {
        $d = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = 'rg-example'; ClusterName = 'clus01'; Nodes = @() }
        { InModuleScope AzlSonar -Parameters @{ D = $d } { param($D) New-AzlSonarDiscoveredConfigJson -Deployment $D } } | Should -Throw '*No machines were found*'
    }
}

Describe 'Find-AzlSonarDeployment (ARM mocked, GET only)' {
    It 'finds a deployment started by hand, using GET only' {
        $script:Calls = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -MockWith {
            param($Method, $Path)
            if ($Method -ne 'GET') { throw "Not a GET: $Method" }
            if ($Path -like '*/providers/Microsoft.AzureStackHCI/clusters?api-version=*') {
                return New-SonarArmResponse -Body @{ value = @(@{ id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-example/providers/Microsoft.AzureStackHCI/clusters/clus01" }) }
            }
            if ($Path -like '*/deploymentSettings/default*') {
                return New-SonarArmResponse -Body @{ properties = @{ provisioningState = 'Provisioning'; arcNodeResourceIds = @('/subscriptions/x/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/node01') } }
            }
            return New-SonarArmResponse -StatusCode 404 -Body @{ error = @{ code = 'NotFound'; message = 'nope' } }
        }
        $found = InModuleScope AzlSonar { Find-AzlSonarDeployment -SubscriptionId '00000000-0000-0000-0000-000000000001' }
        @($found).Count | Should -Be 1
        $found[0].Active | Should -BeTrue
        $found[0].Nodes | Should -Be @('node01')
        Should -Invoke -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -Times 3 -Exactly
    }

    It 'falls back to the Arc machines of the resource group when Azure names no node' {
        Mock -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -MockWith {
            param($Method, $Path)
            $null = $Method
            if ($Path -like '*/providers/Microsoft.AzureStackHCI/clusters?api-version=*') {
                return New-SonarArmResponse -Body @{ value = @(@{ id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-example/providers/Microsoft.AzureStackHCI/clusters/clus01" }) }
            }
            if ($Path -like '*/providers/Microsoft.HybridCompute/machines?api-version=*') {
                return New-SonarArmResponse -Body @{ value = @(@{ name = 'node01' }, @{ name = 'node02' }) }
            }
            return New-SonarArmResponse -StatusCode 404 -Body @{ error = @{ code = 'NotFound'; message = 'nope' } }
        }
        $found = InModuleScope AzlSonar { Find-AzlSonarDeployment -SubscriptionId '00000000-0000-0000-0000-000000000001' }
        $found[0].Nodes | Should -Be @('node01', 'node02')
        $found[0].Active | Should -BeFalse
    }
}

Describe 'Start-AzlSonar.ps1 -Discover' {
    It 'has the parameter, documented, refuses a config file beside it, and is named in the no-config message' {
        $path = Join-Path $script:SonarRepoRoot 'Start-AzlSonar.ps1'
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) | Should -Contain 'Discover'
        $text = Get-Content -LiteralPath $path -Raw
        $text | Should -Match '\.PARAMETER Discover'
        $text | Should -Match 'find the deployment themselves'
        foreach ($n in 'NoDiscover', 'Cluster', 'NodeAddress') { @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) | Should -Contain $n }
        $text | Should -Match 'Test-AzlSonarAzSignedIn'
        $text | Should -Match '(?m)^#Requires -Version 7\.0'
        $text | Should -Match 'needs PowerShell 7\.4 or newer'
        (InModuleScope AzlSonar { Get-AzlSonarNoConfigMessage }) | Should -Match '-Discover'
    }
}

Describe 'node addresses (unverified against a live run)' {
    It 'takes the IPv4 address Azure reports on the cluster, skipping link-local and loopback' {
        $cluster = [pscustomobject]@{ properties = [pscustomobject]@{ reportedProperties = [pscustomobject]@{ nodes = @([pscustomobject]@{ name = 'node01'; ipv4Addresses = @('169.254.1.1', '192.0.2.11') }) } } }
        $d = InModuleScope AzlSonar -Parameters @{ Id = $script:ClusterId; C = $cluster } { param($Id, $C) ConvertTo-AzlSonarDiscoveredDeployment -ClusterId $Id -Settings $null -Cluster $C }
        $d.Addresses['node01'] | Should -Be '192.0.2.11'
        InModuleScope AzlSonar { Get-AzlSonarPreferredAddress -Candidate @('fe80::1', '127.0.0.1', 'host', '198.51.100.4') } | Should -Be '198.51.100.4'
        InModuleScope AzlSonar { Get-AzlSonarPreferredAddress -Candidate @() } | Should -Be ''
    }

    It 'uses the reported address in the config, the host name when there is none, and -NodeAddress over both' {
        $addresses = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $addresses['node01'] = '192.0.2.11'
        $d = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = 'rg-example'; ClusterName = 'clus01'; Nodes = @('node01', 'node02', 'node03'); Addresses = $addresses }
        $config = Read-AzlSonarConfig -Json (InModuleScope AzlSonar -Parameters @{ D = $d } { param($D) New-AzlSonarDiscoveredConfigJson -Deployment $D -NodeAddress @('node03=198.51.100.9') })
        ($config.nodes | Where-Object name -eq 'node01').address | Should -Be '192.0.2.11'
        ($config.nodes | Where-Object name -eq 'node02').address | Should -Be 'node02'
        ($config.nodes | Where-Object name -eq 'node03').address | Should -Be '198.51.100.9'
        $over = Read-AzlSonarConfig -Json (InModuleScope AzlSonar -Parameters @{ D = $d } { param($D) New-AzlSonarDiscoveredConfigJson -Deployment $D -NodeAddress @('NODE01=203.0.113.5') })
        ($over.nodes | Where-Object name -eq 'node01').address | Should -Be '203.0.113.5'
    }

    It 'refuses a bad pair and a machine Azure does not list' {
        { InModuleScope AzlSonar { ConvertFrom-AzlSonarNodeAddressPair -Pair @('node01') } } | Should -Throw '*name=address*'
        { InModuleScope AzlSonar { ConvertFrom-AzlSonarNodeAddressPair -Pair @('=1.2.3.4') } } | Should -Throw '*name=address*'
        $d = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = 'rg-example'; ClusterName = 'clus01'; Nodes = @('node01'); Addresses = @{} }
        { InModuleScope AzlSonar -Parameters @{ D = $d } { param($D) New-AzlSonarDiscoveredConfigJson -Deployment $D -NodeAddress @('other=192.0.2.1') } } | Should -Throw '*does not list*'
    }

    It 'reads the address from the Arc machine when the cluster has none' {
        Mock -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -MockWith {
            param($Method, $Path)
            $null = $Method
            if ($Path -like '*/providers/Microsoft.AzureStackHCI/clusters?api-version=*') {
                return New-SonarArmResponse -Body @{ value = @(@{ id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-example/providers/Microsoft.AzureStackHCI/clusters/clus01" }) }
            }
            if ($Path -like '*/providers/Microsoft.HybridCompute/machines?api-version=*') {
                return New-SonarArmResponse -Body @{ value = @(@{ name = 'node01'; properties = @{ networkProfile = @{ networkInterfaces = @(@{ ipAddresses = @(@{ address = '192.0.2.21' }) }) } } }, @{ name = 'node02' }) }
            }
            return New-SonarArmResponse -StatusCode 404 -Body @{ error = @{ code = 'NotFound'; message = 'nope' } }
        }
        $found = InModuleScope AzlSonar { Find-AzlSonarDeployment -SubscriptionId '00000000-0000-0000-0000-000000000001' }
        $found[0].Addresses['node01'] | Should -Be '192.0.2.21'
        $found[0].Addresses.ContainsKey('node02') | Should -BeFalse
    }
}

Describe 'choosing a cluster' {
    BeforeAll {
        function Get-Candidate { param($Name, [bool]$Active = $false, $State = 'Succeeded') [pscustomobject]@{ ClusterName = $Name; ResourceGroup = "rg-$Name"; Active = $Active; State = $State; StateText = 'x'; Modified = ''; Nodes = @('n1'); Addresses = @{} } }
    }

    It '-Cluster wins, by name, whatever is deploying' {
        $d = @((Get-Candidate 'a'), (Get-Candidate 'b' $true 'Provisioning'))
        (InModuleScope AzlSonar -Parameters @{ D = $d } { param($D) Select-AzlSonarDiscoveredDeployment -Deployment $D -ClusterName 'A' }).ClusterName | Should -Be 'a'
        { InModuleScope AzlSonar -Parameters @{ D = $d } { param($D) Select-AzlSonarDiscoveredDeployment -Deployment $D -ClusterName 'zzz' } } | Should -Throw "*No Azure Local cluster named 'zzz'*"
    }

    It 'asks the user to pick when several exist and none is deploying' {
        $d = @((Get-Candidate 'b'), (Get-Candidate 'a'))
        Mock -ModuleName AzlSonar -CommandName Read-Host -MockWith { '2' }
        (InModuleScope AzlSonar -Parameters @{ D = $d } { param($D) Select-AzlSonarDiscoveredDeployment -Deployment $D -Ask -InformationAction SilentlyContinue }).ClusterName | Should -Be 'b'
    }

    It 'throws the list in a non-interactive session and on a bad answer' {
        $d = @((Get-Candidate 'a'), (Get-Candidate 'b'))
        { InModuleScope AzlSonar -Parameters @{ D = $d } { param($D) Select-AzlSonarDiscoveredDeployment -Deployment $D } } | Should -Throw '*-Cluster <name>*'
        Mock -ModuleName AzlSonar -CommandName Read-Host -MockWith { 'x' }
        { InModuleScope AzlSonar -Parameters @{ D = $d } { param($D) Select-AzlSonarDiscoveredDeployment -Deployment $D -Ask -InformationAction SilentlyContinue } } | Should -Throw '*No cluster was picked*'
    }
}

Describe 'finding a deployment from the nodes alone (ARM mocked, GET only)' {
    BeforeAll {
        $script:MachineList = @{ value = @(
                @{ id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/node01"; name = 'node01'; properties = @{ osSku = 'Azure Stack HCI'; networkProfile = @{ networkInterfaces = @(@{ ipAddresses = @(@{ address = '192.0.2.11' }) }) } } },
                @{ id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/node02"; name = 'node02'; properties = @{ osSku = 'Azure Local' } },
                @{ id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-other/providers/Microsoft.HybridCompute/machines/web01"; name = 'web01'; properties = @{ osSku = 'Windows Server 2022' } }
            ) }
    }

    It 'with no -ResourceGroup keeps only the Azure Local machines, grouped by resource group, GET only' {
        Mock -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -MockWith {
            param($Method, $Path)
            if ($Method -ne 'GET') { throw "Not a GET: $Method" }
            if ($Path -like '/subscriptions/*/providers/Microsoft.HybridCompute/machines?*') { return New-SonarArmResponse -Body $script:MachineList }
            return New-SonarArmResponse -StatusCode 404 -Body @{ error = @{ code = 'NotFound'; message = 'nope' } }
        }
        $found = @(InModuleScope AzlSonar { Find-AzlSonarNodeOnlyDeployment -SubscriptionId '00000000-0000-0000-0000-000000000001' })
        $found.Count | Should -Be 1
        $found[0].ResourceGroup | Should -Be 'rg-example'
        $found[0].ClusterName | Should -Be 'rg-example'
        $found[0].NodesOnly | Should -BeTrue
        $found[0].Active | Should -BeFalse
        $found[0].Nodes | Should -Be @('node01', 'node02')
        $found[0].Addresses['node01'] | Should -Be '192.0.2.11'
        $found[0].Addresses.ContainsKey('node02') | Should -BeFalse
        Should -Invoke -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -Times 1 -Exactly
    }

    It 'with -ResourceGroup takes every Arc machine of the group and uses -ClusterName for the name' {
        Mock -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -MockWith {
            param($Method, $Path)
            $null = $Method
            if ($Path -like '/subscriptions/*/resourceGroups/rg-other/providers/Microsoft.HybridCompute/machines?*') { return New-SonarArmResponse -Body @{ value = @($script:MachineList.value[2]) } }
            return New-SonarArmResponse -StatusCode 404 -Body @{ error = @{ code = 'NotFound'; message = 'nope' } }
        }
        $found = @(InModuleScope AzlSonar { Find-AzlSonarNodeOnlyDeployment -SubscriptionId '00000000-0000-0000-0000-000000000001' -ResourceGroup 'rg-other' -ClusterName 'clus09' })
        $found[0].Nodes | Should -Be @('web01')
        $found[0].ClusterName | Should -Be 'clus09'
    }

    It 'keeps only the groups that hold every -NodeName, and finds nothing when none does' {
        Mock -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -MockWith { New-SonarArmResponse -Body $script:MachineList }
        @(InModuleScope AzlSonar { Find-AzlSonarNodeOnlyDeployment -SubscriptionId '00000000-0000-0000-0000-000000000001' -NodeName 'node02' }).Count | Should -Be 1
        @(InModuleScope AzlSonar { Find-AzlSonarNodeOnlyDeployment -SubscriptionId '00000000-0000-0000-0000-000000000001' -NodeName 'missing' }).Count | Should -Be 0
    }

    It 'skips a subscription whose machines cannot be listed' {
        Mock -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -MockWith { New-SonarArmResponse -StatusCode 403 -Body @{ error = @{ code = 'AuthorizationFailed'; message = 'no' } } }
        @(InModuleScope AzlSonar { Find-AzlSonarNodeOnlyDeployment -SubscriptionId '00000000-0000-0000-0000-000000000001' 3>$null }).Count | Should -Be 0
    }

    It 'makes a usable config from a nodes-only deployment (address: Azure IP, else host name)' {
        $d = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = 'rg-example'; ClusterName = 'rg-example'; Nodes = @('node01', 'node02'); Addresses = @{ node01 = '192.0.2.11' }; NodesOnly = $true }
        $config = Read-AzlSonarConfig -Json (InModuleScope AzlSonar -Parameters @{ D = $d } { param($D) New-AzlSonarDiscoveredConfigJson -Deployment $D -EventsPath @($TestDrive) })
        ($config.nodes | Where-Object name -eq 'node01').address | Should -Be '192.0.2.11'
        ($config.nodes | Where-Object name -eq 'node02').address | Should -Be 'node02'
    }
}

Describe 'default event files (ZTP and pre-cluster verification) with no file named' {
    BeforeEach {
        $script:Site = Join-Path -Path $TestDrive -ChildPath ('data-' + [guid]::NewGuid().ToString('N'))
        $evidence = Join-Path -Path $script:Site -ChildPath 'site-01/evidence'
        New-Item -ItemType Directory -Path $evidence -Force | Out-Null
        Set-Content -LiteralPath (Join-Path -Path $evidence -ChildPath 'ztp-events.jsonl') -Value '{}'
    }

    It 'finds ztp-events.jsonl one level down in an -EventsPath folder' {
        $f = InModuleScope AzlSonar -Parameters @{ R = $script:Site } { param($R) Resolve-AzlSonarDefaultEventFile -Name 'ztp-events.jsonl' -EventsPath $R }
        $f | Should -BeLike '*site-01*evidence*ztp-events.jsonl'
    }

    It 'returns the newest of several matches' {
        $other = Join-Path -Path $script:Site -ChildPath 'site-02/evidence'
        New-Item -ItemType Directory -Path $other -Force | Out-Null
        $newer = Join-Path -Path $other -ChildPath 'ztp-events.jsonl'
        Set-Content -LiteralPath $newer -Value '{}'
        (Get-Item -LiteralPath $newer).LastWriteTimeUtc = [datetime]::UtcNow.AddHours(1)
        $f = InModuleScope AzlSonar -Parameters @{ R = $script:Site } { param($R) Resolve-AzlSonarDefaultEventFile -Name 'ztp-events.jsonl' -EventsPath $R }
        $f | Should -BeLike '*site-02*'
    }

    It 'accepts a file path of the right name and ignores one of another name' {
        $file = Join-Path -Path $script:Site -ChildPath 'site-01/evidence/ztp-events.jsonl'
        (InModuleScope AzlSonar -Parameters @{ R = $file } { param($R) Resolve-AzlSonarDefaultEventFile -Name 'ztp-events.jsonl' -EventsPath $R }) | Should -Be $file
        (InModuleScope AzlSonar -Parameters @{ R = $file } { param($R) Resolve-AzlSonarDefaultEventFile -Name 'update-events.jsonl' -EventsPath $R }) | Should -Be ''
    }

    It 'uses AZLSONAR_EVENTS_PATH when no -EventsPath is given, and -EventsPath wins over it' {
        $empty = Join-Path -Path $TestDrive -ChildPath 'empty'
        New-Item -ItemType Directory -Path $empty -Force | Out-Null
        $saved = $env:AZLSONAR_EVENTS_PATH
        try {
            $env:AZLSONAR_EVENTS_PATH = $script:Site
            (InModuleScope AzlSonar { Resolve-AzlSonarDefaultEventFile -Name 'ztp-events.jsonl' }) | Should -BeLike '*ztp-events.jsonl'
            (InModuleScope AzlSonar -Parameters @{ R = $empty } { param($R) Resolve-AzlSonarDefaultEventFile -Name 'ztp-events.jsonl' -EventsPath $R }) | Should -Be ''
        }
        finally { $env:AZLSONAR_EVENTS_PATH = $saved }
    }

    It 'returns nothing for folders that do not exist' {
        (InModuleScope AzlSonar -Parameters @{ R = (Join-Path $TestDrive 'nope') } { param($R) Resolve-AzlSonarDefaultEventFile -Name 'ztp-events.jsonl' -EventsPath $R }) | Should -Be ''
    }

    It 'puts the found ZTP file and the verification file beside it in the discovered config' {
        $d = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = 'rg-example'; ClusterName = 'clus01'; Nodes = @('node01'); Addresses = @{} }
        $config = Read-AzlSonarConfig -Json (InModuleScope AzlSonar -Parameters @{ D = $d; R = $script:Site } { param($D, $R) New-AzlSonarDiscoveredConfigJson -Deployment $D -EventsPath $R })
        $config.ztpEventsPath | Should -BeLike '*site-01*evidence*ztp-events.jsonl'
        $config.verificationEventsPath | Should -BeLike '*site-01*arm-report*verification*live*precluster-verification-events.jsonl'
    }

    It 'prefers a verification file that exists, and an OS configuration file a run already wrote' {
        $live = Join-Path -Path $script:Site -ChildPath 'elsewhere/arm-report/verification/live'
        New-Item -ItemType Directory -Path $live -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $live 'precluster-verification-events.jsonl') -Value '{}'
        Set-Content -LiteralPath (Join-Path $live 'os-configuration-events.jsonl') -Value '{}'
        $d = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = 'rg-example'; ClusterName = 'clus01'; Nodes = @('node01'); Addresses = @{} }
        $config = Read-AzlSonarConfig -Json (InModuleScope AzlSonar -Parameters @{ D = $d; R = $script:Site } { param($D, $R) New-AzlSonarDiscoveredConfigJson -Deployment $D -EventsPath $R })
        $config.verificationEventsPath | Should -BeLike '*elsewhere*arm-report*live*precluster-verification-events.jsonl'
        $config.osConfigEventsPath | Should -BeLike '*elsewhere*arm-report*live*os-configuration-events.jsonl'
    }

    It 'sets no ZTP or verification path when nothing is found (the existing default still holds for the toolkit feeds)' {
        $empty = Join-Path -Path $TestDrive -ChildPath 'empty2'
        New-Item -ItemType Directory -Path $empty -Force | Out-Null
        $d = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = 'rg-example'; ClusterName = 'clus01'; Nodes = @('node01'); Addresses = @{} }
        $config = Read-AzlSonarConfig -Json (InModuleScope AzlSonar -Parameters @{ D = $d; R = $empty } { param($D, $R) New-AzlSonarDiscoveredConfigJson -Deployment $D -EventsPath $R })
        $config.ztpEventsPath | Should -BeNullOrEmpty
        $config.verificationEventsPath | Should -BeNullOrEmpty
        $config.armEventsPath | Should -BeLike '*arm-deployment-events.jsonl'
    }
}

Describe 'Start-AzlSonar.ps1 discovery parameters (S-21)' {
    It 'has -ResourceGroup, -SubscriptionId and -EventsPath, documented, and keeps #Requires 7.0' {
        $path = Join-Path $script:SonarRepoRoot 'Start-AzlSonar.ps1'
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        $names = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        foreach ($n in 'ResourceGroup', 'SubscriptionId', 'EventsPath') { $names | Should -Contain $n }
        $text = Get-Content -LiteralPath $path -Raw
        foreach ($n in 'ResourceGroup', 'SubscriptionId', 'EventsPath') { $text | Should -Match "\.PARAMETER $n" }
        $text | Should -Match '(?m)^#Requires -Version 7\.0'
    }
}
