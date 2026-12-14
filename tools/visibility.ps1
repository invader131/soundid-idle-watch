param([int]$Show = 0)   # 0 hide, 1 show

Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public class W4 {
    public delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
}
"@
$procs = [System.Diagnostics.Process]::GetProcessesByName('SoundID Reference')
if ($procs.Count -eq 0) { throw 'app not running' }
$main = $procs | Sort-Object StartTime | Select-Object -First 1
$script:gui = [IntPtr]::Zero
$cb = [W4+EnumProc]{
    param($h, $l)
    $p = [uint32]0
    [void][W4]::GetWindowThreadProcessId($h, [ref]$p)
    if ($p -eq [uint32]$main.Id) {
        $c = New-Object System.Text.StringBuilder 256
        [void][W4]::GetClassName($h, $c, 256)
        if ($c.ToString() -eq 'Chrome_WidgetWin_0') { $script:gui = $h }
    }
    return $true
}
[void][W4]::EnumWindows($cb, [IntPtr]::Zero)
if ($script:gui -eq [IntPtr]::Zero) { throw 'gui not found' }
$cmd = if ($Show -eq 1) { 5 } else { 0 }
[void][W4]::ShowWindow($script:gui, $cmd)
"hwnd $($script:gui) -> $(if($Show -eq 1){'SW_SHOW'}else{'SW_HIDE'}); visible=$([W4]::IsWindowVisible($script:gui))"
