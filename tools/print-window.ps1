param([string]$Out = 'window.png', [int]$ShowFirst = 1)

Add-Type @"
using System;
using System.Text;
using System.Drawing;
using System.Runtime.InteropServices;
public class PW {
    public delegate bool E(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumWindows(E cb, IntPtr l);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
    [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
"@

$procs = [System.Diagnostics.Process]::GetProcessesByName('SoundID Reference')
if ($procs.Count -eq 0) { throw 'app not running' }
$main = $procs | Sort-Object StartTime | Select-Object -First 1
$script:gui = [IntPtr]::Zero
$cb = [PW+E]{
    param($h, $l)
    $p = [uint32]0
    [void][PW]::GetWindowThreadProcessId($h, [ref]$p)
    if ($p -eq [uint32]$main.Id) {
        $c = New-Object System.Text.StringBuilder 256
        [void][PW]::GetClassName($h, $c, 256)
        if ($c.ToString() -eq 'Chrome_WidgetWin_0') { $script:gui = $h }
    }
    return $true
}
[void][PW]::EnumWindows($cb, [IntPtr]::Zero)
if ($script:gui -eq [IntPtr]::Zero) { throw 'gui window not found' }

if ($ShowFirst -eq 1) { [void][PW]::ShowWindow($script:gui, 5); Start-Sleep -Seconds 3 }
Add-Type -AssemblyName System.Drawing
$r = New-Object PW+RECT
[void][PW]::GetWindowRect($script:gui, [ref]$r)
$w = $r.Right - $r.Left; $h = $r.Bottom - $r.Top
"rect $($r.Left),$($r.Top) ${w}x${h}"

$bmp = New-Object System.Drawing.Bitmap $w, $h
$g = [System.Drawing.Graphics]::FromImage($bmp)
$hdc = $g.GetHdc()
$ok = [PW]::PrintWindow($script:gui, $hdc, 2)   # PW_RENDERFULLCONTENT
$g.ReleaseHdc($hdc)
$g.Dispose()
$bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()
"PrintWindow=$ok -> $Out"
