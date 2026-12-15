$script:scriptPath = $PSScriptRoot
. "$script:scriptPath\file-logger.ps1"

$script:controlPanel = 'HKLM:\SOFTWARE\Noetica\Synthesys\Services\ControlPanel'
$script:serviceManager = 'HKLM:\SOFTWARE\Noetica\Synthesys\Services\ServicesManager'
$script:logger = File-Logger 
# How long a service may take to read Running, and how long it must then stay Running.
$script:startTimeoutSeconds = 120
$script:settleSeconds = 10

<#
    -- Usage examples --
    1. Start a service
    Start-Service -targets $script:appName -OR-
    Use-ControlService -targets $script:appName -operation 'Start'

    2. Stop a service
    Stop-Service -targets $script:appName -OR-
    Use-ControlService -targets $script:appName -operation 'Stop'

    3. Reload service configuration
    Update-ServiceConfig -OR-
    Use-ControlService -operation 'ReloadServices'
#>

function Resolve-Targets {
    param(
        [Parameter(Mandatory = $true)] [string[]]$targets
    )

    $maxRetries = 20
    $retryDelayMs = 500
    $attempt = 0
    $matched = @()

    do {
        $values = Get-ItemProperty -Path $script:serviceManager | ForEach-Object { $_.PSObject.Properties }

        $matched = foreach ($target in $targets) {
            # A service is selected by its name, the first field of its record, or by its executable,
            # the third, being Start<name>.bat, the file the registration step writes and the key it uses
            # to recognise a registration made under another name. Never by text elsewhere in the record:
            # a description that mentions another service's name must not select it. Two records for one
            # name is an ambiguity the caller is told about, not a pair of requests.
            $wanted = $target.Trim()
            if (-not $wanted) { continue }
            $launcher = "Start$wanted.bat"
            $found = @()
            foreach ($item in $values) {
                $props = ([string]$item.Value).Split(',')
                if ($props.Count -ne 5) { continue }
                $name = $props[0].Trim()
                $executable = $props[2].Trim()
                $cut = $executable.LastIndexOfAny([char[]]'\/')
                if ($cut -ge 0) { $executable = $executable.Substring($cut + 1) }
                if ($name -eq $wanted -or $executable -eq $launcher) {
                    $found += [PSCustomObject]@{
                        UUID   = $item.Name
                        Name   = $props[0]
                        Status = $props[4]
                    }
                }
            }
            if ($found.Count -gt 1) {
                $list = @($found | ForEach-Object { "$($_.Name) ($($_.UUID), $($_.Status))" }) -join '; '
                throw "The Control Program lists more than one service for '$wanted': $list. Remove the duplicate registration (the INF line or the service list entry), reload the services by hand, then deploy again."
            }
            $found
        }

        if ($matched.Count -eq 0) {
            Start-Sleep -Milliseconds $retryDelayMs
            $attempt++
        }
    } while ($matched.Count -eq 0 -and $attempt -lt $maxRetries)

    return $matched | Sort-Object -Property UUID -Unique
}

 

# Starts one service with a single request (ENG-1268). The Control Program closes a service before it
# starts it, so a second Start stops one that has just come up; the status can lag behind the first.
function Start-Target {
    param (
        [Parameter(Mandatory = $true)] [PSCustomObject]$target
    )

    $requested = $false
    $idleHeartbeat = $null
    $runningSince = $null
    # The status is refreshed every 3 seconds on its own timer, so after a hang TOD can move on before the
    # status does. A gap of more than 3 seconds between readings therefore starts the settle check again,
    # and the 6 extra seconds cover one refresh plus a gap just short of that. A registry read can be slow,
    # so the gap runs from just before one heartbeat was read to just after the next, and the check only
    # passes on a heartbeat that was not there yet when an earlier read began after the time was up.
    $settleTotal = $script:settleSeconds + 6
    $status = $target.Status
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $lastBeatReadAt = $timer.Elapsed
    $readAt = $timer.Elapsed
    $deadline = [TimeSpan]::FromSeconds($script:startTimeoutSeconds)

    while ($true) {
        if ($timer.Elapsed -ge $deadline) {
            $sent = if ($requested) { 'A start was requested once' } else { 'No start was requested' }
            throw "Gave up waiting for $($target.Name) to start and stay running; it last read '$status'. $sent. Check the Control Program is running and the service's own log, then start it by hand."
        }
        Start-Sleep -Milliseconds 500

        # The Control Program removes a request before acting on it and writes TOD after every check,
        # so the status is only read when TOD has changed with no request waiting. Every reading needs
        # a new TOD: if the Control Program hangs, the last status stays listed but proves nothing.
        $previousReadAt = $readAt
        $readAt = $timer.Elapsed
        $control = (Get-ItemProperty -Path $script:controlPanel).PSObject.Properties
        $seenBy = $timer.Elapsed
        if ($null -ne $control['Request']) {
            $idleHeartbeat = $null
            continue
        }
        if ($null -eq $control['TOD']) {
            throw "The Control Program writes no heartbeat (TOD), so $($target.Name) cannot be started safely. Check the Control Program is running."
        }
        if ($null -eq $idleHeartbeat) { $idleHeartbeat = $control['TOD'].Value }
        if ($control['TOD'].Value -eq $idleHeartbeat) { continue }
        $idleHeartbeat = $control['TOD'].Value
        $heartbeatGap = $seenBy - $lastBeatReadAt
        $lastBeatReadAt = $readAt

        $entry = (Get-ItemProperty -Path $script:serviceManager).PSObject.Properties[$target.UUID]
        if ($null -eq $entry) { throw "The Control Program no longer lists $($target.Name) ($($target.UUID))." }
        $status = ([string]$entry.Value).Split(',')[-1].Trim()

        if ($status -eq 'Running') {
            if ($null -eq $runningSince) {
                $runningSince = $timer.Elapsed
                $deadline = $runningSince + [TimeSpan]::FromSeconds($settleTotal + $script:startTimeoutSeconds)
            }
            elseif ($heartbeatGap.TotalSeconds -gt 3) { $runningSince = $timer.Elapsed }
            if ($previousReadAt -ge $runningSince + [TimeSpan]::FromSeconds($settleTotal)) {
                $script:logger.Log('Info', "$($target.Name) is Running.")
                return
            }
        }
        elseif ($null -ne $runningSince) {
            throw "$($target.Name) started but did not stay running: it now reads '$status'. Check the service's own log, then start it by hand."
        }
        elseif (-not $requested -and $status -notin 'Starting', 'Stopping') {
            New-ItemProperty -Path $script:controlPanel -Name 'Request' -Value "Start:$($target.UUID)" -Force | Out-Null
            $script:logger.Log('Info', "Request added: Start:$($target.UUID) ($($target.Name))")
            $requested = $true
            $idleHeartbeat = $null
            $deadline = $timer.Elapsed + [TimeSpan]::FromSeconds($script:startTimeoutSeconds)
        }
    }
}

function Update-TargetStatus {
    param (
        [Parameter(Mandatory = $true)] [PSCustomObject[]]$targets
    )

    if ($operation -eq 'Start') {
        foreach ($target in $targets) { Start-Target -target $target }
        return
    }

    $timeoutSeconds = 30
    $checkInterval = 3

    foreach ($target in $targets) {
        # Check status first, start operation if applicable
        # Retry every $checkInterval seconds until maximum of $timeoutSeconds
        # $checkInterval can be reduced, it will just log the same items multiple times
        while (-not (Assert-TargetStatus -target $target)) {
            $script:logger.Log('Info', ("{0} {1}...`n" -f $operation, $target.Name))
            $startTime = Get-Date
            $execute = '{0}:{1}' -f $operation, $target.UUID

            # Wait for the previous request key to be actioned, don't overwrite it
            while ($((Get-ItemProperty -Path $script:controlPanel).PSObject.Properties.Name -contains 'Request')) {
                $script:logger.Log('Debug', 'Waiting for previous request to clear...')
                if ((Get-Date) -gt $startTime.AddSeconds($timeoutSeconds)) {
                    throw "Timeout exceeded before request key cleared ($timeoutSeconds seconds)."
                }
                Start-Sleep -Seconds $checkInterval
            }

            # Don't add the request if the target is already in the desired state or the state before
            if (Assert-TargetStatusChanging -target $target) {
                $script:logger.Log('Info', ("{0} {1} - in changing state." -f $operation, $target.Name))
            } else {
                # Add next request to registry
                New-ItemProperty -Path "$script:controlPanel" -Name 'Request' -Value "$execute" -Force | Out-Null
                $script:logger.Log('Info', ("Request added: {0}" -f $execute))
            }

            Start-Sleep -Seconds $checkInterval
        }
    }
}

function Assert-TargetStatus {
    param (
        [Parameter(Mandatory = $true)] [PSCustomObject]$target
    )

    # Read the record again by its id, the one thing that cannot collide with another service.
    $check = (Get-ItemProperty -Path $script:serviceManager).PSObject.Properties[$target.UUID]
    if ($null -eq $check) { throw "The Control Program no longer lists $($target.Name) ($($target.UUID))." }

    if ($check) {
        # Dump the check
        $script:logger.Log('Info', "Checking target - $check")
        $status = $check.Value.Split(',')[-1]
        return ($operation -eq 'Start' -and $status -eq 'Running') -or ($operation -eq 'Stop' -and $status -eq 'Stopped')
    }
    return $false
}

function Assert-TargetStatusChanging {
    param (
        [Parameter(Mandatory = $true)] [PSCustomObject]$target
    )

    # Read the record again by its id, the one thing that cannot collide with another service.
    $check = (Get-ItemProperty -Path $script:serviceManager).PSObject.Properties[$target.UUID]
    if ($null -eq $check) { throw "The Control Program no longer lists $($target.Name) ($($target.UUID))." }

    if ($check) {
        # Dump the check
        $script:logger.Log('Info', "Checking target changing - $check")
        $status = $check.Value.Split(',')[-1]
        return ($operation -eq 'Start' -and $status -eq 'Starting') -or ($operation -eq 'Stop' -and $status -eq 'Stopping')
    }
    return $false
}

<#
    Start/Stop application using Services Manager request mechanism
#>
function Use-ControlService {
    param (
        [ValidateSet('Start', 'Stop', 'ReloadServices')]
        [Parameter(Mandatory = $false)] [string]$operation = 'Start', # Default
        [Parameter(Mandatory = $false)] [string[]]$targets
    )
    $result = $null
    # If no targets provided, Start/Stop All
    if ($null -eq $targets) {
        if ($operation -eq 'ReloadServices') {
            $execute = $operation
        } else {
            $execute = '{0}All' -f $operation
        }
        New-ItemProperty -Path $script:controlPanel -Name 'Request' -Value $execute
    }
    else {
        # Resolve each name to the one service registered under it, by exact name or by its
        # Start<name>.bat executable (see Resolve-Targets); partial names and descriptions do not match.
        # Correct names and current statuses will be returned into $matched
        $matched = Resolve-Targets -targets $targets
        if ($matched) {
            Update-TargetStatus -targets $matched
            $result = Resolve-Targets -targets $targets
        }
        else {
            $script:logger.Log('Warn', 'No matching targets found.')
        }
    }
    $result | Format-Table Status, Name
}

function Start-Service {
    param (
        [Parameter(Mandatory = $false)] [string[]]$targets
    )
    Use-ControlService -targets $targets -operation 'Start'
}

function Stop-Service {
    param (
        [Parameter(Mandatory = $false)] [string[]]$targets
    )
    Use-ControlService -targets $targets -operation 'Stop'
}

function Update-ServiceConfig {
    Use-ControlService -operation 'ReloadServices'
}
