param([int]$ProcessId = 0, [int]$WaitSeconds = 20)

Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public class Win32Close {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] public static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr hWnd, uint uCmd);
}
"@

$target = [uint32]$ProcessId
$found = New-Object System.Collections.ArrayList
$cb = [Win32Close+EnumWindowsProc]{
    param($h, $l)
    $procId = [uint32]0
    [Win32Close]::GetWindowThreadProcessId($h, [ref]$procId) | Out-Null
    if ($procId -eq $target) {
        $sb = New-Object System.Text.StringBuilder 256
        [Win32Close]::GetClassName($h, $sb, 256) | Out-Null
        [void]$found.Add([pscustomobject]@{ H = $h; Class = $sb.ToString(); Visible = [Win32Close]::IsWindowVisible($h) })
    }
    return $true
}
[Win32Close]::EnumWindows($cb, [IntPtr]::Zero) | Out-Null

$found | Format-Table -AutoSize | Out-String | Write-Output
foreach ($w in $found) {
    if ($w.Class -match 'Chrome_WidgetWin|SoundID|CEF') {
        [Win32Close]::PostMessage($w.H, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
        "Posted WM_CLOSE to $($w.H) [$($w.Class)]"
    }
}
for ($i = 0; $i -lt $WaitSeconds; $i++) {
    Start-Sleep -Seconds 1
    if (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) { "Process $ProcessId exited after $($i+1)s"; break }
}
if (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) { "Process $ProcessId still running" }
