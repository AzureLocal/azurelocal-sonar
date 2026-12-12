#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
Set-StrictMode -Version Latest

# S-20: the stable address, on by default (-NoStableAddress / stableAddress false turn it off, -NewToken rotates). One access token per user in a private file, reused at every start, so the address is
# always http://localhost:<port>/. No Azure, no node.

BeforeAll {
    Set-StrictMode -Version Latest
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    Import-SonarTestModule
}

Describe 'Get-AzlSonarStableTokenPath' {
    It 'is a per-user path outside the repository' {
        $path = InModuleScope AzlSonar { Get-AzlSonarStableTokenPath }
        $path | Should -BeLike '*access.token'
        $path | Should -Not -BeLike "$($script:SonarRepoRoot)*"
    }
}

Describe 'Get-AzlSonarStableToken' {
    It 'makes a token the first time and returns the same one every time after' {
        $path = Join-Path $TestDrive 'sub/access.token'
        $first = InModuleScope AzlSonar -Parameters @{ P = $path } { param($P) Get-AzlSonarStableToken -Path $P }
        $first | Should -Match '^[0-9a-f]{32}$'
        $second = InModuleScope AzlSonar -Parameters @{ P = $path } { param($P) Get-AzlSonarStableToken -Path $P }
        $second | Should -BeExactly $first
        [System.IO.File]::ReadAllText($path) | Should -BeExactly $first
        InModuleScope AzlSonar -Parameters @{ P = $path } { param($P) (Test-AzlSonarTokenFileSecure -Path $P).Secure } | Should -BeTrue
    }

    It 'replaces a file that is damaged' {
        $path = Join-Path $TestDrive 'damaged.token'
        Set-Content -LiteralPath $path -Value 'not a token' -NoNewline
        $token = InModuleScope AzlSonar -Parameters @{ P = $path } { param($P) Get-AzlSonarStableToken -Path $P }
        $token | Should -Match '^[0-9a-f]{32}$'
        [System.IO.File]::ReadAllText($path) | Should -BeExactly $token
    }

    It 'replaces a token file that other accounts can read (Linux mode)' -Skip:$IsWindows {
        $path = Join-Path $TestDrive 'open.token'
        Set-Content -LiteralPath $path -Value 'aaaabbbbccccddddeeeeffff00001111' -NoNewline
        [System.IO.File]::SetUnixFileMode($path, [System.IO.UnixFileMode]::UserRead -bor [System.IO.UnixFileMode]::UserWrite -bor [System.IO.UnixFileMode]::OtherRead)
        $token = InModuleScope AzlSonar -Parameters @{ P = $path } { param($P) Get-AzlSonarStableToken -Path $P }
        $token | Should -Not -Be 'aaaabbbbccccddddeeeeffff00001111'
    }

    It 'refuses a folder at the path' {
        $path = Join-Path $TestDrive 'folder.token'
        $null = New-Item -ItemType Directory -Path $path
        { InModuleScope AzlSonar -Parameters @{ P = $path } { param($P) Get-AzlSonarStableToken -Path $P } } | Should -Throw '*folder or a link*'
    }
}

Describe 'stableAddress in the config' {
    BeforeAll {
        function Get-StableConfigPath {
            param($Value)
            $object = New-SonarConfigObject
            if ($null -ne $Value) { $object | Add-Member -NotePropertyName stableAddress -NotePropertyValue $Value -Force }
            $path = Join-Path $TestDrive ("cfg-{0}.json" -f [guid]::NewGuid().ToString('N'))
            ConvertTo-SonarConfigJson $object | Set-Content -LiteralPath $path
            return $path
        }
    }

    It 'is on by default and read when set' {
        (Read-AzlSonarConfig -Path (Get-StableConfigPath $null)).stableAddress | Should -BeTrue
        (Read-AzlSonarConfig -Path (Get-StableConfigPath $false)).stableAddress | Should -BeFalse
    }

    It 'must be true or false' {
        $problems = @(InModuleScope AzlSonar -Parameters @{ P = (Get-StableConfigPath 'yes') } { param($P) Test-AzlSonarConfig -Path $P })
        ($problems -join ' ') | Should -BeLike '*stableAddress must be true or false*'
    }
}

Describe 'Start-AzlSonar.ps1 -StableAddress' {
    It 'has the parameter and passes it on' {
        $path = Join-Path $script:SonarRepoRoot 'Start-AzlSonar.ps1'
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        $names = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        foreach ($n in 'StableAddress', 'NoStableAddress', 'NewToken') { $names | Should -Contain $n }
        (Get-Content -LiteralPath $path -Raw) | Should -Match 'serverParameters\.NewToken'
        (Get-Content -LiteralPath $path -Raw) | Should -Match 'serverParameters\.StableAddress'
    }
}

Describe 'the stable address is the default and can be turned off' {
    It 'is on with no setting, off with -NoStableAddress or config false, back on with -StableAddress' {
        InModuleScope AzlSonar { Resolve-AzlSonarStableAddress } | Should -BeTrue
        InModuleScope AzlSonar { Resolve-AzlSonarStableAddress -Off } | Should -BeFalse
        InModuleScope AzlSonar { Resolve-AzlSonarStableAddress -ConfigValue $false } | Should -BeFalse
        InModuleScope AzlSonar { Resolve-AzlSonarStableAddress -ConfigValue $false -Force } | Should -BeTrue
        { InModuleScope AzlSonar { Resolve-AzlSonarStableAddress -Force -Off } } | Should -Throw '*not both*'
    }

    It '-NewToken makes a different token and stores it' {
        $path = Join-Path $TestDrive 'rotate.token'
        $first = InModuleScope AzlSonar -Parameters @{ P = $path } { param($P) Get-AzlSonarStableToken -Path $P }
        $second = InModuleScope AzlSonar -Parameters @{ P = $path } { param($P) Get-AzlSonarStableToken -Path $P -Rotate }
        $second | Should -Not -Be $first
        [System.IO.File]::ReadAllText($path) | Should -BeExactly $second
        InModuleScope AzlSonar -Parameters @{ P = $path } { param($P) Get-AzlSonarStableToken -Path $P } | Should -BeExactly $second
    }
}
