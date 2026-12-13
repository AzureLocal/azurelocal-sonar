#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
Set-StrictMode -Version Latest

# Issue 188: the port's URL registration is held by another process. Mocks for netsh and the TCP table; the only real
# network use is a loopback HttpListener on a free port that a test occupies itself.

BeforeAll {
    Set-StrictMode -Version Latest
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    Import-SonarTestModule
    function Get-FreeTestPort {
        $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $l.Start(); $p = ([System.Net.IPEndPoint]$l.LocalEndpoint).Port; $l.Stop(); return $p
    }
}

Describe 'Get-AzlSonarUrlAclHolder' {
    It 'reports the URL reservation and the owning process' {
        $text = InModuleScope AzlSonar {
            Mock Invoke-AzlSonarNetshUrlAcl { @('Reserved URL            : http://localhost:8642/', '    User: DOMAIN\someone') }
            Mock Get-AzlSonarPortOwnerProcess { @{ Id = 4242; Name = 'examplehost' } }
            Get-AzlSonarUrlAclHolder -Port 8642
        }
        $text.Description | Should -Match 'URL reservation: Reserved URL\s*: http://localhost:8642/ \(User: DOMAIN\\someone\)'
        $text.Description | Should -Match 'examplehost \(PID 4242\)'
        $text.ProcessId | Should -Be 4242
    }

    It 'says nothing could be identified, and how to check, when netsh and the TCP table tell nothing' {
        $holder = InModuleScope AzlSonar {
            Mock Invoke-AzlSonarNetshUrlAcl { @() }
            Mock Get-AzlSonarPortOwnerProcess { $null }
            Get-AzlSonarUrlAclHolder -Port 8642
        }
        $holder.Description | Should -Match 'nothing could be identified'
        $holder.Description | Should -Match 'netsh http show urlacl'
        $holder.ProcessId | Should -Be 0
    }
}

Describe 'Find-AzlSonarFreePort' {
    It 'skips busy ports and returns the first free one above' {
        $next = InModuleScope AzlSonar {
            Mock Test-AzlSonarPortFree { $Port -ge 9003 }
            Find-AzlSonarFreePort -After 9000
        }
        $next | Should -Be 9003
    }

    It 'stays inside the valid range: nothing above 65535' {
        InModuleScope AzlSonar {
            Mock Test-AzlSonarPortFree { $false }
            Find-AzlSonarFreePort -After 65535 | Should -Be 0
            Find-AzlSonarFreePort -After 65534 | Should -Be 0
        }
    }

    It 'gives 0 when nothing is free within the attempts' {
        InModuleScope AzlSonar {
            Mock Test-AzlSonarPortFree { $false }
            Find-AzlSonarFreePort -After 9000 -Attempts 5 | Should -Be 0
            Should -Invoke Test-AzlSonarPortFree -Times 5 -Exactly
        }
    }
}

Describe 'Start-AzlSonarListener' {
    BeforeEach {
        $script:Busy = Get-FreeTestPort
        $script:Holder = [System.Net.HttpListener]::new()
        $script:Holder.Prefixes.Add("http://localhost:$($script:Busy)/")
        $script:Holder.Prefixes.Add("http://127.0.0.1:$($script:Busy)/")
        $script:Holder.Start()
    }
    AfterEach {
        $script:Holder.Close()
    }

    It 'starts on the port asked for when it is free' {
        $free = Get-FreeTestPort
        $result = InModuleScope AzlSonar -Parameters @{ Port = $free } { param($Port) $r = Start-AzlSonarListener -Port $Port; $r.Listener.Close(); @{ Port = $r.Port; Changed = $r.Changed } }
        $result.Port | Should -Be $free
        $result.Changed | Should -BeFalse
    }

    It 'non-interactive: stops, says what holds the port and names the next free port and -Port' {
        $message = InModuleScope AzlSonar -Parameters @{ Port = $script:Busy } {
            param($Port)
            Mock Get-AzlSonarUrlAclHolder { @{ Description = 'process holding the port: examplehost (PID 4242)' } }
            Mock Find-AzlSonarFreePort { 51234 }
            try { Start-AzlSonarListener -Port $Port; 'no error' } catch { $_.Exception.Message }
        }
        $message | Should -Match "Port $($script:Busy) is not available"
        $message | Should -Match 'examplehost \(PID 4242\)'
        $message | Should -Match '-Port 51234'
        $message | Should -Match '-AutoPort'
    }

    It '-AutoPort takes the next free port with a warning, and the listener answers there' {
        $result = InModuleScope AzlSonar -Parameters @{ Port = $script:Busy } {
            param($Port)
            Mock Get-AzlSonarUrlAclHolder { @{ Description = 'process holding the port: examplehost (PID 4242)' } }
            $r = Start-AzlSonarListener -Port $Port -AutoPort -WarningVariable w -WarningAction SilentlyContinue
            $listening = $r.Listener.IsListening
            $r.Listener.Close()
            @{ Port = $r.Port; Changed = $r.Changed; Listening = $listening; Warning = ($w -join ' ') }
        }
        $result.Changed | Should -BeTrue
        $result.Port | Should -BeGreaterThan $script:Busy
        $result.Listening | Should -BeTrue
        $result.Warning | Should -Match 'Using the next free port'
    }

    It 'interactive: yes takes the next free port, no stops' {
        $yes = InModuleScope AzlSonar -Parameters @{ Port = $script:Busy } {
            param($Port)
            Mock Get-AzlSonarUrlAclHolder { @{ Description = 'x' } }
            Mock Read-Host { 'y' }
            $r = Start-AzlSonarListener -Port $Port -Ask -WarningAction SilentlyContinue
            $r.Listener.Close(); $r.Changed
        }
        $yes | Should -BeTrue
        $no = InModuleScope AzlSonar -Parameters @{ Port = $script:Busy } {
            param($Port)
            Mock Get-AzlSonarUrlAclHolder { @{ Description = 'x' } }
            Mock Read-Host { 'n' }
            try { Start-AzlSonarListener -Port $Port -Ask -WarningAction SilentlyContinue; 'started' } catch { $_.Exception.Message }
        }
        $no | Should -Match 'Cannot listen on port'
        $no | Should -Match '-Port '
    }

    It 'no free port above: says so' {
        $message = InModuleScope AzlSonar -Parameters @{ Port = $script:Busy } {
            param($Port)
            Mock Get-AzlSonarUrlAclHolder { @{ Description = 'x' } }
            Mock Find-AzlSonarFreePort { 0 }
            try { Start-AzlSonarListener -Port $Port -AutoPort; 'no error' } catch { $_.Exception.Message }
        }
        $message | Should -Match 'No free port was found'
    }
}
