param(
    [int]$Seconds = 12,
    [string]$Wav = (Join-Path $env:TEMP 'soundid-tone.wav'),
    [string]$Label = 'run'
)

if (-not (Test-Path $Wav)) {
    python (Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'makewav.py') $Wav 14 0.04 | Out-Null
}

$p0 = (Get-Process -Name audiodg -ErrorAction SilentlyContinue | Measure-Object CPU -Sum).Sum
Start-Sleep -Seconds 5
$p1 = (Get-Process -Name audiodg -ErrorAction SilentlyContinue | Measure-Object CPU -Sum).Sum
$idle = ($p1 - $p0) / 5 * 100
"[$Label] audiodg idle: {0:N1}% of one core" -f $idle

$player = New-Object System.Media.SoundPlayer $Wav
$p0 = (Get-Process -Name audiodg -ErrorAction SilentlyContinue | Measure-Object CPU -Sum).Sum
$player.Play()
Start-Sleep -Seconds ($Seconds - 1)
$p1 = (Get-Process -Name audiodg -ErrorAction SilentlyContinue | Measure-Object CPU -Sum).Sum
$player.Stop()
$busy = ($p1 - $p0) / ($Seconds - 1) * 100
"[$Label] audiodg during playback: {0:N1}% of one core" -f $busy
"[$Label] delta: {0:N1} points" -f ($busy - $idle)
