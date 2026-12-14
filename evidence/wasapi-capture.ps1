param(
    [string]$DeviceId = '{0.0.0.00000000}.{481ebf53-fe06-4816-9df4-978d399f0492}',
    [int]$Seconds = 8,
    [string]$Out = ''
)
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @"
using System;
using System.IO;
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

[ComImport, Guid("C8ADBD64-E71E-48a0-A4DE-185C395CD317"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioCaptureClient {
    int GetBuffer(out IntPtr ppData, out uint pNumFramesToRead, out uint pdwFlags, out ulong pu64DevicePosition, out ulong pu64QPCPosition);
    int ReleaseBuffer(uint NumFramesRead);
    int GetNextPacketSize(out uint pNumFramesInNextPacket);
}

[StructLayout(LayoutKind.Sequential, Pack = 1)]
public struct WAVEFORMATEX {
    public ushort wFormatTag; public ushort nChannels; public uint nSamplesPerSec;
    public uint nAvgBytesPerSec; public ushort nBlockAlign; public ushort wBitsPerSample; public ushort cbSize;
}

public static class Cap {
    public static string Record(string deviceId, int seconds, string outPath) {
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
        hr = client.Initialize(0, 0x00020000, 2000000, 0, fmtPtr, IntPtr.Zero); // LOOPBACK
        Marshal.FreeCoTaskMem(fmtPtr);
        if (hr != 0) return "Initialize hr=0x" + hr.ToString("X8");
        Guid rid = typeof(IAudioCaptureClient).GUID;
        object co;
        hr = client.GetService(ref rid, out co);
        if (hr != 0) return "GetService hr=0x" + hr.ToString("X8");
        var cap = (IAudioCaptureClient)co;
        hr = client.Start();
        if (hr != 0) return "Start hr=0x" + hr.ToString("X8");
        var ms = new MemoryStream();
        var sw = System.Diagnostics.Stopwatch.StartNew();
        byte[] tmp = new byte[0];
        while (sw.Elapsed.TotalSeconds < seconds) {
            uint packet;
            cap.GetNextPacketSize(out packet);
            if (packet == 0) { Thread.Sleep(10); continue; }
            while (packet > 0) {
                IntPtr p; uint frames; uint flags; ulong pos, qpc;
                hr = cap.GetBuffer(out p, out frames, out flags, out pos, out qpc);
                if (hr != 0) break;
                int bytes = (int)frames * wf.nBlockAlign;
                if (tmp.Length < bytes) tmp = new byte[bytes];
                Marshal.Copy(p, tmp, 0, bytes);
                ms.Write(tmp, 0, bytes);
                cap.ReleaseBuffer(frames);
                cap.GetNextPacketSize(out packet);
            }
        }
        client.Stop();
        File.WriteAllBytes(outPath, ms.ToArray());
        GC.KeepAlive(client); GC.KeepAlive(cap); GC.KeepAlive(dev);
        return string.Format("captured {0} bytes = {1:N2}s (ch={2} sr={3} bits={4}) -> {5}", ms.Length, ms.Length / (double)(wf.nAvgBytesPerSec), wf.nChannels, wf.nSamplesPerSec, wf.wBitsPerSample, outPath);
    }
}
"@
$outPath = if ($Out) { $Out } else { Join-Path $PSScriptRoot 'loopback.raw' }
[Cap]::Record($DeviceId, $Seconds, $outPath)
