param(
    [int]$Seconds = 40,
    [int]$Warmup = 15,
    [int]$Step = 10
)

Add-Type @"
using System;
using System.Runtime.InteropServices;
public class ProcCtl {
    [DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr h);
    [DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr h);
}
"@

$main = Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue | Where-Object {
    (Get-CimInstance Win32_Process -Filter "ProcessId=$($_.Id)").CommandLine -notmatch '--type='
}
if (-not $main) { throw 'SoundID Reference main process not found' }
$main = @($main)[0]

Start-Sleep -Seconds $Warmup
$children = Get-CimInstance Win32_Process -Filter "Name='SoundID Reference.exe'" | Where-Object {
    $_.ProcessId -ne $main.Id
} | ForEach-Object {
    $t = if ($_.CommandLine -match '--type=([a-z\-]+)') { $matches[1] } else { 'worker' }
    [pscustomobject]@{ PID = $_.ProcessId; Type = $t; Handle = (Get-Process -Id $_.ProcessId).Handle }
}
"main PID $($main.Id); children: $($children.Count)"
$children | Format-Table -AutoSize | Out-String | Write-Output

# baseline window
$p = Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue
$c0 = ($p | Measure-Object CPU -Sum).Sum
Start-Sleep -Seconds $Step
$p = Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue
$c1 = ($p | Measure-Object CPU -Sum).Sum
"baseline: {0:N1}% of one core" -f (($c1 - $c0) / $Step * 100)

foreach ($ch in $children) {
    $h = (Get-Process -Id $ch.PID -ErrorAction SilentlyContinue)
    if ($h) { [void][ProcCtl]::NtSuspendProcess($h.Handle); "suspended $($ch.Type) PID $($ch.PID)" }
}

$c0 = ($p | Measure-Object CPU -Sum).Sum
$elapsed = 0
$rates = @()
while ($elapsed -lt $Seconds) {
    Start-Sleep -Seconds $Step
    $elapsed += $Step
    $q = Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue
    if (-not $q) { "MAIN PROCESS GONE after $elapsed s"; break }
    $c1 = ($q | Measure-Object CPU -Sum).Sum
    $rates += ($c1 - $c0) / $Step * 100
    "  +{0,3}s suspended: {1,5:N1}% of one core, procs={2}" -f $elapsed, (($c1 - $c0) / $Step * 100 + 0), $q.Count
    $c0 = $c1
}
if ($rates.Count) { "suspended avg: {0:N1}% of one core" -f (($rates | Measure-Object -Average).Average) }

foreach ($ch in $children) {
    $h = (Get-Process -Id $ch.PID -ErrorAction SilentlyContinue)
    if ($h) { [void][ProcCtl]::NtResumeProcess($h.Handle) }
}
"resumed children"
