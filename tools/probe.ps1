param([string]$Path = '')

$procs = @([System.Diagnostics.Process]::GetProcessesByName('SoundID Reference'))
if ($procs.Count -eq 0) { 'app not running'; return }
$main = $procs | Sort-Object StartTime | Select-Object -First 1
"main pid $($main.Id)"
foreach ($p in $procs) {
    $suspendedThreads = @($p.Threads | Where-Object { $_.ThreadState -eq 'Wait' -and $_.WaitReason -eq 'Suspended' }).Count
    $type = 'child'
    if ($p.Id -eq $main.Id) { $type = 'MAIN' }
    "{0} pid {1,6} threads {2,3} suspended {3,3} cpu {4,7:N2}s ws {5,6:N0}MB" -f $type, $p.Id, $p.Threads.Count, $suspendedThreads, $p.CPU, ($p.WorkingSet64 / 1MB)
}
if ($Path) {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
    $bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose()
}
