Set-StrictMode -Version Latest

# S-20: a simple, stable address (the default). Sonar keeps ONE token per user in a file only that user can read, uses it at every
# start, and keeps the browser's sign-in cookie for a year. -NoStableAddress (or stableAddress: false in the config) goes back to a new
# token at every start and http://localhost:<port>/?t=<token>, for a shared machine. The address to
# bookmark and to tell people is always http://localhost:<port>/ (port 8642 unless -Port is given). Access control stays: another
# account on the machine still has no token and no cookie. To change the token, start with -NewToken (or delete the file).

$script:AzlSonarStableCookieSeconds = 31536000

function Get-AzlSonarStableTokenPath {
    <#
    .SYNOPSIS
        Where the stable access token of the current user is kept (per user, outside any repository).
    .DESCRIPTION
        $env:AZLSONAR_STATE_DIR\access.token when that variable is set. Windows: %LOCALAPPDATA%\AzlSonar\access.token. Linux and macOS: $XDG_STATE_HOME/azlsonar/access.token, else
        ~/.local/state/azlsonar/access.token. Pure: nothing is created.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    # AZLSONAR_STATE_DIR moves the folder (a shared build agent, a test run, a roaming profile).
    if ($env:AZLSONAR_STATE_DIR) { return [System.IO.Path]::Combine($env:AZLSONAR_STATE_DIR, 'access.token') }
    if ($IsWindows) {
        $root = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [Environment]::GetFolderPath('LocalApplicationData') }
        return [System.IO.Path]::Combine($root, 'AzlSonar', 'access.token')
    }
    $state = if ($env:XDG_STATE_HOME) { $env:XDG_STATE_HOME } else { [System.IO.Path]::Combine([Environment]::GetFolderPath('UserProfile'), '.local', 'state') }
    return [System.IO.Path]::Combine($state, 'azlsonar', 'access.token')
}

function Get-AzlSonarStableToken {
    <#
    .SYNOPSIS
        The user's stable access token: read from its private file, or made and stored there when it is missing or not usable.
    .DESCRIPTION
        A file is reused only when it holds just a token (32 lower-case hex characters) and only the current user can read it.
        Anything else (empty, damaged, readable by others) is replaced with a new token. A link at the path is refused.
        Never prints the token.
    .PARAMETER Path
        The token file; default Get-AzlSonarStableTokenPath. Tests give their own.
    .PARAMETER Rotate
        Make a new token even when the file holds a good one (-NewToken).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Called by Sonar at start when the user asked for -StableAddress.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Path = (Get-AzlSonarStableTokenPath), [switch]$Rotate)

    $full = Resolve-AzlSonarTokenFilePath -Path $Path
    $parent = [System.IO.Path]::GetDirectoryName($full)
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) { $null = New-Item -ItemType Directory -Path $parent -Force }
    $item = Get-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
    if ($null -ne $item) {
        if ($item.PSIsContainer -or $item.LinkType -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
            throw "The stable token path is a folder or a link; remove it or move it: $full"
        }
        $content = Get-AzlSonarTokenFileContent -Path $full
        if (-not $Rotate -and $null -ne $content -and (Test-AzlSonarTokenText -Text $content) -and (Test-AzlSonarTokenFileSecure -Path $full).Secure) { return $content }
    }
    $token = New-AzlSonarAccessToken
    $null = New-AzlSonarTokenFile -Path $full -Token $token -Force
    return $token
}

function Resolve-AzlSonarStableAddress {
    <#
    .SYNOPSIS
        Whether the stable address is on. Pure. Default on; the config value, then -NoStableAddress, then -StableAddress decide.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([bool]$ConfigValue = $true, [switch]$Force, [switch]$Off)

    if ($Force -and $Off) { throw 'Give -StableAddress or -NoStableAddress, not both.' }
    if ($Force) { return $true }
    if ($Off) { return $false }
    return $ConfigValue
}
