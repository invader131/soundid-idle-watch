param([string]$Shot = '', [int]$WaitSeconds = 4)

Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public class W3 {
    public delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
"@

$main = Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue | Where-Object {
    (Get-CimInstance Win32_Process -Filter "ProcessId=$($_.Id)").CommandLine -notmatch '--type='
} | Select-Object -First 1

$gui = [IntPtr]::Zero
$cls = New-Object System.Text.StringBuilder 256
$cb = [W3+EnumProc]{
    param($h, $l)
    $p = [uint32]0
    [void][W3]::GetWindowThreadProcessId($h, [ref]$p)
    if ($p -eq [uint32]$main.Id) {
        $c = New-Object System.Text.StringBuilder 256
        [void][W3]::GetClassName($h, $c, 256)
        if ($c.ToString() -eq 'Chrome_WidgetWin_0') { $script:gui = $h }
    }
    return $true
}
[void][W3]::EnumWindows($cb, [IntPtr]::Zero)

if ($gui -eq [IntPtr]::Zero) { throw 'GUI window not found' }
$r = New-Object W3+RECT
[void][W3]::GetWindowRect($gui, [ref]$r)
"hwnd $gui rect: L=$($r.Left) T=$($r.Top) R=$($r.Right) B=$($r.Bottom) visible=$([W3]::IsWindowVisible($gui))"

[void][W3]::ShowWindow($gui, 9)   # SW_RESTORE
[void][W3]::SetForegroundWindow($gui)
Start-Sleep -Seconds $WaitSeconds

if ($Shot) {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
    $bmp.Save($Shot, [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose()
    "screenshot: $Shot"
}
