#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
Set-StrictMode -Version Latest

BeforeAll {
    Set-StrictMode -Version Latest
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    Import-SonarTestModule
    $script:Config = Read-AzlSonarConfig -Path $script:SonarExampleConfig
    $script:Now = [datetime]::SpecifyKind([datetime]'2026-10-10T18:10:00', [System.DateTimeKind]::Utc)

    # Route table: ordered list of @{ Match = <regex on the ARM path>; Response = <Invoke-AzRestMethod result> }.
    # The first matching route answers; anything unrouted fails the test loudly (no live call can slip through).
    $script:ArmRoutes = [System.Collections.Generic.List[hashtable]]::new()
    $script:ArmCalls = [System.Collections.Generic.List[string]]::new()
    function Add-ArmRoute {
        param([string]$Match, [object]$Response)
        $script:ArmRoutes.Add(@{ Match = $Match; Response = $Response })
    }

    function Get-SettingsBody {
        param([object]$Validation, [object]$Deployment, [string]$Mode = 'Validate', [string]$State = 'Succeeded')
        return [pscustomobject]@{
            id         = '/subscriptions/x/resourceGroups/rg/providers/Microsoft.AzureStackHCI/clusters/clus01/deploymentSettings/default'
            properties = [pscustomobject]@{
                deploymentMode     = $Mode
                provisioningState  = $State
                reportedProperties = [pscustomobject]@{ validationStatus = $Validation; deploymentStatus = $Deployment }
            }
        }
    }

    function Get-ArcBody {
        param([string]$Status = 'Connected')
        return [pscustomobject]@{ properties = [pscustomobject]@{ status = $Status; lastStatusChange = '2026-10-10T17:00:00Z'; agentVersion = '1.50' } }
    }
}

Describe 'Get-AzlSonarDeploymentState (mocked ARM)' {
    BeforeEach {
        $script:ArmRoutes.Clear()
        $script:ArmCalls.Clear()
        Mock -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -MockWith {
            $script:ArmCalls.Add($Path)
            foreach ($route in $script:ArmRoutes) {
                if ($Path -match $route.Match) { return $route.Response }
            }
            throw "Unrouted ARM call in test: $Path"
        }
    }

    It 'tries the fallback api-version once when the configured one is not served, and says so' {
        $script:ArmRoutes.Clear()
        Add-ArmRoute 'deploymentSettings/default\?api-version=2026-10-01' (New-SonarArmResponse 400 @{ error = @{ code = 'InvalidApiVersionParameter'; message = 'The api-version 2026-10-01 is invalid.' } })
        Add-ArmRoute 'deploymentSettings/default\?api-version=2025-10-01' (New-SonarArmResponse 200 (Get-SettingsBody -Validation (Get-SonarValidationSuccessFixture) -Deployment ([pscustomobject]@{})))
        Add-ArmRoute 'HybridCompute/machines/' (New-SonarArmResponse 200 (Get-ArcBody))
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 404 $null)
        $state = Get-AzlSonarDeploymentState -Config $script:Config -Now $script:Now
        $state.validation.status | Should -Be 'success'
        $state.pollError | Should -BeNullOrEmpty
        @($state.warnings) -join ' ' | Should -Match 'api-version 2026-10-01 was not accepted for deploymentSettings; used 2025-10-01'
        @($script:ArmCalls | Where-Object { $_ -match 'deploymentSettings' }).Count | Should -Be 2
    }

    It 'does not retry a 400 that is not an api-version problem' {
        $script:ArmRoutes.Clear()
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 400 @{ error = @{ code = 'BadRequest'; message = 'something else' } })
        { Get-AzlSonarDeploymentState -Config $script:Config -Now $script:Now } | Should -Throw '*something else*'
        @($script:ArmCalls | Where-Object { $_ -match 'deploymentSettings' }).Count | Should -Be 1
    }

    It 'validation succeeded and deployment {}: phase validation, validation done' {
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 200 (Get-SettingsBody -Validation (Get-SonarValidationSuccessFixture) -Deployment ([pscustomobject]@{})))
        Add-ArmRoute 'HybridCompute/machines/' (New-SonarArmResponse 200 (Get-ArcBody))
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 400 @{ error = @{ code = 'InvalidApiVersion'; message = 'no such api' } })

        $state = Get-AzlSonarDeploymentState -Config $script:Config -Now $script:Now
        $state.phase | Should -Be 'validation'
        $state.validation.status | Should -Be 'success'
        $state.validation.counts.success | Should -Be 3
        @($state.validation.tree).Count | Should -Be 3
        $state.deployment.status | Should -Be 'notstarted'
        @($state.deployment.tree).Count | Should -Be 0
        $state.deployment.counts.total | Should -Be 0
        $state.mode | Should -Be 'Validate'
        $state.provisioningState | Should -Be 'Succeeded'
        $state.current.phase | Should -Be 'validation'
        $state.current.stepName | Should -Be 'Validate Active Directory'
        $state.pollError | Should -BeNullOrEmpty
        $state.polledAt | Should -Be '2026-10-10T18:10:00Z'
        $state.cluster | Should -Be 'clus01'
    }

    It 'uses the configured api-version and escapes nothing unexpected in the path' {
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 200 (Get-SettingsBody -Validation ([pscustomobject]@{}) -Deployment ([pscustomobject]@{})))
        Add-ArmRoute 'HybridCompute/machines/' (New-SonarArmResponse 200 (Get-ArcBody))
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 404 $null)
        $null = Get-AzlSonarDeploymentState -Config $script:Config -Now $script:Now
        $script:ArmCalls[0] | Should -Be '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example-azl/providers/Microsoft.AzureStackHCI/clusters/clus01/deploymentSettings/default?api-version=2026-10-01'
        $script:ArmCalls | Should -Contain '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example-azl/providers/Microsoft.HybridCompute/machines/node02?api-version=2026-07-15'
        ($script:ArmCalls -match 'edgeMachines\?api-version=2026-10-01$') | Should -Not -BeNullOrEmpty
        Should -Invoke -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -ParameterFilter { $Method -ne 'GET' } -Times 0 -Exactly
    }

    It 'deployment running: phase deployment, current is the deepest running step' {
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 200 (Get-SettingsBody -Validation (Get-SonarValidationSuccessFixture) -Deployment (Get-SonarDeploymentFixture) -Mode 'Deploy' -State 'Provisioning'))
        Add-ArmRoute 'HybridCompute/machines/' (New-SonarArmResponse 200 (Get-ArcBody))
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 400 $null)
        $deployNow = [datetime]::SpecifyKind([datetime]'2026-10-10T20:00:00', [System.DateTimeKind]::Utc)

        $state = Get-AzlSonarDeploymentState -Config $script:Config -Now $deployNow
        $state.phase | Should -Be 'deployment'
        $state.mode | Should -Be 'Deploy'
        $state.deployment.status | Should -Be 'running'
        $state.deployment.counts.running | Should -Be 3
        $state.current.phase | Should -Be 'deployment'
        $state.current.stepPath | Should -Be @('1', '1.1', '1.1.0')
        $state.current.stepName | Should -Be 'Install MOC'
        $state.deployment.tree[1].durationSeconds | Should -Be 2400
    }

    It 'deployment succeeded: phase done' {
        $deployment = [pscustomobject]@{ status = 'Success'; steps = @([pscustomobject]@{ name = 'All'; fullStepIndex = '0'; status = 'Success'; startTimeUtc = '2026-10-10T19:00:00Z'; endTimeUtc = '2026-10-10T21:00:00Z' }) }
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 200 (Get-SettingsBody -Validation (Get-SonarValidationSuccessFixture) -Deployment $deployment -Mode 'Deploy'))
        Add-ArmRoute 'HybridCompute/machines/' (New-SonarArmResponse 200 (Get-ArcBody))
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 400 $null)
        (Get-AzlSonarDeploymentState -Config $script:Config -Now $script:Now).phase | Should -Be 'done'
    }

    It 'deployment step failed: phase failed' {
        $deployment = [pscustomobject]@{ status = 'Error'; steps = @([pscustomobject]@{ name = 'All'; fullStepIndex = '0'; status = 'Error'; exception = @('boom') }) }
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 200 (Get-SettingsBody -Validation (Get-SonarValidationSuccessFixture) -Deployment $deployment -Mode 'Deploy'))
        Add-ArmRoute 'HybridCompute/machines/' (New-SonarArmResponse 200 (Get-ArcBody))
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 400 $null)
        $state = Get-AzlSonarDeploymentState -Config $script:Config -Now $script:Now
        $state.phase | Should -Be 'failed'
        $state.deployment.tree[0].errors | Should -Be @('boom')
    }

    It 'Arc machine 404 is NotFound, not a warning' {
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 200 (Get-SettingsBody -Validation (Get-SonarValidationFixture) -Deployment ([pscustomobject]@{})))
        Add-ArmRoute 'machines/node01/extensions\?' (New-SonarArmResponse 200 @{ value = @() })
        Add-ArmRoute 'machines/node01\?' (New-SonarArmResponse 200 (Get-ArcBody -Status 'Connected'))
        Add-ArmRoute 'machines/node02\?' (New-SonarArmResponse 404 @{ error = @{ code = 'ResourceNotFound'; message = 'not found' } })
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 400 $null)

        $state = Get-AzlSonarDeploymentState -Config $script:Config -Now $script:Now
        @($state.nodes).Count | Should -Be 2
        $state.nodes[0].arcStatus | Should -Be 'Connected'
        $state.nodes[0].lastStatusChange | Should -Be '2026-10-10T17:00:00Z'
        $state.nodes[0].agentVersion | Should -Be '1.50'
        $state.nodes[0].seed | Should -BeTrue
        $state.nodes[1].arcStatus | Should -Be 'NotFound'
        @($state.warnings).Count | Should -Be 0
        $state.phase | Should -Be 'validation'
        $state.current.stepName | Should -Be 'Validate Hardware'
    }

    It 'Arc machine 403 becomes a warning and the node stays Unknown' {
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 200 (Get-SettingsBody -Validation ([pscustomobject]@{}) -Deployment ([pscustomobject]@{})))
        Add-ArmRoute 'machines/node01\?' (New-SonarArmResponse 403 @{ error = @{ code = 'AuthorizationFailed'; message = 'no read access' } })
        Add-ArmRoute 'machines/node02/extensions\?' (New-SonarArmResponse 200 @{ value = @() })
        Add-ArmRoute 'machines/node02\?' (New-SonarArmResponse 200 (Get-ArcBody))
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 404 $null)
        $state = Get-AzlSonarDeploymentState -Config $script:Config -Now $script:Now
        $state.nodes[0].arcStatus | Should -Be 'Unknown'
        $state.warnings | Should -Contain 'Arc machine node01: no read access'
    }

    It 'edgeMachines 400 and 404 are ignored silently (auto route falls back to the OEM image route)' -TestCases @(@{ Code = 400 }, @{ Code = 404 }) {
        param($Code)
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 200 (Get-SettingsBody -Validation ([pscustomobject]@{}) -Deployment ([pscustomobject]@{})))
        Add-ArmRoute '/extensions\?' (New-SonarArmResponse 200 @{ value = @() })
        Add-ArmRoute 'HybridCompute/machines/' (New-SonarArmResponse 200 (Get-ArcBody))
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse $Code @{ error = @{ code = 'NoRegisteredProviderFound'; message = 'api version not supported' } })
        $state = Get-AzlSonarDeploymentState -Config $script:Config -Now $script:Now
        @($state.edgeMachines).Count | Should -Be 0
        @($state.warnings).Count | Should -Be 0
        $state.provisioning.route | Should -Be 'oem-image'
        $state.provisioning.routeSource | Should -Be 'auto'
        $state.phase | Should -Be 'arc-registration'
        $state.current.phase | Should -Be 'arc-registration'
        $state.current.stepPath[0] | Should -BeIn @('node01', 'node02') -Because 'the Arc registration tree starts with the node name'
    }

    It 'edgeMachines 500 becomes a warning' {
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 200 (Get-SettingsBody -Validation ([pscustomobject]@{}) -Deployment ([pscustomobject]@{})))
        Add-ArmRoute 'HybridCompute/machines/' (New-SonarArmResponse 200 (Get-ArcBody))
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 500 @{ error = @{ message = 'internal' } })
        $state = Get-AzlSonarDeploymentState -Config $script:Config -Now $script:Now
        $state.warnings | Should -Contain 'edgeMachines: internal'
    }

    It 'provisioning: an explicit arcMachineName still maps the edge machine; the current step starts with the node name' {
        $configObject = New-SonarConfigObject
        $configObject.nodes[0] | Add-Member -NotePropertyName arcMachineName -NotePropertyValue 'node01' -Force
        $explicitConfig = Read-AzlSonarConfig -Json (ConvertTo-SonarConfigJson $configObject)
        $edgeList = @{ value = @(@{
                    name       = 'dev-0001-1'
                    id         = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example-azl/providers/Microsoft.AzureStackHCI/edgeMachines/dev-0001-1'
                    properties = @{ provisioningState = 'Provisioning'; machineState = 'Preparing'; connectivityStatus = 'Connected'; arcMachineResourceId = '/subscriptions/x/resourceGroups/y/providers/Microsoft.HybridCompute/machines/node01' }
                }) }
        $job = @{ properties = @{ status = 'InProgress'; reportedProperties = @{
                    percentComplete  = 40
                    deploymentStatus = @{ status = 'InProgress'; steps = @(
                            @{ name = 'DownloadOs'; fullStepIndex = '0'; status = 'Success'; startTimeUtc = '2026-10-10T17:00:00Z'; endTimeUtc = '2026-10-10T17:10:00Z' },
                            @{ name = 'InstallingOs'; fullStepIndex = '1'; status = 'InProgress'; startTimeUtc = '2026-10-10T17:10:00Z' }
                        ) }
                } } }
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 404 @{ error = @{ code = 'ResourceNotFound'; message = 'nope' } })
        Add-ArmRoute 'HybridCompute/machines/' (New-SonarArmResponse 200 (Get-ArcBody))
        Add-ArmRoute 'jobs/ProvisionOs\?' (New-SonarArmResponse 200 $job)
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 200 $edgeList)

        $state = Get-AzlSonarDeploymentState -Config $explicitConfig -Now $script:Now
        $state.phase | Should -Be 'provisioning'
        $state.provisioning.route | Should -Be 'simplified'
        ($state.warnings -match 'deploymentSettings for clus01 not found yet') | Should -Not -BeNullOrEmpty
        @($state.edgeMachines).Count | Should -Be 1
        $state.edgeMachines[0].node | Should -Be 'node01'
        $state.edgeMachines[0].arcMachineName | Should -Be 'node01'
        $state.edgeMachines[0].provisionOsJob.percentComplete | Should -Be 40
        $state.edgeMachines[0].provisionOsJob.deployment.status | Should -Be 'running'
        $state.nodes[0].arcSource | Should -Be 'config'
        $state.provisioning.nodes[0].reportedPercent | Should -Be 40
        $state.provisioning.nodes[1].lifecycle | Should -Be 'NotCreated'
        $state.current.phase | Should -Be 'provisioning'
        $state.current.stepPath | Should -Be @('node01', 'job', 'job.1')
        $state.current.stepName | Should -Be 'InstallingOs'
    }

    It 'provisioning: a job error left from an earlier attempt is not a failure while the resubmitted job <Status>' -TestCases @(
        @{ Status = 'DeploymentInProgress'; State = 'InProgress'; Lifecycle = 'InstallingOs'; Expected = 'running' },
        @{ Status = 'DeploymentSuccess'; State = 'Succeeded'; Lifecycle = 'Provisioned'; Expected = 'success' }
    ) {
        $configObject = New-SonarConfigObject
        $configObject.nodes[0] | Add-Member -NotePropertyName arcMachineName -NotePropertyValue 'node01' -Force
        $explicitConfig = Read-AzlSonarConfig -Json (ConvertTo-SonarConfigJson $configObject)
        $edgeList = @{ value = @(@{
                    name       = 'node01'
                    id         = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example-azl/providers/Microsoft.AzureStackHCI/edgeMachines/node01'
                    properties = @{ provisioningState = 'Succeeded'; machineState = 'Transitioning'; connectivityStatus = 'Connected'; arcMachineResourceId = '/subscriptions/x/resourceGroups/y/providers/Microsoft.HybridCompute/machines/node01'
                        reportedProperties = @{ lifecycle = $Lifecycle } }
                }) }
        $job = @{ properties = @{ status = $Status; provisioningState = $State
                error = @{ code = 'Retryable'; message = 'ErrorCode: [5901]. The device could not read or update its Azure registration.' }
                reportedProperties = @{ percentComplete = 50; deploymentStatus = @{ status = $State; steps = @(
                            @{ name = 'CreatedTargetArcMachine'; fullStepIndex = '0'; status = 'Success'; startTimeUtc = '2026-10-10T17:00:00Z'; endTimeUtc = '2026-10-10T17:00:10Z' }
                        ) } } } }
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 404 @{ error = @{ code = 'ResourceNotFound'; message = 'nope' } })
        Add-ArmRoute 'HybridCompute/machines/' (New-SonarArmResponse 200 (Get-ArcBody))
        Add-ArmRoute 'jobs/ProvisionOs\?' (New-SonarArmResponse 200 $job)
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 200 $edgeList)

        $state = Get-AzlSonarDeploymentState -Config $explicitConfig -Now $script:Now
        $node = $state.provisioning.nodes[0]
        $node.job.error | Should -Match '5901'
        @($node.errors).Count | Should -Be 0
        @($node.previousErrors) -join ' ' | Should -Match 'earlier attempt.*5901'
        $node.status | Should -Not -Be 'error'
        $state.phase | Should -Not -Be 'failed'
    }

    It 'provisioning: a job error is a failure while the job reports failure' {
        $configObject = New-SonarConfigObject
        $configObject.nodes[0] | Add-Member -NotePropertyName arcMachineName -NotePropertyValue 'node01' -Force
        $explicitConfig = Read-AzlSonarConfig -Json (ConvertTo-SonarConfigJson $configObject)
        $edgeList = @{ value = @(@{
                    name       = 'node01'
                    id         = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example-azl/providers/Microsoft.AzureStackHCI/edgeMachines/node01'
                    properties = @{ provisioningState = 'Succeeded'; machineState = 'Transitioning'; connectivityStatus = 'Connected'; arcMachineResourceId = '/subscriptions/x/resourceGroups/y/providers/Microsoft.HybridCompute/machines/node01' }
                }) }
        $job = @{ properties = @{ status = 'DeploymentFailed'; provisioningState = 'Failed'
                error = @{ code = 'Retryable'; message = 'ErrorCode: [5901]. The device could not read or update its Azure registration.' } } }
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 404 @{ error = @{ code = 'ResourceNotFound'; message = 'nope' } })
        Add-ArmRoute 'HybridCompute/machines/' (New-SonarArmResponse 200 (Get-ArcBody))
        Add-ArmRoute 'jobs/ProvisionOs\?' (New-SonarArmResponse 200 $job)
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 200 $edgeList)

        $state = Get-AzlSonarDeploymentState -Config $explicitConfig -Now $script:Now
        $node = $state.provisioning.nodes[0]
        @($node.errors) -join ' ' | Should -Match '5901'
        $node.status | Should -Be 'error'
    }

    It 'provisioning with a ZTP event file: Device step first, Network and Restore last; ZTP complete needs Network success and Restore success or not applicable' {
        $configObject = New-SonarConfigObject
        $configObject | Add-Member -NotePropertyName ztpEvents -NotePropertyValue ([pscustomobject]@{ path = 'C:\example\ztp-events.jsonl' }) -Force
        $cfg = Read-AzlSonarConfig -Json (ConvertTo-SonarConfigJson $configObject)
        $names = @($cfg.nodes | ForEach-Object { $_.name })
        $edgeList = @{ value = @($names | ForEach-Object {
                    @{ name = $_; id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example-azl/providers/Microsoft.AzureStackHCI/edgeMachines/$_"
                        properties = @{ provisioningState = 'Succeeded'; machineState = 'Purposed'; connectivityStatus = 'Connected'; arcMachineResourceId = "/subscriptions/x/resourceGroups/y/providers/Microsoft.HybridCompute/machines/$_"
                            lifecycleDetails = @{ lifecycleStatus = @{ status = 'Provisioned' }; lifecycleStages = @(
                                    @{ name = 'ProvisionMachine'; status = 'Completed'; startTimeUtc = '2026-10-10T16:00:00Z'; endTimeUtc = '2026-10-10T16:30:00Z' },
                                    @{ name = 'InstallOs'; status = 'Completed'; startTimeUtc = '2026-10-10T16:30:00Z'; endTimeUtc = '2026-10-10T17:30:00Z' }) } } } }) }
        $job = @{ properties = @{ status = 'DeploymentSuccess'; provisioningState = 'Succeeded'; reportedProperties = @{ percentComplete = 100; deploymentStatus = @{ status = 'Succeeded'; steps = @(
                            @{ name = 'BootIntoTargetOS'; fullStepIndex = '0'; status = 'Success'; startTimeUtc = '2026-10-10T17:00:00Z'; endTimeUtc = '2026-10-10T17:30:00Z' }) } } } }
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 404 @{ error = @{ code = 'ResourceNotFound'; message = 'nope' } })
        Add-ArmRoute 'HybridCompute/machines/' (New-SonarArmResponse 200 (Get-ArcBody))
        Add-ArmRoute 'jobs/ProvisionOs\?' (New-SonarArmResponse 200 $job)
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 200 $edgeList)
        $ev = { param($s, $e) [ordered]@{ state = $s; timestamp = '2026-10-10T17:40:00Z'; evidence = $e; level = 'Info' } }
        $deviceDone = { [System.Collections.ArrayList]@((& $ev 'DeviceConfigurationSubmitted' 'NIC1 static'), (& $ev 'DeviceAddressSet' 'NIC1 static')) }

        # Provisioned in Azure, Network not started: running at 95%, not ZTP complete, never ready for Validate.
        $store = [hashtable]::Synchronized(@{})
        foreach ($n in $names) { $store[$n] = @{ Device = (& $deviceDone) } }
        $state = Get-AzlSonarDeploymentState -Config $cfg -Now $script:Now -ZtpStages $store
        $node = $state.provisioning.nodes[0]
        $node.status | Should -Be 'running'
        $node.percent | Should -Be 95
        $node.ztp.complete | Should -BeFalse
        $node.ztp.device.status | Should -Be 'success'
        $node.ztp.network.status | Should -Be 'notstarted'
        $node.ztp.restore.status | Should -Be 'notstarted'
        $state.provisioning.nextStep | Should -BeNullOrEmpty
        @($node.tree | ForEach-Object { $_.name }) | Should -Be @('Management address (maintenance environment)', 'ProvisionMachine', 'InstallOs', 'ProvisionOs job', 'Management address on the management NIC', 'BIOS restored')
        $state.provisioning.ztpComplete | Should -BeFalse
        $state.provisioning.readyForValidate | Should -BeFalse

        # Network done, the BIOS restore still running: running at 95%, not complete.
        $store[$names[0]] = @{ Device = (& $deviceDone); Network = [System.Collections.ArrayList]@((& $ev 'ManagementAddressSet' 'NIC1 Static up')); Restore = [System.Collections.ArrayList]@((& $ev 'BiosRestoreStarted' 'FC HBA on')) }
        $state = Get-AzlSonarDeploymentState -Config $cfg -Now $script:Now -ZtpStages $store
        $state.provisioning.nodes[0].status | Should -Be 'running'
        $state.provisioning.nodes[0].percent | Should -Be 95
        $state.provisioning.nodes[0].ztp.restore.status | Should -Be 'running'

        # One machine's job queued behind other jobs: running, not an error. The other done (BIOS restored).
        $store[$names[0]] = @{ Device = (& $deviceDone); Network = [System.Collections.ArrayList]@((& $ev 'ManagementAddressSet' 'NIC1 Static up')); Restore = [System.Collections.ArrayList]@((& $ev 'BiosRestoreStarted' 'FC HBA on'), (& $ev 'BiosRestored' 'Arc Connected')) }
        $store[$names[1]] = @{ Device = (& $deviceDone); Network = [System.Collections.ArrayList]@((& $ev 'NetworkJobSubmitted' 'NIC1 apply'), (& $ev 'NetworkJobStatus' 'NIC1 ApplyConfiguration: Job is not yet triggered as other jobs are still running')) }
        $state = Get-AzlSonarDeploymentState -Config $cfg -Now $script:Now -ZtpStages $store
        $state.provisioning.nodes[0].status | Should -Be 'success'
        $state.provisioning.nodes[0].percent | Should -Be 100
        $state.provisioning.nodes[0].ztp.complete | Should -BeTrue
        $state.provisioning.nodes[1].status | Should -Be 'running'
        @($state.provisioning.nodes[1].errors).Count | Should -Be 0
        $state.provisioning.nodes[1].ztp.network.status | Should -Be 'running'
        $state.provisioning.ztpComplete | Should -BeFalse

        # The second machine's Network done, no Restore events: waiting while the Restore stage may still come.
        $store[$names[1]] = @{ Device = [System.Collections.ArrayList]@((& $ev 'DeviceConfigurationSkipped' 'no maintenance_address')); Network = [System.Collections.ArrayList]@((& $ev 'ManagementAddressAlreadySet' 'NIC1 already')) }
        $state = Get-AzlSonarDeploymentState -Config $cfg -Now $script:Now -ZtpStages $store
        $state.provisioning.nodes[1].status | Should -Be 'running'
        $state.provisioning.ztpComplete | Should -BeFalse

        # The Restore stage is over (Handoff or its StageCompleted) without events for it: not applicable. Both done:
        # ZTP complete, OS configuration next; still not ready for Validate.
        $store['*'] = @{ Restore = $true }
        $state = Get-AzlSonarDeploymentState -Config $cfg -Now $script:Now -ZtpStages $store
        $state.provisioning.nodes[1].ztp.restore.status | Should -Be 'skipped'
        $state.provisioning.nodes[1].ztp.complete | Should -BeTrue
        $state.provisioning.nextStep.name | Should -Be 'OS configuration'
        $state.provisioning.nextStep.guide | Should -Be 'https://azurelocal.cloud'
        $state.provisioning.status | Should -Be 'success'
        $state.provisioning.ztpComplete | Should -BeTrue
        $state.provisioning.readyForValidate | Should -BeFalse

        # A Network failure is a node error with the reason.
        $store[$names[1]] = @{ Device = (& $deviceDone); Network = [System.Collections.ArrayList]@((& $ev 'NetworkJobSubmitted' ''), (& $ev 'ManagementAddressFailed' 'ApplyConfiguration failed')) }
        $state = Get-AzlSonarDeploymentState -Config $cfg -Now $script:Now -ZtpStages $store
        $state.provisioning.nodes[1].status | Should -Be 'error'
        @($state.provisioning.nodes[1].errors) -join ' ' | Should -Match 'Management address on the management NIC: ApplyConfiguration failed'
        $state.provisioning.ztpComplete | Should -BeFalse

        # A Device failure is a node error too.
        $store[$names[1]] = @{ Device = [System.Collections.ArrayList]@((& $ev 'DeviceConfigurationFailed' 'no answer on 20001')) }
        $state = Get-AzlSonarDeploymentState -Config $cfg -Now $script:Now -ZtpStages $store
        $state.provisioning.nodes[1].status | Should -Be 'error'
        @($state.provisioning.nodes[1].errors) -join ' ' | Should -Match 'Management address \(maintenance environment\): no answer on 20001'

        # A BIOS restore failure is a node error.
        $store[$names[1]] = @{ Device = (& $deviceDone); Network = [System.Collections.ArrayList]@((& $ev 'ManagementAddressSet' 'NIC1')); Restore = [System.Collections.ArrayList]@((& $ev 'BiosRestoreFailed' 'Arc did not reconnect')) }
        $state = Get-AzlSonarDeploymentState -Config $cfg -Now $script:Now -ZtpStages $store
        $state.provisioning.nodes[1].status | Should -Be 'error'
        @($state.provisioning.nodes[1].errors) -join ' ' | Should -Match 'BIOS restored: Arc did not reconnect'
        $state.provisioning.ztpComplete | Should -BeFalse

        # The last stage (Sbe: the toolkit side-loads the SBE and installs the network drivers) is a step of every machine once
        # the run writes its events. Both machines are otherwise done; ZTP is complete only when that stage has finished.
        foreach ($n in $names) { $store[$n] = @{ Device = (& $deviceDone); Network = [System.Collections.ArrayList]@((& $ev 'ManagementAddressSet' 'NIC1')); Restore = [System.Collections.ArrayList]@((& $ev 'BiosRestored' 'Arc Connected')) } }
        $sbeRec = { param($s, $e) [ordered]@{ state = $s; timestamp = '2026-10-10T18:00:00Z'; evidence = $e; level = 'Info'; epoch = 0 } }
        $store['*'] = @{ Restore = $true; SbeEvents = @((& $sbeRec 'StageStarted' 'stage Sbe')) }
        $state = Get-AzlSonarDeploymentState -Config $cfg -Now $script:Now -ZtpStages $store
        $state.provisioning.nodes[0].ztp.sbe.status | Should -Be 'running'
        $state.provisioning.nodes[0].status | Should -Be 'running'
        $state.provisioning.ztpComplete | Should -BeFalse
        @($state.provisioning.nodes[0].tree | ForEach-Object { $_.name }) | Should -Contain 'SBE and network drivers'
        $store['*'] = @{ Restore = $true; SbeEvents = @((& $sbeRec 'StageStarted' 'stage Sbe'), (& $sbeRec 'StageCompleted' 'stage Sbe: SBE side-loaded and network drivers installed through the toolkit, route winrm_copy')) }
        $state = Get-AzlSonarDeploymentState -Config $cfg -Now $script:Now -ZtpStages $store
        $state.provisioning.nodes[1].ztp.sbe.status | Should -Be 'success'
        $state.provisioning.nodes[1].ztp.complete | Should -BeTrue
        $state.provisioning.ztpComplete | Should -BeTrue
        $store['*'] = @{ Restore = $true; SbeEvents = @((& $sbeRec 'StageStarted' 'stage Sbe'), (& $sbeRec 'StageFailed' 'stage Sbe failed: the toolkit stopped')) }
        $state = Get-AzlSonarDeploymentState -Config $cfg -Now $script:Now -ZtpStages $store
        $state.provisioning.nodes[0].status | Should -Be 'error'
        @($state.provisioning.nodes[0].errors) -join ' ' | Should -Match 'SBE and network drivers: stage Sbe failed'
        $state.provisioning.ztpComplete | Should -BeFalse
    }

    It 'provisioning with a ZTP event file: the Device step shows before the edge machine exists' {
        $configObject = New-SonarConfigObject
        $configObject | Add-Member -NotePropertyName ztpEvents -NotePropertyValue ([pscustomobject]@{ path = 'C:\example\ztp-events.jsonl' }) -Force
        $configObject | Add-Member -NotePropertyName provisioningRoute -NotePropertyValue 'simplified' -Force
        $cfg = Read-AzlSonarConfig -Json (ConvertTo-SonarConfigJson $configObject)
        $names = @($cfg.nodes | ForEach-Object { $_.name })
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 404 @{ error = @{ code = 'ResourceNotFound'; message = 'nope' } })
        Add-ArmRoute 'HybridCompute/machines/' (New-SonarArmResponse 404 @{ error = @{ code = 'ResourceNotFound'; message = 'nope' } })
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 200 @{ value = @() })
        $ev = { param($s, $e) [ordered]@{ state = $s; timestamp = '2026-10-10T15:00:00Z'; evidence = $e; level = 'Info' } }
        $store = [hashtable]::Synchronized(@{})
        $store[$names[0]] = @{ Device = [System.Collections.ArrayList]@((& $ev 'DeviceConfigurationSubmitted' 'NIC1 static')) }
        $state = Get-AzlSonarDeploymentState -Config $cfg -Now $script:Now -ZtpStages $store
        $state.provisioning.nodes[0].status | Should -Be 'running'
        @($state.provisioning.nodes[0].tree | ForEach-Object { $_.name }) | Should -Be @('Management address (maintenance environment)')
        $state.provisioning.nodes[1].status | Should -Be 'notstarted'
        @($state.provisioning.nodes[1].tree).Count | Should -Be 0
    }

    It 'provisioning without a ZTP event file: a Provisioned machine is done, as before' {
        $configObject = New-SonarConfigObject
        $cfg = Read-AzlSonarConfig -Json (ConvertTo-SonarConfigJson $configObject)
        $name = @($cfg.nodes)[0].name
        $edgeList = @{ value = @(@{ name = $name; id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example-azl/providers/Microsoft.AzureStackHCI/edgeMachines/$name"
                    properties = @{ provisioningState = 'Succeeded'; machineState = 'Purposed'; connectivityStatus = 'Connected'; arcMachineResourceId = "/subscriptions/x/resourceGroups/y/providers/Microsoft.HybridCompute/machines/$name"; lifecycleDetails = @{ lifecycleStatus = @{ status = 'Provisioned' } } } }) }
        $job = @{ properties = @{ status = 'DeploymentSuccess'; provisioningState = 'Succeeded' } }
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 404 @{ error = @{ code = 'ResourceNotFound'; message = 'nope' } })
        Add-ArmRoute 'HybridCompute/machines/' (New-SonarArmResponse 200 (Get-ArcBody))
        Add-ArmRoute 'jobs/ProvisionOs\?' (New-SonarArmResponse 200 $job)
        Add-ArmRoute 'edgeMachines\?' (New-SonarArmResponse 200 $edgeList)
        $state = Get-AzlSonarDeploymentState -Config $cfg -Now $script:Now -ZtpStages ([hashtable]::Synchronized(@{}))
        $state.provisioning.nodes[0].status | Should -Be 'success'
        $state.provisioning.nodes[0].ztp | Should -BeNullOrEmpty
        $state.provisioning.ztpComplete | Should -BeFalse
        $state.provisioning.readyForValidate | Should -BeFalse
    }

    It 'throws on an ARM error from deploymentSettings' {
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 403 @{ error = @{ code = 'AuthorizationFailed'; message = 'The client does not have authorization.' } })
        { Get-AzlSonarDeploymentState -Config $script:Config -Now $script:Now } | Should -Throw '*GET deploymentSettings for clus01 failed: The client does not have authorization.*'
    }

    It 'reports HTTP 502 when the error body is not JSON' {
        Add-ArmRoute 'deploymentSettings/default' (New-SonarArmResponse 502 '<html>bad gateway</html>')
        { Get-AzlSonarDeploymentState -Config $script:Config -Now $script:Now } | Should -Throw '*failed: HTTP 502*'
    }
}

Describe 'Invoke-AzlSonarPollerLoop keeps pollError on ARM failure' {
    BeforeEach {
        Mock -ModuleName AzlSonar -CommandName Wait-AzlSonarInterval -MockWith { $Shared.Stop = $true }
    }

    It 'publishes the previous state with pollError when ARM returns an error' {
        Mock -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -MockWith {
            [pscustomobject]@{ StatusCode = 403; Content = '{"error":{"code":"AuthorizationFailed","message":"denied"}}' }
        }
        $result = InModuleScope AzlSonar -Parameters @{ Config = $script:Config } {
            param($Config)
            $shared = Initialize-AzlSonarSharedState
            $previous = Get-AzlSonarInitialState -Config $Config
            $previous.phase = 'validation'
            $previous.polledAt = '2026-10-10T18:00:00Z'
            $shared.State = $previous
            Invoke-AzlSonarPollerLoop -Shared $shared -Config $Config
            $shared
        }
        $result.StateVersion | Should -Be 1
        $result.State.phase | Should -Be 'validation' -Because 'the last good state is kept'
        $result.State.polledAt | Should -Be '2026-10-10T18:00:00Z'
        $result.State.pollError.message | Should -BeLike '*denied*'
        $result.State.pollError.at | Should -Match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$'
        ($result.StateJson | ConvertFrom-Json).pollError.message | Should -BeLike '*denied*'
        $result.Timeline.Count | Should -Be 1
    }

    It 'starts from the initial state when the first poll throws (no Az context)' {
        Mock -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -MockWith { throw 'Run Connect-AzAccount to login.' }
        $result = InModuleScope AzlSonar -Parameters @{ Config = $script:Config } {
            param($Config)
            $shared = Initialize-AzlSonarSharedState
            Invoke-AzlSonarPollerLoop -Shared $shared -Config $Config
            $shared
        }
        $result.State.phase | Should -Be 'provisioning'
        $result.State.cluster | Should -Be 'clus01'
        $result.State.pollError.message | Should -BeLike '*Connect-AzAccount*'
    }

    It 'builds the ARM, OS configuration and verification sections from their event stores when the poll throws (N1)' {
        # A Validate monitor with no Az context: the toolkit's event files still show their run.
        Mock -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -MockWith { throw 'Run Connect-AzAccount to login.' }
        $armLines = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixtures/arm-deployment-events.sample.jsonl') | Where-Object { $_ })
        $osLine = @(
            (@{ timestamp = '2026-11-07T19:00:00Z'; node = '*'; stage = 'OsConfiguration'; state = 'RunStarted'; evidence = 'Run started.'; level = 'Info'; runId = 'r1'; seq = 1; mode = 'Apply' } | ConvertTo-Json -Compress)
            (@{ timestamp = '2026-11-07T19:01:00Z'; node = 'node01'; stage = 'OsConfiguration'; step = 'Dns'; state = 'StepApplied'; evidence = 'DNS set.'; level = 'Info'; runId = 'r1'; seq = 2 } | ConvertTo-Json -Compress))
        $result = InModuleScope AzlSonar -Parameters @{ Config = $script:Config; Arm = $armLines; Os = $osLine } {
            param($Config, $Arm, $Os)
            $cfg = [pscustomobject]@{}
            foreach ($p in $Config.PSObject.Properties) { $cfg | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value }
            $cfg | Add-Member -NotePropertyName armEventsPath -NotePropertyValue 'x.jsonl' -Force
            $cfg | Add-Member -NotePropertyName osConfigEventsPath -NotePropertyValue 'y.jsonl' -Force
            $shared = Initialize-AzlSonarSharedState
            # The previous state is from before the events arrived: it has no ARM or OS configuration data.
            $shared.State = Get-AzlSonarInitialState -Config $cfg
            foreach ($l in $Arm) { Add-AzlSonarArmEvent -Store $shared['ArmEvents'] -Line $l }
            foreach ($l in $Os) { Add-AzlSonarOsConfigEvent -Store $shared['OsConfigEvents'] -Line $l }
            Invoke-AzlSonarPollerLoop -Shared $shared -Config $cfg
            $shared
        }
        $result.State.pollError.message | Should -BeLike '*Connect-AzAccount*'
        $result.State.arm.hasData | Should -BeTrue -Because 'the ARM section follows its file, not Azure'
        $result.State.osConfiguration.run.events | Should -BeGreaterThan 0 -Because 'the OS configuration section follows its file too'
        $result.State.Contains('verification') | Should -BeTrue
        $result.State.Contains('discovery') | Should -BeTrue
    }

    It 'clears pollError on the next good poll' {
        Mock -ModuleName AzlSonar -CommandName Invoke-AzRestMethod -MockWith {
            if ($Path -match 'deploymentSettings') { return [pscustomobject]@{ StatusCode = 404; Content = '' } }
            if ($Path -match 'HybridCompute') { return [pscustomobject]@{ StatusCode = 200; Content = '{"properties":{"status":"Connected"}}' } }
            return [pscustomobject]@{ StatusCode = 400; Content = '' }
        }
        $result = InModuleScope AzlSonar -Parameters @{ Config = $script:Config } {
            param($Config)
            $shared = Initialize-AzlSonarSharedState
            $previous = Get-AzlSonarInitialState -Config $Config
            $previous.pollError = [ordered]@{ message = 'old'; at = '2026-10-10T18:00:00Z' }
            $shared.State = $previous
            Invoke-AzlSonarPollerLoop -Shared $shared -Config $Config
            $shared
        }
        $result.State.pollError | Should -BeNullOrEmpty
        $result.State.nodes[0].arcStatus | Should -Be 'Connected'
    }
}

Describe 'Publish-AzlSonarState timeline' {
    It 'adds a snapshot only when more than polledAt or durations changed' {
        $result = InModuleScope AzlSonar -Parameters @{ Config = $script:Config } {
            param($Config)
            $shared = Initialize-AzlSonarSharedState -TimelineMax 2
            $a = Get-AzlSonarInitialState -Config $Config
            $a.polledAt = '2026-10-10T18:00:00Z'
            Publish-AzlSonarState -Shared $shared -State $a
            $b = Get-AzlSonarInitialState -Config $Config
            $b.polledAt = '2026-10-10T18:00:20Z'
            Publish-AzlSonarState -Shared $shared -State $b
            $counts = @($shared.Timeline.Count)
            foreach ($phase in 'validation', 'deployment', 'done') {
                $c = Get-AzlSonarInitialState -Config $Config
                $c.phase = $phase
                Publish-AzlSonarState -Shared $shared -State $c
            }
            $counts += $shared.Timeline.Count
            [pscustomobject]@{ Counts = $counts; Version = $shared.StateVersion; Last = $shared.Timeline[-1]; Dropped = $shared.TimelineDropped; StateJson = $shared.StateJson }
        }
        $result.Counts[0] | Should -Be 1
        $result.Counts[1] | Should -Be 2 -Because 'TimelineMax caps the snapshots'
        $result.Dropped | Should -Be 2 -Because 'four distinct snapshots were taken and two fit'
        ($result.StateJson | ConvertFrom-Json).phase | Should -Be 'done' -Because 'the latest state is kept apart from the capped timeline'
        $result.Version | Should -Be 5
        ($result.Last | ConvertFrom-Json).phase | Should -Be 'done'
    }
}
