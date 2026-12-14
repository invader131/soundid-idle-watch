param(
    [string]$Label = 'run',
    [string]$ExtraArgs = '',
    [int]$Warmup = 20,
    [int]$Seconds = 40,
    [int]$Step = 10,
    [switch]$KeepRunning
)

$exe = 'C:\Program Files\Sonarworks\SoundID Reference\Systemwide\SoundID Reference.exe'

Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue | ForEach-Object {
    taskkill /PID $_.Id /T /F | Out-Null
}
Start-Sleep -Seconds 4

$argsList = @('--hide-systemwide')
if ($ExtraArgs) { $argsList += $ExtraArgs.Split(' ') }
Start-Process -FilePath $exe -ArgumentList $argsList | Out-Null
"### $Label  args: $($argsList -join ' ')  launched $(Get-Date -Format HH:mm:ss)"

Start-Sleep -Seconds $Warmup
$p = Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue
if (-not $p) { "CRASHED during warmup"; exit 1 }
$cpu0 = ($p | Measure-Object CPU -Sum).Sum
$elapsed = 0
$rates = @()
while ($elapsed -lt $Seconds) {
    Start-Sleep -Seconds $Step
    $elapsed += $Step
    $q = Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue
    if (-not $q) { "CRASHED at +$elapsed s"; break }
    $cpu1 = ($q | Measure-Object CPU -Sum).Sum
    $dc = $cpu1 - $cpu0
    $rates += $dc / $Step * 100
    $cpu0 = $cpu1
}
if ($rates.Count) {
    $avg = ($rates | Measure-Object -Average).Average
    "RESULT {0}: avg {1:N1}% of one core over {2}s, peak window {3:N1}%" -f $Label, $avg, $Seconds, (($rates | Measure-Object -Maximum).Maximum)
}
$q = Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue
if ($q) {
    "total WS {0:N0} MB, handles {1}" -f (($q | Measure-Object WorkingSet64 -Sum).Sum / 1MB), (($q | Measure-Object HandleCount -Sum).Sum)
    Get-CimInstance Win32_Process -Filter "Name='SoundID Reference.exe'" | ForEach-Object {
        $t = if ($_.CommandLine -match '--type=([a-z\-]+)') { $matches[1] } else { 'browser' }
        $pr = Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue
        "  PID {0,6} {1,-11} WS {2,6:N1}MB CPU {3,6:N2}s" -f $_.ProcessId, $t, ($pr.WorkingSet64 / 1MB), $pr.CPU
    }
}
if (-not $KeepRunning) {
    Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue | ForEach-Object { taskkill /PID $_.Id /T /F | Out-Null }
}
