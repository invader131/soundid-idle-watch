param(
    [int]$Warmup = 20,
    [int]$Seconds = 60,
    [int]$Step = 10
)

function Get-Idle {
    Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue
}

Start-Sleep -Seconds $Warmup
$p = Get-Idle
if (-not $p) { 'no SoundID processes - it crashed or exited during warmup'; exit 1 }

$cpu0 = ($p | Measure-Object CPU -Sum).Sum
$elapsed = 0
$rows = @()
while ($elapsed -lt $Seconds) {
    Start-Sleep -Seconds $Step
    $elapsed += $Step
    $q = Get-Idle
    if (-not $q) { "t=$elapsed s after warmup: process gone (crash)"; break }
    $cpu1 = ($q | Measure-Object CPU -Sum).Sum
    $dc = $cpu1 - $cpu0
    $pct = $dc / $Step * 100
    "t={0,4}s  cpuDelta={1,6:N2}s  {2,6:N1}% of one core  WS={3,7:N1}MB  procs={4}" -f `
        $elapsed, $dc, $pct, (($q | Measure-Object WorkingSet64 -Sum).Sum / 1MB), $q.Count
    $rows += $dc / $Step
    $cpu0 = $cpu1
}

if ($rows.Count) {
    $avg = ($rows | Measure-Object -Average).Average
    "--- average over {0:N0}s after {1:N0}s warmup: {2:N2}% of one core ({3:N2} CPU-seconds/min) ---" -f $Seconds, $Warmup, ($avg * 100), ($avg * 60)
}

"--- process detail ---"
Get-CimInstance Win32_Process -Filter "Name='SoundID Reference.exe'" | ForEach-Object {
    $type = if ($_.CommandLine -match '--type=([a-z\-]+)') { $matches[1] } else { 'browser' }
    $proc = Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue
    $extra = ''
    if ($_.CommandLine -match '--use-angle=([\w-]+)') { $extra = " angle=$($matches[1])" }
    if ($_.CommandLine -match 'swiftshader') { $extra += ' swiftshader' }
    "PID {0,6}  {1,-10} WS {2,7:N1} MB  CPU {3,7:N2}s  handles {4,5}  {5}" -f $_.ProcessId, $type, ($proc.WorkingSet64 / 1MB), $proc.CPU, $proc.HandleCount, $extra
}
