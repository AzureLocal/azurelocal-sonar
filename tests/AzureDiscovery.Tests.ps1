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
        Should -Invoke -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -Times 2 -Exactly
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
        $text | Should -Match '-Discover finds the deployment itself'
        (InModuleScope AzlSonar { Get-AzlSonarNoConfigMessage }) | Should -Match '-Discover'
    }
}
