#requires -Version 5.1
<#
    soundid-idle-watch-control.ps1 - operator front-end for soundid-idle-watch.exe

    The watcher is a GUI-subsystem exe, so its --status/--show output is captured
    here and printed for you. This script is the supported way to drive it.

    Usage:
        .\soundid-idle-watch-control.ps1 status     # what the watcher sees
        .\soundid-idle-watch-control.ps1 show       # thaw helpers + show the GUI
        .\soundid-idle-watch-control.ps1 hide       # hide the GUI
        .\soundid-idle-watch-control.ps1 resume     # thaw helpers only (from the state file)
        .\soundid-idle-watch-control.ps1 resume-all # emergency: process-wide resume
        .\soundid-idle-watch-control.ps1 stop       # graceful stop (thaws first)
        .\soundid-idle-watch-control.ps1 start      # start if not running
        .\soundid-idle-watch-control.ps1 restart    # stop then start
        .\soundid-idle-watch-control.ps1 log        # tail the log

    `stop` asks the watcher to exit and waits 45 s; only if it is hung does -Force
    kill it, and then the helpers are thawed afterwards.

    `resume` and `show` ask a running watcher to thaw (it owns the live records);
    with no watcher running they resume straight from suspended.txt.
#>

param(
    [Parameter(Position = 0)]
    [ValidateSet('status', 'show', 'hide', 'resume', 'resume-all', 'stop', 'start', 'restart', 'log')]
    [string]$Action = 'status',

    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
# The script is used two ways: next to the exe (deployed), or from a checkout where
# the exe is in ..\dist. Look in both, plus the repo root.
$exe = @(
    (Join-Path $here 'soundid-idle-watch.exe'),
    (Join-Path $here '..\dist\soundid-idle-watch.exe'),
    (Join-Path $here '..\soundid-idle-watch.exe')
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $exe) { throw "watcher not found: looked next to this script and in ..\dist" }
$exe = (Resolve-Path $exe).Path
$dataDir = Join-Path $env:LOCALAPPDATA 'SoundIdIdleWatch'
$stopFile = Join-Path $dataDir 'stop'
$stateFile = Join-Path $dataDir 'suspended.txt'
$logFile = Join-Path $dataDir 'watcher.log'

if (-not (Test-Path $exe)) { throw "watcher not found: $exe" }

function Get-WatcherProcess {
    @(Get-Process -Name 'soundid-idle-watch' -ErrorAction SilentlyContinue)
}

function Invoke-Watcher {
    param([string[]]$Arguments)

    $out = Join-Path $env:TEMP ('soundid-watch-{0}.out' -f [guid]::NewGuid().ToString('N'))
    $err = Join-Path $env:TEMP ('soundid-watch-{0}.err' -f [guid]::NewGuid().ToString('N'))
    try {
        $p = Start-Process -FilePath $exe -ArgumentList $Arguments -Wait -PassThru -NoNewWindow `
            -RedirectStandardOutput $out -RedirectStandardError $err
        if (Test-Path $out) { Get-Content $out | Where-Object { $_ -ne '' } | ForEach-Object { Write-Host $_ } }
        if (Test-Path $err) { Get-Content $err | Where-Object { $_ -ne '' } | ForEach-Object { Write-Warning $_ } }
        return $p.ExitCode
    }
    finally {
        Remove-Item $out, $err -Force -ErrorAction SilentlyContinue
    }
}

switch ($Action) {
    'status' { [void](Invoke-Watcher @('--status')) }
    'show'   {
        $code = Invoke-Watcher @('--show')
        if ($code -ne 0) { Write-Warning "some process(es) would not thaw (exit $code) - run 'resume' again" }
    }
    'hide'   { [void](Invoke-Watcher @('--hide')) }
    'resume' {
        $code = Invoke-Watcher @('--resume')
        if ($code -ne 0) { Write-Warning "some process(es) would not thaw (exit $code) - run 'resume' again" }
    }
    'resume-all' {
        Write-Warning 'process-wide resume: this can also resume a thread the app suspended itself'
        $code = Invoke-Watcher @('--resume-all')
        if ($code -ne 0) { Write-Warning "some process(es) would not resume (exit $code)" }
    }

    'start' {
        if (Get-WatcherProcess) { Write-Host 'watcher already running'; break }
        # A stop file left over from a failed stop would make the new instance exit
        # immediately, so clear it first.
        if (Test-Path $stopFile) {
            Remove-Item $stopFile -Force -ErrorAction SilentlyContinue
            Write-Host 'removed stale stop file'
        }
        Start-Process -FilePath $exe -WindowStyle Hidden
        Start-Sleep -Seconds 3
        if (Get-WatcherProcess) { Write-Host 'watcher started' }
        else { Write-Host 'watcher failed to start - check the log' }
    }

    'stop' {
        if (-not (Get-WatcherProcess)) {
            # No watcher to ask, but a crashed one may have left helpers frozen in
            # the state file: never claim success without checking that record.
            if (Test-Path $stateFile) {
                Write-Host 'watcher is not running, but helpers are still recorded as frozen - thawing them'
                $code = Invoke-Watcher @('--resume')
                if ((Test-Path $stateFile) -or $code -ne 0) {
                    Write-Warning "helpers may still be suspended (exit $code). Run 'resume' again, or restart SoundID Reference."
                }
                else { Write-Host 'helpers thawed' }
            }
            else { Write-Host 'watcher is not running (nothing frozen)' }
            break
        }
        New-Item -ItemType Directory -Force $dataDir | Out-Null
        Set-Content -Path $stopFile -Value 'stop' -Encoding ASCII

        $deadline = (Get-Date).AddSeconds(45)
        while ((Get-Date) -lt $deadline -and (Get-WatcherProcess)) { Start-Sleep -Milliseconds 250 }

        if (Get-WatcherProcess) {
            if ($Force) {
                Write-Host 'watcher ignored the stop request - killing it'
                Get-WatcherProcess | Stop-Process -Force
                Start-Sleep -Seconds 1
                # A stop file left behind would make the next start (and the logon
                # autostart) exit immediately.
                Remove-Item $stopFile -Force -ErrorAction SilentlyContinue
                Write-Host 'thawing helpers after the kill'
                $code = Invoke-Watcher @('--resume')
                if ($code -ne 0) { Write-Host "WARNING: some processes would not thaw (exit $code) - run 'resume' again" }
            }
            else {
                Write-Host 'watcher did not stop within 45s. Re-run with -Force (it thaws the helpers afterwards).'
            }
        }
        else {
            if (Test-Path $stopFile) { Remove-Item $stopFile -Force -ErrorAction SilentlyContinue }

            # Trust the record, not the exit: the watcher may have exited with
            # helpers it could not thaw.
            if (Test-Path $stateFile) {
                Write-Host 'watcher stopped, but helpers were still recorded as frozen - thawing them'
                $code = Invoke-Watcher @('--resume')
                if ((Test-Path $stateFile) -or $code -ne 0) {
                    Write-Warning "helpers may still be suspended (exit $code). Run 'resume' again, or restart SoundID Reference."
                }
                else { Write-Host 'helpers thawed' }
            }
            else { Write-Host 'watcher stopped (helpers thawed)' }
        }
    }

    'restart' {
        if (Get-WatcherProcess) { & $MyInvocation.MyCommand.Path stop -Force } else { & $MyInvocation.MyCommand.Path stop }
        Start-Sleep -Seconds 1
        & $MyInvocation.MyCommand.Path start
    }

    'log' {
        if (Test-Path $logFile) { Get-Content $logFile -Tail 40 } else { Write-Host "no log yet at $logFile" }
    }
}
