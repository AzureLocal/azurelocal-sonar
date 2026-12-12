Set-StrictMode -Version Latest

# S-20: a simple, stable address. By default Sonar makes a new access token at every start and prints and opens
# http://localhost:<port>/?t=<token>. With -StableAddress (or stableAddress: true in the config) Sonar keeps ONE token per user in a
# file only that user can read, uses it at every start, and keeps the browser's sign-in cookie for a year. The address to
# bookmark and to tell people is always http://localhost:<port>/ (port 8642 unless -Port is given). Access control stays: another
# account on the machine still has no token and no cookie. To change the token, delete the file; the next start makes a new one.

$script:AzlSonarStableCookieSeconds = 31536000

function Get-AzlSonarStableTokenPath {
    <#
    .SYNOPSIS
        Where the stable access token of the current user is kept (per user, outside any repository).
    .DESCRIPTION
        Windows: %LOCALAPPDATA%\AzlSonar\access.token. Linux and macOS: $XDG_STATE_HOME/azlsonar/access.token, else
        ~/.local/state/azlsonar/access.token. Pure: nothing is created.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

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
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Called by Sonar at start when the user asked for -StableAddress.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Path = (Get-AzlSonarStableTokenPath))

    $full = Resolve-AzlSonarTokenFilePath -Path $Path
    $parent = [System.IO.Path]::GetDirectoryName($full)
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) { $null = New-Item -ItemType Directory -Path $parent -Force }
    $item = Get-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
    if ($null -ne $item) {
        if ($item.PSIsContainer -or $item.LinkType -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
            throw "The stable token path is a folder or a link; remove it or move it: $full"
        }
        $content = Get-AzlSonarTokenFileContent -Path $full
        if ($null -ne $content -and (Test-AzlSonarTokenText -Text $content) -and (Test-AzlSonarTokenFileSecure -Path $full).Secure) { return $content }
    }
    $token = New-AzlSonarAccessToken
    $null = New-AzlSonarTokenFile -Path $full -Token $token -Force
    return $token
}
