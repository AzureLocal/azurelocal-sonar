Set-StrictMode -Version Latest

# Solution update events (azurelocal-toolkit Get-AvailableSolutionUpdate.ps1 and Start-AzureLocalSolutionUpdate.ps1, gap K9):
# the update scripts append what they do to update-events.jsonl in the one shared events folder (deployment.events_directory,
# else <ProgramData>\AzureLocalToolkit\<cluster.name>\events), one object per line, in the envelope every toolkit feed uses:
# { timestamp (UTC round trip), node ('*' for the run, else a node name), stage 'SolutionUpdate', step, state, evidence,
#   level (Info|Warning|Error), nextAction, schemaVersion, runId, mode (Check|Plan|WhatIf|Install), cluster, ...data }.
# Sonar follows that file (local, read-only, no Azure), shows each event in the log pane (file 'update-events') and builds an
# offline update view from it (Get-AzlSonarUpdateEventState): one stage per step the run names, in the order first seen.
# The reader does not depend on a fixed list of states, so the update scripts can add one without a Sonar release:
#   RunStarted starts a run (a new runId, or no runId, starts over); RunCompleted (exitCode) and RunFailed end it.
#   A stage's status is data.status when the line gives one (notstarted, running, success, error, skipped), else data.result
#   (Passed, Failed, Warning, Skipped), else the level (Error), else the state's last word: ...Failed, ...Refused, ...TimedOut
#   are error; ...Skipped is skipped; ...Started, ...Running, ...Progress, ...Waiting, ...Submitted, ...Installing and
#   ...Preparing are running; anything else is success. data.update / data.updateName and data.version name the update.
# The Azure update track stays the source when Azure reports a run (it has the real step tree); the events fill the Update
# view when Azure has no data or cannot be reached (an offline run, -WhatIf, a run before the cluster reports).

$script:AzlSonarUpdateEventRunKey = '*'
$script:AzlSonarUpdateEventFile = 'update-events'
$script:AzlSonarUpdateEventFileName = 'update-events.jsonl'
$script:AzlSonarUpdateEventStages = 'SolutionUpdate', 'Update'
$script:AzlSonarUpdateEventMaxSteps = 400

function Resolve-AzlSonarUpdateEventsFile {
    <#
    .SYNOPSIS
        The update event file the config follows: updateEventsPath, else the update-events.jsonl that the events folder of the other
        toolkit feeds (armEventsPath, osConfigEventsPath, verificationEventsPath) already holds. '' when there is none.
    .DESCRIPTION
        updateEventsPath is returned as it is, whether the file exists yet or not (the toolkit's update script creates it). The
        folder search needs the file to be there: a folder that merely might get one later is not a source.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Config)

    if ($null -eq $Config) { return '' }
    $configured = [string](Get-AzlSonarMember $Config 'updateEventsPath' '')
    if ($configured.Trim()) { return $configured }
    foreach ($key in 'armEventsPath', 'osConfigEventsPath', 'verificationEventsPath') {
        $p = [string](Get-AzlSonarMember $Config $key '')
        if (-not $p.Trim()) { continue }
        $dir = if (Test-Path -LiteralPath $p -PathType Container) { $p } else { Split-Path -Parent $p }
        if (-not $dir) { continue }
        $candidate = Join-Path -Path $dir -ChildPath $script:AzlSonarUpdateEventFileName
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    return ''
}

function Get-AzlSonarUpdateOfflineState {
    <#
    .SYNOPSIS
        The state of the Update monitor when nobody is signed in to Azure: the toolkit's update events only, with the Azure live poll
        marked as not connected (a plain fact, never an error: pollError stays $null).
    .DESCRIPTION
        Built from the same pieces as the connected Update monitor (the update view from the events, the phase moving to update
        or failed), with no Azure call and no node. update.azure is { connected: false, status: 'notconnected', message }; the
        update object is the events' view (source 'events'), or, before the toolkit has written a line, one that says Sonar is
        waiting for them. The machine cards stay Unknown: they come from Azure.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][object]$Config,
        [AllowNull()][System.Collections.IDictionary]$UpdateEvents,
        [datetime]$Now = [datetime]::UtcNow
    )

    $state = Get-AzlSonarInitialState -Config $Config
    $events = Get-AzlSonarUpdateEventSection -Config $Config -Store $UpdateEvents
    $message = 'The Azure live poll is not connected: nobody is signed in to Azure in this PowerShell session. Sonar shows the toolkit''s update events only. To add what Azure and the cluster say about the update, run Connect-AzAccount and start Sonar again.'
    $azure = [ordered]@{ connected = $false; status = 'notconnected'; message = $message }
    $base = [ordered]@{
        verified = $false; source = 'events'; status = 'notstarted'; phase = 'idle'; level = 'neutral'
        label = 'Waiting for the toolkit''s update events (Azure is not connected)'
        ran = $false; nextAction = $null; summary = $null; active = $null; updates = @(); runs = @(); run = $null
        tree = @(); counts = (Measure-AzlSonarStepTree -Tree @()); local = $null; sources = $null; azure = $azure
    }
    $update = Merge-AzlSonarUpdateEvent -Update $base -Events $events
    $move = Resolve-AzlSonarUpdatePhase -Update $update -Phase 'update' -ActivePhase 'update' -Standalone
    $state.phase = $move.phase
    $state.activePhase = $move.activePhase
    $state.track = 'update'
    $state.update = $update
    $state.updateEvents = $events
    $state.current = Get-AzlSonarCurrentStep -Tree @($update.tree) -Phase 'update'
    $state.polledAt = Format-AzlSonarDate $Now.ToUniversalTime()
    return $state
}

function ConvertFrom-AzlSonarUpdateEventLine {
    <#
    .SYNOPSIS
        Parses one line of the update event file into { node, state, step, when, timestamp, evidence, level, nextAction, runId,
        mode, cluster, data }, or $null when it is not an event (no node or state, or another stage).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()][AllowEmptyString()][string]$Line)

    if ([string]::IsNullOrWhiteSpace($Line)) { return $null }
    $raw = $null
    try { $raw = ConvertFrom-Json -InputObject $Line -AsHashtable -Depth 8 } catch { return $null }
    if ($raw -isnot [System.Collections.IDictionary]) { return $null }
    $get = { param($k, $d) if ($raw.Contains($k) -and $null -ne $raw[$k]) { $raw[$k] } else { $d } }
    $node = [string](& $get 'node' '')
    $state = [string](& $get 'state' '')
    if (-not $node -or -not $state) { return $null }
    $stage = [string](& $get 'stage' 'SolutionUpdate')
    if ($stage -and $stage -notin $script:AzlSonarUpdateEventStages) { return $null }
    $when = ConvertTo-AzlSonarUtcDate (& $get 'timestamp' '')
    $level = [string](& $get 'level' 'Info')
    if ($level -notin 'Info', 'Warning', 'Error') { $level = 'Info' }
    $standard = 'node', 'state', 'stage', 'step', 'timestamp', 'evidence', 'level', 'nextAction', 'runId', 'mode', 'cluster'
    $data = @{}
    foreach ($k in $raw.Keys) { if ([string]$k -notin $standard) { $data[[string]$k] = $raw[$k] } }
    return @{
        node = $node; state = $state; step = [string](& $get 'step' ''); when = $when
        timestamp = $(if ($when) { $when.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [cultureinfo]::InvariantCulture) } else { '' })
        evidence = [string](& $get 'evidence' ''); level = $level; nextAction = [string](& $get 'nextAction' '')
        runId = [string](& $get 'runId' ''); mode = [string](& $get 'mode' ''); cluster = [string](& $get 'cluster' ''); data = $data
    }
}

function ConvertFrom-AzlSonarUpdateEvent {
    <#
    .SYNOPSIS
        One event line of the update event file as a log line { file, text, level }, or $null when the line is not an event.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()][AllowEmptyString()][string]$Line)

    $e = ConvertFrom-AzlSonarUpdateEventLine -Line $Line
    if ($null -eq $e) { return $null }
    $prefix = if ($e.when) { $e.when.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [cultureinfo]::InvariantCulture) + ' ' } else { '' }
    $text = "${prefix}[update] $($e.node) $($e.state)"
    if ($e.step) { $text += " ($($e.step))" }
    if ($e.evidence) { $text += ": $($e.evidence)" }
    if ($e.nextAction) { $text += " -> next: $($e.nextAction)" }
    return @{ file = $script:AzlSonarUpdateEventFile; text = $text; level = ([string]$e.level).ToLowerInvariant() }
}

function Get-AzlSonarUpdateEventStatus {
    <#
    .SYNOPSIS
        The step status (notstarted, running, success, error, skipped) one update event gives its stage. Pure.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$State, [string]$Level = 'Info', [AllowNull()][hashtable]$Data)

    if ($null -ne $Data) {
        $given = ([string]$(if ($Data.ContainsKey('status')) { $Data['status'] } else { '' })).ToLowerInvariant()
        if ($given -in 'notstarted', 'running', 'success', 'error', 'skipped') { return $given }
        $result = ([string]$(if ($Data.ContainsKey('result')) { $Data['result'] } else { '' })).ToLowerInvariant()
        switch ($result) { 'passed' { return 'success' } 'warning' { return 'success' } 'failed' { return 'error' } 'skipped' { return 'skipped' } }
    }
    if ($Level -eq 'Error') { return 'error' }
    if ($State -match '(Failed|Refused|TimedOut)$') { return 'error' }
    if ($State -match 'Skipped$') { return 'skipped' }
    if ($State -match '(Started|Running|Progress|Waiting|Submitted|Installing|Preparing)$') { return 'running' }
    return 'success'
}

function Add-AzlSonarUpdateEvent {
    <#
    .SYNOPSIS
        Records one event line in the update store ('*': the run with its stages). Each change stores a new run object.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Store,
        [AllowNull()][AllowEmptyString()][string]$Line
    )

    $e = ConvertFrom-AzlSonarUpdateEventLine -Line $Line
    if ($null -eq $e) { return }
    $key = $script:AzlSonarUpdateEventRunKey
    $old = if ($Store.Contains($key)) { $Store[$key] } else { $null }
    $newRun = ($null -eq $old) -or ($e.state -eq 'RunStarted' -and (-not $e.runId -or $e.runId -ne [string]$old['RunId'] -or $null -ne $old['Completed']))
    if ($null -ne $old -and -not $newRun -and $e.runId -and $old['RunId'] -and $e.runId -ne [string]$old['RunId']) {
        # A line of another run that has no RunStarted in view: an older run's tail; counted, not shown.
        $copy = @{}; foreach ($k in $old.Keys) { $copy[$k] = $old[$k] }
        $copy['Stale'] = [int]$copy['Stale'] + 1
        $Store[$key] = $copy
        return
    }
    $run = @{}
    if ($newRun) {
        $run = @{ RunId = $e.runId; Mode = $e.mode; Cluster = $e.cluster; Started = $e.timestamp; Completed = $null; ExitCode = $null; Failed = $false
            Events = 0; Stale = 0; LastEventAt = $e.timestamp; Update = ''; Version = ''; Verdict = ''; Message = ''; NextAction = ''; Order = [string[]]@(); Steps = @{} }
    }
    else { foreach ($k in $old.Keys) { $run[$k] = $old[$k] } }
    $run['Events'] = [int]$run['Events'] + 1
    $run['LastEventAt'] = $e.timestamp
    if ($e.mode -and -not $run['Mode']) { $run['Mode'] = $e.mode }
    if ($e.cluster -and -not $run['Cluster']) { $run['Cluster'] = $e.cluster }
    foreach ($k in 'update', 'updateName') { if ($e.data.ContainsKey($k) -and $e.data[$k]) { $run['Update'] = [string]$e.data[$k] } }
    if ($e.data.ContainsKey('version') -and $e.data['version']) { $run['Version'] = [string]$e.data['version'] }
    # The Check script's own verdict (UpToDate, UpdateAvailable, AttentionNeeded ...) comes with its closing line.
    if ($e.data.ContainsKey('verdict') -and $e.data['verdict']) { $run['Verdict'] = [string]$e.data['verdict'] }
    # The run's message and next action: the newest error or next action that says something. A closing RunCompleted or RunFailed
    # only restates the verdict, so it never replaces what an earlier line said (the failed update, the environment state).
    $closing = $e.state -in 'RunCompleted', 'RunFailed'
    if (($e.level -eq 'Error' -or $e.nextAction) -and $e.evidence -and (-not $closing -or -not $run['Message'])) { $run['Message'] = $e.evidence }
    if ($e.nextAction) { $run['NextAction'] = $e.nextAction }
    switch ($e.state) {
        'RunCompleted' {
            $run['Completed'] = $e.timestamp
            if ($e.data.ContainsKey('exitCode') -and "$($e.data['exitCode'])" -match '^-?\d+$') { $run['ExitCode'] = [int]$e.data['exitCode'] }
            if ($e.level -eq 'Error' -or ($null -ne $run['ExitCode'] -and [int]$run['ExitCode'] -ne 0)) { $run['Failed'] = $true }
        }
        'RunFailed' {
            $run['Completed'] = $e.timestamp; $run['Failed'] = $true
            # The toolkit's RunFailed carries the exit code too (1: the cluster could not be read, or the Check's verdict is AttentionNeeded; 2: a value is wrong).
            if ($e.data.ContainsKey('exitCode') -and "$($e.data['exitCode'])" -match '^-?\d+$') { $run['ExitCode'] = [int]$e.data['exitCode'] }
        }
    }
    # The run's own lines are the run, not a stage of it (the toolkit writes them with step 'Run').
    if ($e.state -notin 'RunStarted', 'RunCompleted', 'RunFailed' -or ($e.step -and $e.step -ne 'Run')) {
        $id = if ($e.step) { $e.step } else { $e.state }
        # The toolkit writes one 'Update' line per update it found or planned: each update is its own stage, not the last one over the others.
        $updateOf = ''
        foreach ($k in 'updateName', 'update') { if ($e.data.ContainsKey($k) -and $e.data[$k]) { $updateOf = [string]$e.data[$k]; break } }
        if ($id -eq 'Update' -and $updateOf) { $id = "Update $updateOf" }
        $steps = @{}; foreach ($k in $run['Steps'].Keys) { $steps[$k] = $run['Steps'][$k] }
        $order = [System.Collections.Generic.List[string]]::new([string[]]@($run['Order']))
        $prev = if ($steps.ContainsKey($id)) { $steps[$id] } else { $null }
        if ($null -eq $prev -and $order.Count -ge $script:AzlSonarUpdateEventMaxSteps) { $Store[$key] = $run; return }
        $status = Get-AzlSonarUpdateEventStatus -State $e.state -Level $e.level -Data $e.data
        $name = [string]$(if ($e.data.ContainsKey('stepName') -and $e.data['stepName']) { $e.data['stepName'] } elseif ($null -ne $prev) { $prev['Name'] } else { ([regex]::Replace($id, '(?<=[a-z0-9])(?=[A-Z])', ' ')).Trim() })
        $step = @{
            Id = $id; Name = $name; Status = $status; State = $e.state; Node = $e.node; Message = $e.evidence; NextAction = $e.nextAction
            Start = $(if ($null -ne $prev -and $prev['Start']) { $prev['Start'] } else { $e.timestamp })
            End = $(if ($status -in 'success', 'error', 'skipped') { $e.timestamp } else { $null })
            Progress = $(if ($e.data.ContainsKey('progressPercentage') -and "$($e.data['progressPercentage'])" -match '^\d+(\.\d+)?$') { [double]$e.data['progressPercentage'] } elseif ($null -ne $prev) { $prev['Progress'] } else { $null })
        }
        if ($null -eq $prev) { $order.Add($id) }
        $steps[$id] = $step
        $run['Steps'] = $steps
        $run['Order'] = $order.ToArray()
    }
    $Store[$key] = $run
}

function Invoke-AzlSonarUpdateEventLoop {
    <#
    .SYNOPSIS
        Background loop: follows the update event file, adds each event to the log pane and to the store until the stop flag is set.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Shared,
        [Parameter(Mandatory)][object]$Config,
        [double]$PollSeconds = 2
    )

    $path = [string](Get-AzlSonarMember $Config 'updateEventsPath' '')
    if (-not $path) { return }
    $offset = [long]0
    while (-not $Shared.Stop) {
        try {
            # The infrastructure file was edited and the path re-resolved (Update-AzlSonarFeedPath): follow the new file from its start.
            $current = [string](Get-AzlSonarMember $Config 'updateEventsPath' '')
            if ($current -and $current -ne $path) {
                $path = $current; $offset = [long]0
                if ($Shared.Contains('UpdateEvents')) { foreach ($k in @($Shared['UpdateEvents'].Keys)) { $Shared['UpdateEvents'].Remove($k) } }
            }
            $chunk = Read-AzlSonarArmEventChunk -Path $path -Offset $offset
            if ($chunk.Truncated -and $Shared.Contains('UpdateEvents')) { foreach ($k in @($Shared['UpdateEvents'].Keys)) { $Shared['UpdateEvents'].Remove($k) } }
            $offset = [long]$chunk.Offset
            $lines = foreach ($raw in $chunk.Lines) { ConvertFrom-AzlSonarUpdateEvent -Line $raw }
            if (@($lines).Count -gt 0) { Add-AzlSonarLogLine -Shared $Shared -Line @($lines) }
            if ($Shared.Contains('UpdateEvents')) { foreach ($raw in $chunk.Lines) { Add-AzlSonarUpdateEvent -Store $Shared['UpdateEvents'] -Line $raw } }
        }
        catch { Write-Verbose "Update event file poll failed: $($_.Exception.Message)" }
        Wait-AzlSonarInterval -Shared $Shared -Seconds $PollSeconds
    }
}

function Get-AzlSonarUpdateEventState {
    <#
    .SYNOPSIS
        The updateEvents object of /api/state, from the update event store. Pure.
    .DESCRIPTION
        { configured, hasData, status (notstarted|running|success|error), phase (preparing, installing, failed, available,
        idle), level (run|error|ok|neutral), label, plan (true for a Check, Plan or WhatIf run: nothing was installed),
        run{runId, mode, verdict, cluster, started, completed, exitCode, lastEventAt, events, stale, update, version, message,
        nextAction}, tree (one step per stage), counts }.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [AllowNull()][System.Collections.IDictionary]$Store,
        [Parameter(Mandatory)][object]$Config
    )

    $configured = [bool][string](Get-AzlSonarMember $Config 'updateEventsPath' '')
    $run = if ($null -ne $Store -and $Store.Contains($script:AzlSonarUpdateEventRunKey)) { $Store[$script:AzlSonarUpdateEventRunKey] } else { $null }
    if ($null -eq $run) {
        return [ordered]@{ configured = $configured; hasData = $false; status = 'notstarted'; phase = 'idle'; level = 'neutral'; label = ''; plan = $false; run = $null; tree = @(); counts = (Measure-AzlSonarStepTree -Tree @()) }
    }
    $tree = @(foreach ($id in @($run['Order'])) {
            $s = $run['Steps'][$id]
            [ordered]@{
                id = "upd.$id"; name = [string]$s['Name']; description = (Protect-AzlSonarText -Text ([string]$s['Message'])); status = [string]$s['Status']; rawStatus = [string]$s['State']
                start = $s['Start']; end = $s['End']; durationSeconds = $null; progressPercentage = $s['Progress']
                errors = @($(if ($s['Status'] -eq 'error' -and $s['Message']) { Protect-AzlSonarText -Text ([string]$s['Message']) })); children = @()
            }
        })
    $mode = [string]$run['Mode']
    $plan = $mode -in 'Check', 'Plan', 'WhatIf'
    $anyError = @($tree | Where-Object { $_.status -eq 'error' }).Count -gt 0
    $done = $null -ne $run['Completed']
    $status = if ($done) { if ([bool]$run['Failed'] -or $anyError) { 'error' } else { 'success' } } elseif ($anyError) { 'error' } else { 'running' }
    # The Check script's verdict says more than the stages do: an update that is running on the cluster is not "available".
    $verdict = [string]$run['Verdict']
    # An install the script submitted (it does not wait): the update is now running on the cluster and Azure shows its steps.
    $submitted = -not $plan -and $status -eq 'success' -and @($run['Steps'].Values | Where-Object { $_['State'] -eq 'UpdateStarted' }).Count -gt 0
    # An update that is already running when the script looks (Check: verdict UpdateRunning, UpdateFollow lines; the install script: UpdateAlreadyRunning) is running, whatever the mode.
    $already = $status -eq 'success' -and ($verdict -eq 'UpdateRunning' -or @($run['Steps'].Values | Where-Object { $_['State'] -in 'UpdateAlreadyRunning', 'UpdateFollow' }).Count -gt 0)
    $running = $already -or $submitted
    $phase = switch ($status) { 'error' { 'failed' } 'running' { $(if ($plan) { 'preparing' } else { 'installing' }) } default { $(if ($running) { 'installing' } elseif ($plan) { $(if ($run['Update']) { 'available' } else { 'idle' }) } else { 'idle' }) } }
    # A finished Check or WhatIf run that found an update is neutral (Azure's own "Update available" is too): the update waits for an
    # order. One that found nothing to do is ok.
    $offered = $plan -and $status -eq 'success' -and [bool]$run['Update']
    $level = switch ($status) { 'error' { 'error' } 'running' { 'run' } 'success' { $(if ($running) { 'run' } elseif ($offered) { 'neutral' } else { 'ok' }) } default { 'neutral' } }
    $what = if ($run['Update']) { "$($run['Update'])$(if ($run['Version'] -and $run['Version'] -ne $run['Update']) { " ($($run['Version']))" })" } else { 'the solution update' }
    $label = switch ($status) {
        'running' { $(if ($plan) { "Checking $what (toolkit $mode run, read from the update events)" } else { "Installing $what (read from the update events)" }) }
        'error' { "The toolkit's update run failed$(if ($run['Message']) { ": $($run['Message'])" })" }
        default {
            if ($submitted) { "Update $what was started; the toolkit script does not wait: Azure and the cluster show its progress" }
            elseif ($running) { "An update is running on the cluster ($what); the toolkit's $mode run started nothing" }
            elseif (-not $plan) { "Update run complete for $what" }
            elseif ($mode -eq 'Check' -and $verdict -eq 'AdditionalContentRequired') { "An update waits for SBE content from the hardware vendor ($what); nothing was installed (toolkit Check run)" }
            elseif ($mode -eq 'Check' -and $offered) { "Update available: $what; nothing was installed (toolkit Check run)" }
            elseif ($mode -eq 'Check') { "Up to date: no update is offered; nothing was installed (toolkit Check run)" }
            else { "Plan complete for $what; nothing was installed (toolkit $mode run)" }
        }
    }
    return [ordered]@{
        configured = $configured; hasData = $true; status = $status; phase = $phase; level = $level; label = (Protect-AzlSonarText -Text $label); plan = $plan
        run = [ordered]@{
            runId = [string]$run['RunId']; mode = $mode; verdict = [string]$run['Verdict']; cluster = [string]$run['Cluster']; started = [string]$run['Started']; completed = $run['Completed']; exitCode = $run['ExitCode']
            lastEventAt = [string]$run['LastEventAt']; events = [int]$run['Events']; stale = [int]$run['Stale']; update = [string]$run['Update']; version = [string]$run['Version']
            message = (Protect-AzlSonarText -Text ([string]$run['Message'])); nextAction = (Protect-AzlSonarText -Text ([string]$run['NextAction']))
        }
        tree = $tree
        counts = (Measure-AzlSonarStepTree -Tree $tree)
    }
}

function Merge-AzlSonarUpdateEvent {
    <#
    .SYNOPSIS
        The update object of /api/state with the toolkit's update events: Azure's track when it has a step tree, else the events.
    .DESCRIPTION
        When Azure reports a run (a step tree), it stays as it is. Otherwise, with update events, the update object shows the
        events' stages, status, phase and label (verified false, source 'events'); what the cluster said (local, sources)
        is kept.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Update,
        [AllowNull()][System.Collections.IDictionary]$Events
    )

    if ($null -eq $Events -or -not [bool]$Events['hasData']) { return $Update }
    # An update object this function built before (source 'events', kept from the previous state after a failed poll) is
    # not Azure's track: it is built again from the events.
    $fromEvents = $null -ne $Update -and [string](Get-AzlSonarMember $Update 'source' '') -eq 'events'
    $azureTree = if ($null -ne $Update -and -not $fromEvents) { Get-AzlSonarMember $Update 'tree' $null } else { $null }
    if (@($azureTree | Where-Object { $null -ne $_ }).Count -gt 0) { return $Update }
    $out = [ordered]@{}
    if ($Update -is [System.Collections.IDictionary]) { foreach ($k in $Update.Keys) { $out[$k] = $Update[$k] } }
    foreach ($k in 'ran', 'nextAction', 'summary', 'active', 'run', 'local', 'sources') { if (-not $out.Contains($k)) { $out[$k] = $null } }
    foreach ($k in 'updates', 'runs') { if (-not $out.Contains($k)) { $out[$k] = @() } }
    $out['verified'] = $false
    $out['source'] = 'events'
    $out['status'] = $Events['status']
    $out['phase'] = $Events['phase']
    $out['level'] = $Events['level']
    $out['label'] = $Events['label']
    $out['ran'] = -not [bool]$Events['plan']
    $out['tree'] = @($Events['tree'])
    $out['counts'] = $Events['counts']
    if ($Events['run'] -and $Events['run'].nextAction) { $out['nextAction'] = [ordered]@{ text = [string]$Events['run'].nextAction; guide = $null } }
    return $out
}
