param(
    [string]$DeviceId = '{0.0.0.00000000}.{481ebf53-fe06-4816-9df4-978d399f0492}',
    [int]$Seconds = 6,
    [double]$Amp = 0.05
)
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Threading;

[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumeratorComObject { }

[ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDeviceEnumerator {
    int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);
    int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
    int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice device);
    int RegisterEndpointNotificationCallback(IntPtr client);
    int UnregisterEndpointNotificationCallback(IntPtr client);
}

[ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDevice {
    int Activate(ref Guid iid, int dwClsCtx, IntPtr pActivationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);
    int OpenPropertyStore(int stgmAccess, out IntPtr ppProperties);
    int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);
    int GetState(out int pdwState);
}

[ComImport, Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioClient {
    int Initialize(int shareMode, int streamFlags, long hnsBufferDuration, long hnsPeriodicity, IntPtr pFormat, IntPtr audioSessionGuid);
    int GetBufferSize(out uint numBufferFrames);
    int GetStreamLatency(out long latency);
    int GetCurrentPadding(out uint numPaddingFrames);
    int IsFormatSupported(int shareMode, IntPtr pFormat, out IntPtr closestMatch);
    int GetMixFormat(out IntPtr ppDeviceFormat);
    int GetDevicePeriod(out long defaultPeriod, out long minimumPeriod);
    int Start();
    int Stop();
    int Reset();
    int SetEventHandle(IntPtr eventHandle);
    int GetService(ref Guid riid, [MarshalAs(UnmanagedType.IUnknown)] out object ppv);
}

[ComImport, Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioRenderClient {
    int GetBuffer(uint numFramesRequested, out IntPtr ppData);
    int ReleaseBuffer(uint numFramesWritten, int dwFlags);
}

[StructLayout(LayoutKind.Sequential, Pack = 1)]
public struct WAVEFORMATEX {
    public ushort wFormatTag; public ushort nChannels; public uint nSamplesPerSec;
    public uint nAvgBytesPerSec; public ushort nBlockAlign; public ushort wBitsPerSample; public ushort cbSize;
}

public static class Tone {
    public static string Play(string deviceId, int seconds, double freq1, double freq2, double amp) {
        var enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
        IMMDevice dev;
        int hr = enumerator.GetDevice(deviceId, out dev);
        if (hr != 0) return "GetDevice hr=0x" + hr.ToString("X8");
        Guid iid = typeof(IAudioClient).GUID;
        object o;
        hr = dev.Activate(ref iid, 0x17, IntPtr.Zero, out o);
        if (hr != 0) return "Activate hr=0x" + hr.ToString("X8");
        var client = (IAudioClient)o;
        IntPtr fmtPtr;
        hr = client.GetMixFormat(out fmtPtr);
        if (hr != 0) return "GetMixFormat hr=0x" + hr.ToString("X8");
        var wf = (WAVEFORMATEX)Marshal.PtrToStructure(fmtPtr, typeof(WAVEFORMATEX));
        hr = client.Initialize(0, 0, 0, 0, fmtPtr, IntPtr.Zero);
        Marshal.FreeCoTaskMem(fmtPtr);
        if (hr != 0) return "Initialize hr=0x" + hr.ToString("X8") + string.Format(" (fmt tag={0} ch={1} sr={2} bits={3})", wf.wFormatTag, wf.nChannels, wf.nSamplesPerSec, wf.wBitsPerSample);
        uint bufSize;
        client.GetBufferSize(out bufSize);
        Guid rid = typeof(IAudioRenderClient).GUID;
        object ro;
        hr = client.GetService(ref rid, out ro);
        if (hr != 0) return "GetService hr=0x" + hr.ToString("X8");
        var render = (IAudioRenderClient)ro;
        hr = client.Start();
        if (hr != 0) return "Start hr=0x" + hr.ToString("X8");
        int ch = wf.nChannels; int sr = (int)wf.nSamplesPerSec;
        double t = 0;
        while (t < seconds) {
            uint padding;
            client.GetCurrentPadding(out padding);
            uint avail = bufSize - padding;
            if (avail > 0) {
                IntPtr p;
                render.GetBuffer(avail, out p);
                float[] data = new float[avail * ch];
                for (int i = 0; i < avail; i++) {
                    double tt = t + i / (double)sr;
                    double s = amp * (Math.Sin(2 * Math.PI * freq1 * tt) + Math.Sin(2 * Math.PI * freq2 * tt));
                    for (int c = 0; c < ch; c++) data[i * ch + c] = (float)s;
                }
                Marshal.Copy(data, 0, p, data.Length);
                render.ReleaseBuffer(avail, 0);
                t += avail / (double)sr;
            }
            Thread.Sleep(5);
        }
        client.Stop();
        GC.KeepAlive(client); GC.KeepAlive(render); GC.KeepAlive(dev);
        return string.Format("played {0:N1}s to {1} (tag={2} ch={3} sr={4} bits={5}, buffer {6} frames)", t, deviceId, wf.wFormatTag, wf.nChannels, wf.nSamplesPerSec, wf.wBitsPerSample, bufSize);
    }
}
"@
$d0 = (Get-Process -Name audiodg -ErrorAction SilentlyContinue | Measure-Object CPU -Sum).Sum
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$result = [Tone]::Play($DeviceId, $Seconds, 440.0, 660.0, $Amp)
$sw.Stop()
$d1 = (Get-Process -Name audiodg -ErrorAction SilentlyContinue | Measure-Object CPU -Sum).Sum
$result
"audiodg CPU delta during playback: {0:N2}s over {1:N1}s wall = {2:N1}% of one core" -f ($d1-$d0), $sw.Elapsed.TotalSeconds, (($d1-$d0)/$sw.Elapsed.TotalSeconds*100)
