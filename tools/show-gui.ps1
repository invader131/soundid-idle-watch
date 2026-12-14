param([int]$WaitSeconds = 6, [string]$Shot = '')

Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public class W {
    public delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
}
"@

function Get-SoundIdWindows {
    $pid0 = [uint32]0
    $sb = New-Object System.Text.StringBuilder 256
    $list = New-Object System.Collections.ArrayList
    $cb = [W+EnumProc]{
        param($h, $l)
        $p = [uint32]0
        [void][W]::GetWindowThreadProcessId($h, [ref]$p)
        if ($p -ne 0) {
            $sb2 = New-Object System.Text.StringBuilder 256
            [void][W]::GetClassName($h, $sb2, 256)
            if ($sb2.ToString() -match 'Chrome_WidgetWin') {
                [void]$list.Add([pscustomobject]@{ H = $h; Pid = $p; Visible = [W]::IsWindowVisible($h); Class = $sb2.ToString() })
            }
        }
        return $true
    }
    [void][W]::EnumWindows($cb, [IntPtr]::Zero)
    return $list
}

"--- windows before ---"
Get-SoundIdWindows | Format-Table -AutoSize | Out-String | Write-Output

# Win+Shift+I
[W]::keybd_event(0x5B, 0, 0, [UIntPtr]::Zero)
Start-Sleep -Milliseconds 120
[W]::keybd_event(0x10, 0, 0, [UIntPtr]::Zero)
Start-Sleep -Milliseconds 120
[W]::keybd_event(0x49, 0, 0, [UIntPtr]::Zero)
Start-Sleep -Milliseconds 120
[W]::keybd_event(0x49, 0, 2, [UIntPtr]::Zero)
[W]::keybd_event(0x10, 0, 2, [UIntPtr]::Zero)
[W]::keybd_event(0x5B, 0, 2, [UIntPtr]::Zero)
"sent Win+Shift+I"

Start-Sleep -Seconds $WaitSeconds
"--- windows after ---"
Get-SoundIdWindows | Format-Table -AutoSize | Out-String | Write-Output

if ($Shot) {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
    $bmp.Save($Shot, [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose()
    "screenshot saved: $Shot"
}
