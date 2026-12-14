param(
    [int]$Seconds = 45,
    [int]$SampleEveryMs = 5000
)

$exe = 'C:\Program Files\Sonarworks\SoundID Reference\Systemwide\SoundID Reference.exe'
$startedAt = Get-Date
$proc = Start-Process -FilePath $exe -ArgumentList '--hide-systemwide' -PassThru
"Started PID $($proc.Id) at $startedAt"

$totalCpu0 = 0.0
$samples = @()
$elapsed = 0
while ($elapsed -lt $Seconds) {
    Start-Sleep -Milliseconds $SampleEveryMs
    $elapsed += $SampleEveryMs / 1000
    $procs = Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue
    if (-not $procs) { "t=${elapsed}s : no SoundID processes (crashed/exited)"; break }
    $ws = ($procs | Measure-Object WorkingSet64 -Sum).Sum / 1MB
    $cpu = ($procs | Measure-Object CPU -Sum).Sum
    $handles = ($procs | Measure-Object HandleCount -Sum).Sum
    "t={0,4}s procs={1} WS={2,7:N1}MB cpu={3,7:N2}s handles={4}" -f $elapsed, $procs.Count, $ws, $cpu, $handles
    $samples += [pscustomobject]@{ T = $elapsed; Procs = $procs.Count; WS_MB = [math]::Round($ws,1); CPUSeconds = [math]::Round($cpu,2); Handles = $handles }
}

"--- process detail ---"
Get-CimInstance Win32_Process -Filter "Name='SoundID Reference.exe'" | ForEach-Object {
    $type = if ($_.CommandLine -match '--type=([a-z\-]+)') { $matches[1] } else { 'browser' }
    $p = Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue
    "PID {0,6}  {1,-10} WS {2,7:N1} MB  CPU {3,7:N2}s  Handles {4}" -f $_.ProcessId, $type, ($p.WorkingSet64/1MB), $p.CPU, $p.HandleCount
}
