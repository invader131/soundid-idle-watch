param([string]$Shot = '', [int]$WaitSeconds = 3)

Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public class W2 {
    public delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern int GetWindowTextLength(IntPtr h);
    [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
}
"@

$main = Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue | Where-Object {
    (Get-CimInstance Win32_Process -Filter "ProcessId=$($_.Id)").CommandLine -notmatch '--type='
} | Select-Object -First 1
if (-not $main) { throw 'main process not found' }
"main PID $($main.Id)"

$targets = New-Object System.Collections.ArrayList
$cb = [W2+EnumProc]{
    param($h, $l)
    $p = [uint32]0
    [void][W2]::GetWindowThreadProcessId($h, [ref]$p)
    if ($p -eq [uint32]$main.Id) {
        $cls = New-Object System.Text.StringBuilder 256
        [void][W2]::GetClassName($h, $cls, 256)
        $tl = [W2]::GetWindowTextLength($h)
        $txt = New-Object System.Text.StringBuilder ([Math]::Max($tl + 1, 2))
        [void][W2]::GetWindowText($h, $txt, $txt.Capacity)
        [void]$targets.Add([pscustomobject]@{ H = $h; Class = $cls.ToString(); Visible = [W2]::IsWindowVisible($h); Title = $txt.ToString() })
    }
    return $true
}
[void][W2]::EnumWindows($cb, [IntPtr]::Zero)
"--- main windows ---"
$targets | Format-Table -AutoSize | Out-String | Write-Output

$gui = $targets | Where-Object { $_.Class -eq 'Chrome_WidgetWin_0' } | Select-Object -First 1
if ($gui) {
    [void][W2]::ShowWindow($gui.H, 5)   # SW_SHOW
    "ShowWindow($($gui.H), SW_SHOW) called"
    Start-Sleep -Seconds $WaitSeconds
    "visible now: $([W2]::IsWindowVisible($gui.H))"
}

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
