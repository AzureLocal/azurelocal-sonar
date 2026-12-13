Set-StrictMode -Version Latest

# Opening the local listener: what to do when the port's URL registration is held by another process (issue 188).
# Read-only: it reads the URL reservations (netsh http show urlacl) and the TCP table; it changes nothing.

function Invoke-AzlSonarNetshUrlAcl {
    <#
    .SYNOPSIS
        Runs "netsh http show urlacl url=<url>" and returns its text lines (Windows only; an empty array elsewhere or on failure).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Url)

    if (-not $IsWindows) { return @() }
    try { return @(& netsh.exe http show urlacl "url=$Url" 2>&1 | ForEach-Object { [string]$_ }) }
    catch { return @() }
}

function Get-AzlSonarPortOwnerProcess {
    <#
    .SYNOPSIS
        The process that listens on a local TCP port, where the operating system tells: @{ Id; Name } or $null.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Port)

    try {
        $connection = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop | Select-Object -First 1)
        if ($connection.Count -eq 0) { return $null }
        $owner = [int]$connection[0].OwningProcess
        $name = ''
        try { $name = [string](Get-Process -Id $owner -ErrorAction Stop).ProcessName } catch { $name = '' }
        return @{ Id = $owner; Name = $name }
    }
    catch { return $null }
}

function Get-AzlSonarUrlAclHolder {
    <#
    .SYNOPSIS
        Describes what holds the registration of the port's URL: the URL reservation (netsh) and the owning process.
    .OUTPUTS
        A hashtable: Port, Reservation (the user or the lines of netsh, or ''), ProcessId, ProcessName, Description.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Port)

    $reservation = ''
    foreach ($url in @("http://localhost:$Port/", "http://127.0.0.1:$Port/", "http://+:$Port/")) {
        $lines = @(Invoke-AzlSonarNetshUrlAcl -Url $url)
        $reserved = @($lines | Where-Object { $_ -match 'Reserved URL\s*:' })
        if ($reserved.Count -gt 0) {
            $user = @($lines | Where-Object { $_ -match 'User:\s*\S' } | Select-Object -First 1)
            $reservation = ('{0}{1}' -f ($reserved[0].Trim()), $(if ($user.Count -gt 0) { ' (' + $user[0].Trim() + ')' } else { '' }))
            break
        }
    }
    $process = Get-AzlSonarPortOwnerProcess -Port $Port
    $parts = [System.Collections.Generic.List[string]]::new()
    if ($reservation) { $parts.Add("URL reservation: $reservation") }
    if ($null -ne $process) { $parts.Add("process holding the port: $($process.Name) (PID $($process.Id))") }
    if ($parts.Count -eq 0) { $parts.Add("nothing could be identified (check: netsh http show urlacl url=http://localhost:$Port/ , and netstat -ano | findstr :$Port)") }
    return @{
        Port        = $Port
        Reservation = $reservation
        ProcessId   = if ($null -ne $process) { [int]$process.Id } else { 0 }
        ProcessName = if ($null -ne $process) { [string]$process.Name } else { '' }
        Description = ($parts -join '; ')
    }
}

function Test-AzlSonarPortFree {
    <#
    .SYNOPSIS
        True when an HttpListener can register and start on both loopback prefixes of the port. The listener is closed again.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][int]$Port)

    $probe = [System.Net.HttpListener]::new()
    try {
        $probe.Prefixes.Add("http://localhost:$Port/")
        $probe.Prefixes.Add("http://127.0.0.1:$Port/")
        $probe.Start()
        return $true
    }
    catch { return $false }
    finally { try { $probe.Close() } catch { Write-Verbose 'Probe listener already closed.' } }
}

function Find-AzlSonarFreePort {
    <#
    .SYNOPSIS
        The next free port above the busy one, within the valid range (up to 65535) and at most -Attempts ports on; 0 when none.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][ValidateRange(1, 65535)][int]$After,
        [ValidateRange(1, 1000)][int]$Attempts = 50
    )

    $last = [Math]::Min(65535, $After + $Attempts)
    for ($candidate = $After + 1; $candidate -le $last; $candidate++) {
        if (Test-AzlSonarPortFree -Port $candidate) { return $candidate }
    }
    return 0
}

function Start-AzlSonarListener {
    <#
    .SYNOPSIS
        Starts the loopback HttpListener. When the port's URL registration is held by another process it says what holds it and
        offers the next free port (asks when interactive, takes it with -AutoPort, otherwise stops with the port to give as -Port).
    .OUTPUTS
        A hashtable: Listener (started), Port (the port really used), Changed (true when it is not the one asked for).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Opens a loopback listener in this process only; nothing outside the process changes.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateRange(1, 65535)][int]$Port,
        [switch]$AutoPort,
        [switch]$Ask
    )

    $current = $Port
    while ($true) {
        $listener = [System.Net.HttpListener]::new()
        $listener.Prefixes.Add("http://localhost:$current/")
        $listener.Prefixes.Add("http://127.0.0.1:$current/")
        try {
            $listener.Start()
            return @{ Listener = $listener; Port = $current; Changed = ($current -ne $Port) }
        }
        catch {
            $reason = $_.Exception.Message
            $listener.Close()
        }

        $holder = Get-AzlSonarUrlAclHolder -Port $current
        $next = Find-AzlSonarFreePort -After $current
        $explain = "Port $current is not available for http://localhost:$current/ ($reason). What holds it: $($holder.Description)."
        if ($next -eq 0) {
            throw "$explain No free port was found above $current. Free the port or choose another with -Port."
        }
        if ($AutoPort) {
            Write-Warning "$explain Using the next free port, $next (-AutoPort)."
            $current = $next
            continue
        }
        if ($Ask) {
            Write-Warning $explain
            $answer = ([string](Read-Host -Prompt "Use the next free port, $next, instead? [Y/n]")).Trim()
            if ($answer -eq '' -or $answer -match '^(y|yes)$') { $current = $next; continue }
            throw "Cannot listen on port $current. Stop what holds it, or start again with -Port $next (or any free port)."
        }
        throw "$explain The next free port is ${next}: start again with -Port $next, or add -AutoPort to take the next free port by itself."
    }
}
