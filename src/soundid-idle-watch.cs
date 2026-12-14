// soundid-idle-watch - keeps SoundID Reference's Chromium (CEF) helper processes
// frozen while the app's GUI is hidden, and resumes them when it is shown again.
//
// Build:
//   C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe /nologo /target:winexe
//       /optimize+ /out:soundid-idle-watch.exe soundid-idle-watch.cs
//
// Modes:
//   (no args)        run the watcher
//   --resume         thaw frozen helpers and exit (recovery after a hard kill)
//   --show           thaw helpers, show and focus the GUI, then exit
//   --hide           hide the GUI (same as closing it normally)
//   --status         print what the watcher sees and exit
//
// Options:
//   --suspend-after <sec>   hidden-for time before freezing (5..3600, default 30)
//   --poll <ms>             poll interval (250..30000, default 1500)
//   --log <path>            log file (default %LOCALAPPDATA%\SoundIdIdleWatch\watcher.log)
//
// Files in %LOCALAPPDATA%\SoundIdIdleWatch\:
//   watcher.log     activity log, rotated to watcher.log.1 at 200 KB
//   suspended.txt   pid, start time and pre-existing suspended-thread baseline per frozen helper
//   stop            create this file to make the watcher exit cleanly
//   show            create this file to thaw helpers and show the GUI
//
// Safety rules, enforced every poll:
//   1. Only descendants of the host process are ever frozen. The host is found by
//      parent/child structure and validated by (pid, start time); a second app
//      instance's host is a root of its own tree and is therefore protected too.
//   2. Nothing that owns a visible top-level window is frozen.
//   3. Freezing only starts after the host's GUI window exists, so helpers are
//      never frozen while the app is still initialising.
//   4. A process that is already suspended is adopted, never suspended twice. A
//      process that is only partly suspended is frozen with its pre-existing
//      suspended-thread count recorded, and a thaw is checked against that
//      baseline so the app's own suspended thread is never resumed.
//   5. If the host stops answering window messages for two polls, helpers are
//      thawed and freezing pauses for ten minutes.
//   6. When the host exits, everything frozen is thawed immediately.
//   7. suspended.txt records what is frozen; a hard kill is recovered by the next
//      start or by --resume, and entries that could not be thawed are kept.
//   8. Only processes in this session are touched, and only one watcher runs.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

internal static class Native
{
    [DllImport("ntdll.dll")]
    internal static extern int NtSuspendProcess(IntPtr processHandle);

    [DllImport("ntdll.dll")]
    internal static extern int NtResumeProcess(IntPtr processHandle);

    // Per-thread suspend/resume: the only way to be sure we resume exactly the
    // threads we suspended and never an app-owned suspended thread.
    internal const uint THREAD_SUSPEND_RESUME = 0x0002;
    internal const uint THREAD_QUERY_INFORMATION = 0x0040;

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern IntPtr OpenThread(uint access, bool inherit, uint threadId);

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern uint GetProcessIdOfThread(IntPtr threadHandle);

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern bool CloseHandle(IntPtr handle);

    [DllImport("ntdll.dll")]
    internal static extern int NtSuspendThread(IntPtr threadHandle, out int previousCount);

    [DllImport("ntdll.dll")]
    internal static extern int NtResumeThread(IntPtr threadHandle, out int previousCount);

    [DllImport("psapi.dll")]
    internal static extern bool EmptyWorkingSet(IntPtr processHandle);

    internal delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    internal static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);

    [DllImport("user32.dll")]
    internal static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

    [DllImport("user32.dll")]
    internal static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    internal static extern int GetClassName(IntPtr hWnd, StringBuilder className, int maxCount);

    [DllImport("user32.dll")]
    internal static extern bool ShowWindow(IntPtr hWnd, int command);

    [DllImport("user32.dll")]
    internal static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll", SetLastError = true)]
    internal static extern IntPtr SendMessageTimeout(
        IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam, uint flags, uint timeout, out IntPtr result);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    internal struct PROCESSENTRY32
    {
        public uint dwSize;
        public uint cntUsage;
        public uint th32ProcessID;
        public IntPtr th32DefaultHeapID;
        public uint th32ModuleID;
        public uint cntThreads;
        public uint th32ParentProcessID;
        public int pcPriClassBase;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string szExeFile;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint processId);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    internal static extern bool Process32First(IntPtr snapshot, ref PROCESSENTRY32 entry);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    internal static extern bool Process32Next(IntPtr snapshot, ref PROCESSENTRY32 entry);

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern bool AttachConsole(int processId);

    internal const uint TH32CS_SNAPPROCESS = 0x00000002;
    internal const uint SMTO_BLOCK = 0x0001;
    internal const uint SMTO_ABORTIFHUNG = 0x0002;
    internal const uint WM_NULL = 0x0000;
}

internal sealed class Member
{
    public int Pid;
    public uint ParentPid;
    public long StartTicks;          // 0 when unknown
    public Process Handle;
    public bool Frozen;
    public bool OwnsVisibleWindow;
    public int ResumeAttempts;

    // Threads this watcher suspended. A suspended thread cannot exit, so its id
    // stays valid while the process lives, which makes the record recoverable after
    // a hard kill. Resuming by id can never touch a thread the app suspended itself.
    public readonly List<int> SuspendedTids = new List<int>();

    // Consecutive observations of "our threads are not suspended any more". Requiring
    // two protects against a single misread: dropping the record while the process is
    // really suspended would leave it frozen with nothing able to thaw it.
    public int SuspectThaw;

    // Set when a thaw kept failing: stop hammering it every poll but keep it
    // recorded, so the state file still names it and --resume can finish the job.
    public bool ThawGaveUp;
}

internal static class Program
{
    private const string ProcessName = "SoundID Reference";
    private const string MutexName = "Local\\SoundIdIdleWatch";
    private const int ThawRetryLimit = 8;
    private const long WindowWaitMs = 600000;      // 10 min to produce a window
    private const long BanLifetimeMs = 1800000;    // a rejected host may be retried after 30 min

    private static string dataDir;
    private static string logFile;
    private static string stateFile;
    private static string stopFile;
    private static string stopFileLegacy;
    private static string showFile;
    private static string resumeFile;

    private static int suspendAfterSeconds = 30;
    private static int pollMilliseconds = 1500;

    private static readonly Stopwatch Clock = Stopwatch.StartNew();
    private static long cooldownUntilMs;
    private static int unresponsiveStrikes;

    private static readonly Dictionary<int, Member> Members = new Dictionary<int, Member>();
    private static readonly List<Member> Frozen = new List<Member>();

    private static int hostId;
    private static long hostStartTicks;
    private static int pollCount;
    private static bool hostWindowKnown;      // the host's GUI window has been seen at least once
    private static long hostAdoptedMs;
    private static long hiddenSinceMs = -1;
    private static bool appGoneLogged;
    private static bool noCandidateLogged;
    private static bool noWindowLogged;

    // Processes already seen acting as helpers, and hosts rejected for having no
    // GUI window (key -> expiry). Both are keyed by pid + start time so PID reuse is
    // harmless, and a ban expires so a slow or later-windowed host is not lost for
    // the session.
    private static readonly HashSet<string> KnownHelpers = new HashSet<string>();
    private static readonly Dictionary<string, long> BannedHosts = new Dictionary<string, long>();
    private static readonly HashSet<string> QuietOnce = new HashSet<string>();

    // Rooted so the JIT cannot finalise the mutex mid-run.
    private static Mutex instanceMutex;

    private static readonly string[] GuiClasses = { "Chrome_WidgetWin_0", "Chrome_WidgetWin_1", "ContainerWindow" };

    // ---------------------------------------------------------------- utilities

    private static void Log(string message)
    {
        try
        {
            File.AppendAllText(logFile,
                DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + message + Environment.NewLine,
                Encoding.UTF8);

            FileInfo info = new FileInfo(logFile);
            if (info.Exists && info.Length > 200 * 1024)
            {
                string rotated = logFile + ".1";
                try
                {
                    if (File.Exists(rotated)) File.Delete(rotated);
                    File.Move(logFile, rotated);
                }
                catch { }
            }
        }
        catch
        {
            // Logging must never take the watcher down.
        }
    }

    private static bool IsOption(string text)
    {
        return text != null && text.Length > 1 && text[0] == '-' && text[1] == '-';
    }

    private static int ParseInt(string[] args, string name, int fallback, int min, int max)
    {
        for (int i = 0; i < args.Length - 1; i++)
        {
            if (string.Equals(args[i], name, StringComparison.OrdinalIgnoreCase))
            {
                if (IsOption(args[i + 1])) return fallback;
                int value;
                if (int.TryParse(args[i + 1], out value))
                {
                    if (value < min) value = min;
                    if (value > max) value = max;
                    return value;
                }
                return fallback;
            }
        }
        return fallback;
    }

    private static string ParseString(string[] args, string name)
    {
        for (int i = 0; i < args.Length - 1; i++)
        {
            if (string.Equals(args[i], name, StringComparison.OrdinalIgnoreCase))
            {
                if (IsOption(args[i + 1])) return null;
                return args[i + 1];
            }
        }
        return null;
    }

    private static bool HasFlag(string[] args, string name)
    {
        for (int i = 0; i < args.Length; i++)
        {
            // Do not mistake an option's value for a flag.
            bool isValue = i > 0 && (args[i - 1] == "--log" || args[i - 1] == "--suspend-after" || args[i - 1] == "--poll");
            if (isValue) continue;
            if (string.Equals(args[i], name, StringComparison.OrdinalIgnoreCase)) return true;
        }
        return false;
    }

    private static long SafeStartTicks(Process process)
    {
        try { return process.StartTime.ToUniversalTime().Ticks; }
        catch { return 0; }
    }

    private static string Key(int pid, long startTicks)
    {
        return pid.ToString() + ":" + startTicks.ToString();
    }

    // A helper record is only useful when keyed by a real start time; "pid:0" would
    // never match again and could mask a real process, so it is simply not recorded.
    private static void RememberHelper(Member member)
    {
        if (member.StartTicks == 0) return;
        KnownHelpers.Add(Key(member.Pid, member.StartTicks));
    }

    private static bool IsKnownHelper(Member member)
    {
        if (KnownHelpers.Contains(Key(member.Pid, member.StartTicks))) return true;
        return member.StartTicks != 0 && KnownHelpers.Contains(Key(member.Pid, 0));
    }

    private static bool IsBanned(Member member)
    {
        if (BannedHosts.ContainsKey(Key(member.Pid, member.StartTicks))) return true;
        return member.StartTicks != 0 && BannedHosts.ContainsKey(Key(member.Pid, 0));
    }

    // --------------------------------------------------------- process listing

    private static void Forget(int pid)
    {
        Member member;
        if (!Members.TryGetValue(pid, out member)) return;
        Members.Remove(pid);
        bool wasFrozen = member.Frozen;
        Frozen.Remove(member);
        try { member.Handle.Dispose(); }
        catch { }
        if (wasFrozen) SaveState();
    }

    private static void ClearMembers()
    {
        foreach (int pid in new List<int>(Members.Keys)) Forget(pid);
    }

    private static bool IsDead(Member member)
    {
        // An exception while asking is not proof of death: keep the member.
        try { return member.Handle.HasExited; }
        catch { return false; }
    }

    private static void BuildMembers(int mySessionId)
    {
        foreach (KeyValuePair<int, Member> entry in new List<KeyValuePair<int, Member>>(Members))
        {
            if (IsDead(entry.Value)) Forget(entry.Key);
        }

        Dictionary<int, uint> parents = ParentMap();

        Process[] all;
        try { all = Process.GetProcessesByName(ProcessName); }
        catch { all = new Process[0]; }

        foreach (Process process in all)
        {
            bool dispose = true;
            try
            {
                if (process.SessionId != mySessionId) continue;

                int pid = process.Id;
                if (Members.ContainsKey(pid)) continue;

                Member member = new Member();
                member.Pid = pid;
                member.Handle = process;
                member.StartTicks = SafeStartTicks(process);
                uint parent;
                member.ParentPid = parents.TryGetValue(pid, out parent) ? parent : 0;
                Members[pid] = member;
                dispose = false;
            }
            catch
            {
                // Process vanished between listing and inspection.
            }
            finally
            {
                if (dispose) process.Dispose();
            }
        }

        PruneKnownHelpers();
    }

    // Drop helper/ban records for processes that no longer exist (the key carries
    // the start time, so a recycled PID does not inherit an old verdict). A key whose
    // start time is 0 cannot be validated against anything, so it is dropped too.
    private static void PruneKnownHelpers()
    {
        if (Members.Count == 0)
        {
            KnownHelpers.Clear();
            BannedHosts.Clear();
            QuietOnce.Clear();
            return;
        }

        List<string> stale = new List<string>();
        foreach (string key in KnownHelpers)
        {
            if (IsStaleKey(key)) stale.Add(key);
        }
        foreach (string key in stale) KnownHelpers.Remove(key);

        stale.Clear();
        foreach (KeyValuePair<string, long> ban in BannedHosts)
        {
            if (IsStaleKey(ban.Key) || ban.Value <= Clock.ElapsedMilliseconds)
                stale.Add(ban.Key);
        }
        foreach (string key in stale) BannedHosts.Remove(key);
    }

    private static bool IsStaleKey(string key)
    {
        int colon = key.IndexOf(':');
        int pid;
        if (colon <= 0 || !int.TryParse(key.Substring(0, colon), out pid)) return true;

        Member member;
        if (!Members.TryGetValue(pid, out member)) return true;

        long ticks;
        if (!long.TryParse(key.Substring(colon + 1), out ticks)) return true;
        if (ticks == 0) return true;                       // not keyed safely
        if (member.StartTicks != 0 && ticks != member.StartTicks) return true;   // recycled
        return false;
    }

    private static Dictionary<int, uint> ParentMap()
    {
        Dictionary<int, uint> map = new Dictionary<int, uint>();
        IntPtr snapshot = Native.CreateToolhelp32Snapshot(Native.TH32CS_SNAPPROCESS, 0);
        if (snapshot == new IntPtr(-1)) return map;
        try
        {
            Native.PROCESSENTRY32 entry = new Native.PROCESSENTRY32();
            entry.dwSize = (uint)Marshal.SizeOf(typeof(Native.PROCESSENTRY32));
            if (Native.Process32First(snapshot, ref entry))
            {
                do
                {
                    map[(int)entry.th32ProcessID] = entry.th32ParentProcessID;
                    entry.dwSize = (uint)Marshal.SizeOf(typeof(Native.PROCESSENTRY32));
                }
                while (Native.Process32Next(snapshot, ref entry));
            }
        }
        finally
        {
            Native.CloseHandle(snapshot);
        }
        return map;
    }

    // ---------------------------------------------------------------- windows

    private static void ClassifyWindows()
    {
        foreach (Member member in Members.Values) member.OwnsVisibleWindow = false;

        Native.EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
        {
            uint pid;
            Native.GetWindowThreadProcessId(hWnd, out pid);
            Member member;
            if (!Members.TryGetValue((int)pid, out member)) return true;
            if (Native.IsWindowVisible(hWnd)) member.OwnsVisibleWindow = true;
            return true;
        }, IntPtr.Zero);
    }

    private static bool IsGuiClass(string cls)
    {
        for (int i = 0; i < GuiClasses.Length; i++)
        {
            if (GuiClasses[i] == cls) return true;
        }
        return false;
    }

    // Any visible top-level window owned by the host counts as "the GUI is up";
    // the class list is only used to pick a window to show or hide.
    private static bool AnyWindowVisible(int pid)
    {
        return AnyTopLevelWindow(pid, true);
    }

    // Window *existence*, visible or not, and regardless of class: the class names
    // are a CEF implementation detail and must not decide whether the host is real.
    private static bool AnyTopLevelWindow(int pid, bool requireVisible)
    {
        bool found = false;
        Native.EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
        {
            uint owner;
            Native.GetWindowThreadProcessId(hWnd, out owner);
            if ((int)owner != pid) return true;
            if (requireVisible && !Native.IsWindowVisible(hWnd)) return true;
            found = true;
            return false;
        }, IntPtr.Zero);
        return found;
    }

    private static IntPtr GuiWindowOf(int pid)
    {
        IntPtr found = IntPtr.Zero;
        Native.EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
        {
            uint owner;
            Native.GetWindowThreadProcessId(hWnd, out owner);
            if ((int)owner != pid) return true;

            StringBuilder name = new StringBuilder(256);
            Native.GetClassName(hWnd, name, name.Capacity);
            if (!IsGuiClass(name.ToString())) return true;
            found = hWnd;
            return false;
        }, IntPtr.Zero);
        return found;
    }

    private static bool HostResponds(int pid)
    {
        IntPtr window = GuiWindowOf(pid);
        if (window == IntPtr.Zero) return true;   // freezing is gated on this window existing

        IntPtr result;
        IntPtr ok = Native.SendMessageTimeout(window, Native.WM_NULL, IntPtr.Zero, IntPtr.Zero,
            Native.SMTO_BLOCK | Native.SMTO_ABORTIFHUNG, 3000, out result);
        return ok != IntPtr.Zero;
    }

    // .NET caches Process.Threads, so reading a long-lived Process object reports the
    // state from the first access. Always re-open and Refresh before asking.
    // Tri-state on purpose: "gone" and "could not read" must not look like "thawed",
    // or a state entry would be dropped while the process is still suspended.
    private enum ThreadQuery { Gone, Unknown, Ok }

    private static ThreadQuery QueryThreads(int pid, out int total, out int suspended)
    {
        total = 0;
        suspended = 0;
        try
        {
            using (Process fresh = Process.GetProcessById(pid))
            {
                fresh.Refresh();
                foreach (ProcessThread thread in fresh.Threads)
                {
                    total++;
                    try
                    {
                        if (thread.ThreadState == System.Diagnostics.ThreadState.Wait &&
                            thread.WaitReason == ThreadWaitReason.Suspended) suspended++;
                    }
                    catch { }
                    finally { try { thread.Dispose(); } catch { } }
                }
                return total > 0 ? ThreadQuery.Ok : ThreadQuery.Unknown;
            }
        }
        catch (ArgumentException) { return ThreadQuery.Gone; }        // no such process
        catch (InvalidOperationException) { return ThreadQuery.Gone; } // exited mid-call
        catch { return ThreadQuery.Unknown; }
    }

    // Returns null when the process could not be enumerated at all (gone, or access
    // denied). Callers must not read that as "no threads are suspended".
    private static List<int> ThreadIds(int pid, bool onlySuspended)
    {
        List<int> ids = new List<int>();
        try
        {
            using (Process fresh = Process.GetProcessById(pid))
            {
                fresh.Refresh();
                foreach (ProcessThread thread in fresh.Threads)
                {
                    try
                    {
                        bool isSuspended = thread.ThreadState == System.Diagnostics.ThreadState.Wait &&
                                           thread.WaitReason == ThreadWaitReason.Suspended;
                        if (!onlySuspended || isSuspended) ids.Add(thread.Id);
                    }
                    catch { }
                    finally { try { thread.Dispose(); } catch { } }
                }
                return ids.Count > 0 ? ids : null;   // a live process always has threads
            }
        }
        catch { return null; }
    }

    // Suspend one thread and report the suspend count it had before the call. The
    // count is what makes ownership provable: 0 means we are the only suspender, so
    // one resume later returns the thread to running. Anything above 0 means somebody
    // else (the app, or a leftover freeze) already held it and must be left alone.
    private static bool TrySuspendThread(int tid, out int previous)
    {
        previous = 0;
        IntPtr handle = Native.OpenThread(Native.THREAD_SUSPEND_RESUME, false, (uint)tid);
        if (handle == IntPtr.Zero) return false;
        try
        {
            return Native.NtSuspendThread(handle, out previous) == 0;
        }
        finally { Native.CloseHandle(handle); }
    }

    // Resumes one thread this watcher suspended. Returns false when the thread may
    // still be suspended (handle refused), so the caller keeps the record. A thread
    // id that no longer exists, or that now belongs to another process, is treated as
    // nothing to do: suspended threads cannot exit, so reuse means it was resumed and
    // exited behind our back.
    private static bool ResumeThread(int pid, int tid)
    {
        IntPtr handle = Native.OpenThread(
            Native.THREAD_SUSPEND_RESUME | Native.THREAD_QUERY_INFORMATION, false, (uint)tid);
        if (handle == IntPtr.Zero)
        {
            List<int> live = ThreadIds(pid, false);
            if (live == null) return false;        // cannot tell - keep the record
            return !live.Contains(tid);            // gone -> nothing left to resume
        }
        try
        {
            uint owner = Native.GetProcessIdOfThread(handle);
            if (owner != 0 && (int)owner != pid) return true;   // id was recycled
            int previous;
            return Native.NtResumeThread(handle, out previous) == 0;
        }
        finally { Native.CloseHandle(handle); }
    }

    // How many of these thread ids are still suspended right now, or -1 when the
    // process could not be read. -1 must never be treated as "thawed".
    private static int StillSuspended(int pid, List<int> tids)
    {
        if (tids.Count == 0) return 0;
        List<int> ids = ThreadIds(pid, true);
        if (ids == null) return -1;
        HashSet<int> suspended = new HashSet<int>(ids);
        int count = 0;
        foreach (int tid in tids)
        {
            if (suspended.Contains(tid)) count++;
        }
        return count;
    }

    // ------------------------------------------------------------ host picking

    private static bool HostStillValid()
    {
        if (hostId == 0) return false;
        Member member;
        if (!Members.TryGetValue(hostId, out member)) return false;
        if (IsDead(member)) return false;

        if (hostStartTicks != 0)
        {
            long now = SafeStartTicks(member.Handle);
            if (now != 0 && now != hostStartTicks) return false;   // PID was recycled
        }
        return true;
    }

    // The host parents the most other members and is not itself a child of one.
    // Processes already seen acting as helpers are never promoted.
    private static Member SelectHost()
    {
        Dictionary<int, int> childCount = new Dictionary<int, int>();
        foreach (Member member in Members.Values)
        {
            if (!childCount.ContainsKey(member.Pid)) childCount[member.Pid] = 0;
            if (member.ParentPid != 0 && Members.ContainsKey((int)member.ParentPid))
                childCount[(int)member.ParentPid] = childCount[(int)member.ParentPid] + 1;
        }

        Member best = null;
        int bestScore = -1;
        foreach (Member member in Members.Values)
        {
            if (member.ParentPid != 0 && Members.ContainsKey((int)member.ParentPid)) continue;
            if (IsKnownHelper(member)) continue;
            if (IsBanned(member)) continue;
            if (member.Frozen) continue;      // a frozen process cannot be the GUI host

            int score = childCount[member.Pid];
            if (best == null || score > bestScore)
            {
                best = member;
                bestScore = score;
            }
            else if (score == bestScore && member.StartTicks != 0 &&
                     (best.StartTicks == 0 || member.StartTicks < best.StartTicks))
            {
                best = member;
            }
        }
        return best;
    }

    private static void AdoptHost()
    {
        Member best = SelectHost();
        if (best == null)
        {
            // Nothing but helpers from a departed instance: stay idle rather than
            // promote one of them, which is how v1 froze a live app forever.
            hostId = 0;
            hostStartTicks = 0;
            if (!noCandidateLogged)
            {
                Log("no host candidate - leaving " + Members.Count + " orphaned helper(s) alone");
                noCandidateLogged = true;
            }
            return;
        }

        hostId = best.Pid;
        hostStartTicks = best.StartTicks;
        hostAdoptedMs = Clock.ElapsedMilliseconds;
        hostWindowKnown = false;
        hiddenSinceMs = -1;
        unresponsiveStrikes = 0;
        cooldownUntilMs = 0;
        noCandidateLogged = false;
        noWindowLogged = false;
        appGoneLogged = false;

        string started = "-";
        try { started = best.Handle.StartTime.ToString("HH:mm:ss"); }
        catch { }
        Log("host adopted: pid " + hostId + " (started " + started + ", " + Members.Count + " process(es) in group)");
    }

    private static bool SomeMemberOwnsVisibleWindow()
    {
        foreach (Member member in Members.Values)
        {
            if (member.OwnsVisibleWindow) return true;
        }
        return false;
    }

    // Root members other than the given pid: how many hosts we could still pick.
    private static int OtherRootCandidates(int pid)
    {
        int count = 0;
        foreach (Member member in Members.Values)
        {
            if (member.Pid == pid) continue;
            if (member.ParentPid != 0 && Members.ContainsKey((int)member.ParentPid)) continue;
            if (IsKnownHelper(member) || IsBanned(member) || member.Frozen) continue;
            count++;
        }
        return count;
    }

    private static void ReleaseHost(string why)
    {
        bool hadHost = hostId != 0;
        if (hadHost) Log("host " + hostId + " lost (" + why + ")");

        hostId = 0;
        hostStartTicks = 0;
        hostAdoptedMs = 0;
        hostWindowKnown = false;
        hiddenSinceMs = -1;
        unresponsiveStrikes = 0;
        cooldownUntilMs = 0;

        // Deliberately NOT clearing KnownHelpers here: this runs immediately before
        // the next AdoptHost, and forgetting which processes were helpers is exactly
        // how a leftover helper gets promoted to "host".
        ThawAll("host lost");
    }

    // ------------------------------------------------------------------ freeze

    private static bool IsDescendantOfHost(Member member)
    {
        int pid = (int)member.ParentPid;
        int guard = 0;
        while (pid != 0 && guard++ < 32)
        {
            if (pid == hostId) return true;
            Member parent;
            if (!Members.TryGetValue(pid, out parent)) return false;
            pid = (int)parent.ParentPid;
        }
        return false;
    }

    private static bool CanFreeze(Member member)
    {
        if (member.Pid == hostId) return false;
        if (member.Frozen) return false;
        if (member.OwnsVisibleWindow) return false;
        // Only the adopted host's own descendants: a second app instance's host is
        // a root of a different tree and must stay untouched.
        return IsDescendantOfHost(member);
    }

    private static void Freeze(Member member)
    {
        // Without a start time the record could not be trusted after a crash, so a
        // process we cannot key is left running rather than frozen unrecoverably.
        if (member.StartTicks == 0)
        {
            if (QuietOnce.Add("noticks:" + member.Pid))
                Log("pid " + member.Pid + " start time unreadable - not freezing it (the record would be unrecoverable)");
            return;
        }

        // Suspend thread by thread and remember exactly which ids we suspended. The
        // process-wide call cannot be undone safely: a resume decrements *every*
        // thread, including one the app suspended itself. Each suspend reports the
        // count the thread already had, so a thread somebody else was holding is
        // released again immediately and never enters the record.
        int appHeld = 0;
        for (int pass = 0; pass < 8; pass++)
        {
            int total;
            int suspended;
            // Break rather than return: threads suspended in an earlier pass must still
            // be recorded even if the enumeration fails now, or they would stay
            // suspended with nothing pointing at them.
            if (QueryThreads(member.Pid, out total, out suspended) != ThreadQuery.Ok) break;
            if (total > 0 && suspended == total) break;   // everything is down already

            List<int> ids = ThreadIds(member.Pid, false);
            if (ids == null) break;

            bool progressed = false;
            foreach (int tid in ids)
            {
                if (member.SuspendedTids.Contains(tid)) continue;
                int previous;
                if (!TrySuspendThread(tid, out previous)) continue;
                if (previous > 0)
                {
                    // Already suspended before we touched it: give it back untouched.
                    if (!ResumeThread(member.Pid, tid))
                        Log("pid " + member.Pid + ": could not undo the extra suspend on thread " + tid);
                    appHeld++;
                    continue;
                }
                member.SuspendedTids.Add(tid);
                progressed = true;
            }

            // Journal as soon as the first thread is down: a crash from here on must
            // leave the next start something it can resume.
            if (member.SuspendedTids.Count > 0 && !member.Frozen)
            {
                member.Frozen = true;
                member.ThawGaveUp = false;
                member.ResumeAttempts = 0;
                member.SuspectThaw = 0;
                Frozen.Add(member);
                RememberHelper(member);
                SaveState();
            }

            if (!progressed) break;
        }

        if (appHeld > 0 && QuietOnce.Add("appheld:" + member.Pid))
            Log("pid " + member.Pid + ": " + appHeld + " thread(s) were already suspended - left them alone");

        if (!member.Frozen)
        {
            if (QuietOnce.Add("nothing:" + member.Pid))
                Log("could not suspend any thread of pid " + member.Pid + " - leaving it running");
            return;
        }

        // A stale id list would make this look frozen while nothing is suspended.
        // -1 (unreadable) is not evidence either way, so only a definite 0 clears it.
        int still = StillSuspended(member.Pid, member.SuspendedTids);
        if (still == 0)
        {
            member.SuspendedTids.Clear();
            member.Frozen = false;
            member.SuspectThaw = 0;
            Frozen.Remove(member);
            SaveState();
            Log("pid " + member.Pid + ": no thread was actually suspended - leaving it running");
            return;
        }

        SaveState();   // capture ids found in later passes, before the slower trim

        bool trimmed = false;
        try { trimmed = Native.EmptyWorkingSet(member.Handle.Handle); }
        catch { }
        if (!trimmed) Log("EmptyWorkingSet failed for " + member.Pid + " (frozen anyway)");
    }

    private static void Thaw(Member member, string reason)
    {
        if (!member.Frozen) return;

        if (IsDead(member))
        {
            member.Frozen = false;
            member.SuspendedTids.Clear();
            member.SuspectThaw = 0;
            Frozen.Remove(member);
            SaveState();
            return;
        }

        // Resume only the ids this watcher incremented. A thread the app suspended
        // itself is never in this list, so it cannot be resumed by mistake, and a
        // repeat resume of ours is a no-op once the id has been dropped.
        foreach (int tid in new List<int>(member.SuspendedTids))
        {
            if (ResumeThread(member.Pid, tid)) member.SuspendedTids.Remove(tid);
        }

        if (member.SuspendedTids.Count > 0)
        {
            member.ResumeAttempts++;
            if (member.ResumeAttempts <= 3)
                Log("pid " + member.Pid + ": " + member.SuspendedTids.Count +
                    " thread handle(s) refused a resume (attempt " + member.ResumeAttempts + ") - will retry");
            if (member.ResumeAttempts > ThawRetryLimit)
            {
                member.ThawGaveUp = true;
                Log("pid " + member.Pid + " still has unthawed thread handles after " +
                    member.ResumeAttempts + " attempts - giving up automatic retries (run --resume once)");
            }
            return;
        }

        member.Frozen = false;
        member.ResumeAttempts = 0;
        member.SuspectThaw = 0;
        member.ThawGaveUp = false;
        Frozen.Remove(member);
        Log("thawed " + member.Pid + " (" + reason + ")");
        SaveState();
    }

    private static void ThawAll(string reason)
    {
        if (Frozen.Count == 0) return;
        int count = Frozen.Count;
        foreach (Member member in new List<Member>(Frozen)) Thaw(member, reason);
        SaveState();
        int retrying = 0;
        foreach (Member member in Frozen) { if (!member.ThawGaveUp) retrying++; }
        Log("thaw pass done for " + count + " helper process(es) - " + reason +
            (Frozen.Count > 0
                ? " (" + Frozen.Count + " still suspended, " +
                  (retrying > 0 ? retrying + " will retry" : "all gave up - see --status") + ")"
                : ""));
    }

    // --------------------------------------------------- crash-safe bookkeeping

    private static void SaveState()
    {
        try
        {
            if (Frozen.Count == 0 && Leftovers.Count == 0)
            {
                if (File.Exists(stateFile)) File.Delete(stateFile);
                return;
            }

            StringBuilder text = new StringBuilder();
            foreach (Member member in Frozen)
                text.AppendLine(BuildRecord(member.Pid, member.StartTicks, member.SuspendedTids));
            foreach (string leftover in Leftovers) text.AppendLine(leftover);

            string temp = stateFile + ".tmp";
            File.WriteAllText(temp, text.ToString(), Encoding.UTF8);
            if (File.Exists(stateFile))
            {
                // Replace in one step: delete-then-move could lose every record if the
                // watcher died in between.
                try { File.Replace(temp, stateFile, null); }
                catch
                {
                    File.Delete(stateFile);
                    File.Move(temp, stateFile);
                }
            }
            else
            {
                File.Move(temp, stateFile);
            }
        }
        catch (Exception ex)
        {
            Log("could not write state file: " + ex.Message);
        }
    }

    // Entries from a previous run that could not be resumed yet. They are rewritten
    // to the state file alongside our own records and retried in the background, so a
    // process that needed two resumes is not forgotten until the next restart.
    private static readonly List<string> Leftovers = new List<string>();

    private static bool RecoverFromState(bool toConsole)
    {
        if (!File.Exists(stateFile))
        {
            if (toConsole) Console.WriteLine("nothing recorded as frozen (" + stateFile + " does not exist)");
            Leftovers.Clear();
            return true;
        }

        string[] lines;
        try { lines = File.ReadAllLines(stateFile); }
        catch (Exception ex)
        {
            Log("could not read state file: " + ex.Message + " - leaving it in place");
            if (toConsole) Console.WriteLine("could not read " + stateFile + ": " + ex.Message);
            return false;
        }

        List<string> keep = new List<string>();
        int thawed = 0;

        foreach (string raw in lines)
        {
            if (raw == null || raw.Trim().Length == 0) continue;

            // Format:
            //   t2 <pid> <startTicks> <tid,tid,...>   (current: exact thread ids)
            //   <pid> <startTicks> <tids|->           (v15: same, no version prefix)
            //   <pid> <startTicks> <baselineCount>    (v13 and earlier: one number)
            // Only the versioned and comma/`-` forms may be resumed by thread id; a
            // bare number is an old thread *count* and must never be read as a tid.
            string[] parts = raw.Split(' ');
            bool versioned = parts.Length > 0 && parts[0] == "t2";
            int offset = versioned ? 1 : 0;
            int pid;
            if (parts.Length < offset + 1 || !int.TryParse(parts[offset], out pid)) continue;
            long ticks = 0;
            if (parts.Length > offset + 1) long.TryParse(parts[offset + 1], out ticks);
            string tidField = parts.Length > offset + 2 ? parts[offset + 2] : "-";

            // Old records stored a small suspended-thread *count* in this field, current
            // ones store a list of thread ids. Only a small integer can be a count; a
            // single large number is one thread id, anything else is unreadable and the
            // record is kept.
            bool legacyBaseline = false;
            if (!versioned && tidField != "-" && tidField.IndexOf(',') < 0)
            {
                int baseline;
                legacyBaseline = int.TryParse(tidField, out baseline) && baseline >= 0 && baseline <= 64;
            }

            if (ticks == 0)
            {
                // Without a start time a recycled pid could belong to anything, but the
                // threads are still suspended, so the record is kept rather than lost.
                Log("recorded pid " + pid + " has no start time - keeping it recorded");
                if (toConsole) Console.WriteLine("pid " + pid + ": no start time in the record, cannot verify it - kept");
                keep.Add(raw);
                continue;
            }

            try
            {
                using (Process process = Process.GetProcessById(pid))
                {
                    int mySession = Process.GetCurrentProcess().SessionId;
                    int theirSession;
                    try { theirSession = process.SessionId; }
                    catch (Exception sessionError)
                    {
                        Log("cannot read the session of recorded pid " + pid + " (" + sessionError.Message + ") - keeping it recorded");
                        if (toConsole) Console.WriteLine("pid " + pid + ": session unreadable - kept");
                        keep.Add(raw);
                        continue;
                    }
                    if (theirSession != mySession)
                    {
                        Log("recorded pid " + pid + " is in another session - keeping it recorded");
                        if (toConsole) Console.WriteLine("pid " + pid + ": another session - left alone");
                        keep.Add(raw);   // that session's watcher owns the recovery
                        continue;
                    }

                    long actual = SafeStartTicks(process);
                    if (actual == 0)
                    {
                        // Unreadable start time is not proof of reuse: keep the record.
                        Log("start time of recorded pid " + pid + " is unreadable - keeping it recorded");
                        if (toConsole) Console.WriteLine("pid " + pid + ": start time unreadable - kept");
                        keep.Add(raw);
                        continue;
                    }
                    if (actual != ticks)
                    {
                        Log("pid " + pid + " was recycled - not touching it");
                        if (toConsole) Console.WriteLine("pid " + pid + ": pid was reused - dropped");
                        continue;
                    }

                    if (legacyBaseline || tidField == "-" || tidField.Length == 0)
                    {
                        // No thread ids were recorded, so one process-wide resume is the
                        // only way back. It also decrements threads the app suspended
                        // itself, which is why this form is never written any more.
                        int status = Native.NtResumeProcess(process.Handle);
                        if (status != 0)
                        {
                            Log("legacy record pid " + pid + " would not resume (NTSTATUS 0x" + status.ToString("X8") + ") - keeping it");
                            if (toConsole) Console.WriteLine("pid " + pid + ": would not resume - will retry");
                            keep.Add(raw);
                            continue;
                        }
                        int total;
                        int suspended;
                        ThreadQuery query = QueryThreads(pid, out total, out suspended);
                        if (query == ThreadQuery.Ok && suspended > 0)
                        {
                            if (QuietOnce.Add("legacy:" + pid))
                                Log("legacy record pid " + pid + " still has " + suspended + " suspended thread(s) - keeping it");
                            if (toConsole) Console.WriteLine("pid " + pid + ": still suspended - will retry");
                            keep.Add(raw);
                            continue;
                        }
                        Log("legacy record pid " + pid + " resumed process-wide (no thread ids were recorded)");
                        if (toConsole) Console.WriteLine("pid " + pid + ": resumed (legacy record, no thread ids)");
                        thawed++;
                        continue;
                    }

                    List<int> tids = ParseTids(tidField);
                    if (tids.Count == 0)
                    {
                        // Garbage instead of ids: never claim a process is thawed on the
                        // strength of a record that could not be parsed.
                        if (QuietOnce.Add("badrecord:" + pid))
                            Log("recorded pid " + pid + " has an unreadable thread list - keeping it recorded");
                        if (toConsole) Console.WriteLine("pid " + pid + ": unreadable thread list - kept");
                        keep.Add(raw);
                        continue;
                    }

                    List<int> refused = new List<int>();
                    foreach (int tid in tids)
                    {
                        if (!ResumeThread(pid, tid)) refused.Add(tid);
                    }
                    if (refused.Count > 0)
                    {
                        if (QuietOnce.Add("leftover:" + pid))
                            Log("pid " + pid + ": " + refused.Count + " thread handle(s) refused a resume - keeping them recorded");
                        if (toConsole) Console.WriteLine("pid " + pid + ": " + refused.Count + " thread(s) refused a resume - will retry");
                        keep.Add(BuildRecord(pid, ticks, refused));
                        continue;
                    }

                    Log("thawed leftover pid " + pid);
                    if (toConsole) Console.WriteLine("pid " + pid + ": thawed");
                    thawed++;
                }
            }
            catch (ArgumentException)
            {
                Log("leftover pid " + pid + " no longer exists - dropping its record");
                if (toConsole) Console.WriteLine("pid " + pid + ": gone - dropped");
            }
            catch (Exception ex)
            {
                // Access denied and friends: the threads may still be suspended, so the
                // record must survive.
                Log("could not inspect leftover pid " + pid + " (" + ex.Message + ") - keeping it recorded");
                if (toConsole) Console.WriteLine("pid " + pid + ": " + ex.Message + " - kept");
                keep.Add(raw);
            }
        }

        Leftovers.Clear();
        Leftovers.AddRange(keep);
        SaveState();

        if (toConsole && Leftovers.Count > 0)
        {
            Console.WriteLine(Leftovers.Count + " record(s) still pending; they are retried in the background");
            return false;
        }
        return Leftovers.Count == 0;
    }

    private static List<int> ParseTids(string field)
    {
        List<int> tids = new List<int>();
        foreach (string piece in field.Split(','))
        {
            int tid;
            if (int.TryParse(piece, out tid)) tids.Add(tid);
        }
        return tids;
    }

    private static string BuildRecord(int pid, long ticks, List<int> tids)
    {
        StringBuilder text = new StringBuilder();
        text.Append("t2 ").Append(pid).Append(' ').Append(ticks).Append(' ');
        if (tids.Count == 0) text.Append('-');
        else
        {
            for (int i = 0; i < tids.Count; i++)
            {
                if (i > 0) text.Append(',');
                text.Append(tids[i]);
            }
        }
        return text.ToString();
    }

    // ------------------------------------------------------------- recovery CLI

    private static int ResumeRecorded()
    {
        return RecoverFromState(true) ? 0 : 1;
    }

    // A running watcher owns the live records in memory; a second process resuming
    // the same thread ids from the file would double-resume them (and a re-suspend by
    // the app in that window would be undone by the second resume). So the CLI asks
    // the running watcher to thaw instead of touching threads itself.
    private static bool DaemonRunning()
    {
        try
        {
            using (Mutex existing = Mutex.OpenExisting(MutexName)) { }
            return true;
        }
        catch (UnauthorizedAccessException) { return true; }   // exists, just not ours to open
        catch { return false; }
    }

    private static int RequestResumeFromDaemon()
    {
        try { File.WriteAllText(resumeFile, DateTime.Now.ToString("O"), Encoding.UTF8); }
        catch (Exception ex)
        {
            Console.WriteLine("could not ask the running watcher to thaw: " + ex.Message);
            return 1;
        }

        int waited = 0;
        while (File.Exists(resumeFile) && waited < 5000)
        {
            Thread.Sleep(100);
            waited += 100;
        }
        if (File.Exists(resumeFile))
        {
            Console.WriteLine("the running watcher did not pick the resume request up within 5 s");
            return 1;
        }
        Console.WriteLine("asked the running watcher to thaw its helpers");
        return 0;
    }

    // Emergency only: process-wide resume of every SoundID process. This decrements
    // every thread, including any the app suspended itself, so it is not the normal
    // path and is only offered for a state the precise records cannot describe.
    private static int ResumeEverything(int mySessionId)
    {
        BuildMembers(mySessionId);
        if (Members.Count == 0)
        {
            Console.WriteLine("SoundID Reference is not running");
            Leftovers.Clear();
            SaveState();
            return 0;
        }

        int resumed = 0;
        List<string> failed = new List<string>();
        foreach (Member member in new List<Member>(Members.Values))
        {
            try
            {
                int status = Native.NtResumeProcess(member.Handle.Handle);
                if (status != 0) failed.Add(member.Pid + " NTSTATUS 0x" + status.ToString("X8"));
                else resumed++;
            }
            catch (Exception ex)
            {
                failed.Add(member.Pid + " " + ex.Message);
            }
        }

        Console.WriteLine("process-wide resumed " + resumed + " of " + Members.Count + " SoundID process(es)");
        foreach (string item in failed) Console.WriteLine("  could not resume: " + item);

        if (failed.Count == 0)
        {
            Leftovers.Clear();
            SaveState();
        }

        return failed.Count == 0 ? 0 : 1;
    }

    private static void ShowGui(int mySessionId)
    {
        BuildMembers(mySessionId);
        if (Members.Count == 0) { Console.WriteLine("SoundID Reference is not running"); return; }

        IntPtr window = IntPtr.Zero;
        int owner = 0;
        foreach (Member member in Members.Values)
        {
            IntPtr candidate = GuiWindowOf(member.Pid);
            if (candidate == IntPtr.Zero) continue;
            window = candidate;
            owner = member.Pid;
            if (!Native.IsWindowVisible(candidate)) break;   // prefer a hidden one we can reveal
        }

        if (window == IntPtr.Zero) { Console.WriteLine("no GUI window found"); return; }

        Native.ShowWindow(window, 9);   // SW_RESTORE
        Native.ShowWindow(window, 5);   // SW_SHOW
        Native.SetForegroundWindow(window);
        Console.WriteLine("shown window " + window + " of pid " + owner);
    }

    private static void HideGui(int mySessionId)
    {
        if (Process.GetProcessesByName("soundid-idle-watch").Length == 0)
            Console.WriteLine("note: the idle watcher is not running - nothing will freeze the GUI again");

        BuildMembers(mySessionId);
        if (Members.Count == 0) { Console.WriteLine("SoundID Reference is not running"); return; }

        IntPtr window = IntPtr.Zero;
        int owner = 0;
        foreach (Member member in Members.Values)
        {
            IntPtr candidate = GuiWindowOf(member.Pid);
            if (candidate == IntPtr.Zero) continue;
            window = candidate;
            owner = member.Pid;
            if (Native.IsWindowVisible(candidate)) break;
        }

        if (window == IntPtr.Zero) { Console.WriteLine("no GUI window found"); return; }
        Native.ShowWindow(window, 0);   // SW_HIDE
        Console.WriteLine("hid window " + window + " of pid " + owner);
    }

    private static void PrintStatus(int mySessionId)
    {
        Console.WriteLine("data dir : " + dataDir);

        int recorded = 0;
        Dictionary<int, int> heldByPid = new Dictionary<int, int>();
        if (File.Exists(stateFile))
        {
            try
            {
                foreach (string line in File.ReadAllLines(stateFile))
                {
                    if (line == null || line.Trim().Length == 0) continue;
                    recorded++;
                    string[] parts = line.Split(' ');
                    int offset = parts.Length > 0 && parts[0] == "t2" ? 1 : 0;
                    int pid;
                    if (parts.Length <= offset || !int.TryParse(parts[offset], out pid)) continue;
                    string tidField = parts.Length > offset + 2 ? parts[offset + 2] : "-";
                    int count = tidField == "-" ? 0 : ParseTids(tidField).Count;
                    if (heldByPid.ContainsKey(pid)) heldByPid[pid] += count;
                    else heldByPid[pid] = count;
                }
            }
            catch { }
        }
        Console.WriteLine("state    : " + (recorded > 0
            ? recorded + " frozen helper(s) recorded"
            : "nothing recorded"));

        BuildMembers(mySessionId);
        if (Members.Count == 0)
        {
            Console.WriteLine("app      : not running");
            return;
        }

        Member host = SelectHost();
        Console.WriteLine("app      : " + Members.Count + " process(es)" +
                          (host == null ? ", no host candidate" : ", host pid " + host.Pid));

        int frozenThreads = 0;
        foreach (Member member in Members.Values)
        {
            int threads;
            int suspended;
            long workingSet = 0;
            bool known = QueryThreads(member.Pid, out threads, out suspended) == ThreadQuery.Ok;
            try { workingSet = member.Handle.WorkingSet64; }
            catch { }
            if (!known) { threads = -1; suspended = -1; }
            int mine = heldByPid.ContainsKey(member.Pid) ? heldByPid[member.Pid] : 0;
            if (suspended > 0) frozenThreads += suspended;

            Console.WriteLine(string.Format("  pid {0,6} {1,-4} parent {2,-6} threads {3,3} suspended {4,3} held {5,3} ws {6,5} MB{7}",
                member.Pid,
                host != null && member.Pid == host.Pid ? "HOST" : "help",
                member.ParentPid,
                threads,
                suspended,
                mine,
                (int)(workingSet / 1048576),
                member.ThawGaveUp ? "  (gave up - run --resume)" : ""));
        }
        Console.WriteLine("frozen threads total: " + frozenThreads +
                          (frozenThreads > 0 ? " (helpers are suspended)" : " (nothing suspended)"));
        int heldTotal = 0;
        foreach (int count in heldByPid.Values) heldTotal += count;
        Console.WriteLine("held by this watcher: " + heldTotal + " thread(s) in " + heldByPid.Count +
                          " process(es)" + (Leftovers.Count > 0 ? ", " + Leftovers.Count + " pending record(s)" : ""));
    }

    // -------------------------------------------------------------------- main

    private static int Main(string[] args)
    {
        int mySessionId = Process.GetCurrentProcess().SessionId;
        string exeDir = Path.GetDirectoryName(typeof(Program).Assembly.Location);

        suspendAfterSeconds = ParseInt(args, "--suspend-after", 30, 5, 3600);
        pollMilliseconds = ParseInt(args, "--poll", 1500, 250, 30000);

        dataDir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SoundIdIdleWatch");
        logFile = ParseString(args, "--log");
        if (string.IsNullOrEmpty(logFile)) logFile = Path.Combine(dataDir, "watcher.log");
        stateFile = Path.Combine(dataDir, "suspended.txt");
        stopFile = Path.Combine(dataDir, "stop");
        stopFileLegacy = Path.Combine(exeDir, "soundid-idle-watch.stop");
        showFile = Path.Combine(dataDir, "show");
        resumeFile = Path.Combine(dataDir, "resume");

        try { Directory.CreateDirectory(dataDir); }
        catch { }

        bool consoleMode = HasFlag(args, "--status") || HasFlag(args, "--resume") ||
                           HasFlag(args, "--resume-all") || HasFlag(args, "--show") ||
                           HasFlag(args, "--hide");
        if (consoleMode)
        {
            // GUI-subsystem binary: borrow the caller's console so the words appear.
            try { Native.AttachConsole(-1); }
            catch { }
        }

        if (HasFlag(args, "--status")) { PrintStatus(mySessionId); return 0; }
        if (HasFlag(args, "--resume"))
            return DaemonRunning() ? RequestResumeFromDaemon() : ResumeRecorded();
        if (HasFlag(args, "--resume-all")) return ResumeEverything(mySessionId);
        if (HasFlag(args, "--show"))
        {
            // Report a failed thaw instead of pretending the GUI is fully usable.
            int result = DaemonRunning() ? RequestResumeFromDaemon() : ResumeRecorded();
            ShowGui(mySessionId);
            return result;
        }
        if (HasFlag(args, "--hide")) { HideGui(mySessionId); return 0; }

        bool createdNew = false;
        try
        {
            instanceMutex = new Mutex(true, MutexName, out createdNew);
        }
        catch (Exception ex)
        {
            // Failing open here would allow two watchers and stacked suspend counts.
            Log("cannot establish single-instance mutex (" + ex.Message + ") - refusing to run");
            return 1;
        }
        if (!createdNew)
        {
            Log("another watcher is already running - exiting");
            return 0;
        }

        Log("watcher started (suspend after " + suspendAfterSeconds + "s hidden, poll " + pollMilliseconds + "ms)");

        // A stop file left behind by a previous session (or by a crash) must not turn
        // this instance off for the whole logon session: ignore anything older than
        // this process.
        try
        {
            DateTime started = Process.GetCurrentProcess().StartTime;
            foreach (string candidate in new string[] { stopFile, stopFileLegacy })
            {
                if (!File.Exists(candidate)) continue;
                if (File.GetLastWriteTime(candidate) < started)
                {
                    File.Delete(candidate);
                    Log("ignored a stale stop file (" + candidate + ") from before this start");
                }
            }
        }
        catch { }

        RecoverFromState(false);

        try
        {
            while (true)
            {
                if (File.Exists(stopFile) || File.Exists(stopFileLegacy))
                {
                    try { File.Delete(stopFile); } catch { }
                    try { File.Delete(stopFileLegacy); } catch { }
                    Log("stop requested - exiting");
                    break;
                }

                if (File.Exists(resumeFile))
                {
                    try { File.Delete(resumeFile); } catch { }
                    Log("resume requested by another process - thawing helpers");
                    ThawAll("resume requested");
                    Thread.Sleep(pollMilliseconds);
                    continue;
                }

                if (File.Exists(showFile))
                {
                    try { File.Delete(showFile); } catch { }
                    Log("show requested - thawing helpers and showing the GUI");
                    ThawAll("show requested");
                    ShowGui(mySessionId);
                    Thread.Sleep(pollMilliseconds);
                    continue;
                }

                BuildMembers(mySessionId);

                if (Members.Count == 0)
                {
                    if (!appGoneLogged)
                    {
                        Log("app is not running - waiting");
                        appGoneLogged = true;
                    }
                    ReleaseHost("app not running");
                    Thread.Sleep(pollMilliseconds);
                    continue;
                }

                ClassifyWindows();

                // Retry anything that would not thaw, even when no host is adopted: a
                // host loss must not leave frozen helpers with no way back.
                foreach (Member member in new List<Member>(Frozen))
                {
                    if (member.ResumeAttempts > 0 && !member.ThawGaveUp) Thaw(member, "retry");
                }

                // Self-heal: an entry whose threads are no longer suspended (thawed by
                // hand with --resume, or by another tool) must not stay in the list,
                // or the helpers would never be frozen again and the state would lie.
                // Two consecutive readings are required: a single misread must never
                // drop the only record of a genuinely frozen process.
                pollCount++;
                if (Frozen.Count > 0 && pollCount % 10 == 0)
                {
                    bool changed = false;
                    foreach (Member member in new List<Member>(Frozen))
                    {
                        int still = StillSuspended(member.Pid, member.SuspendedTids);
                        if (still != 0)   // suspended, or unreadable: keep the record
                        {
                            member.SuspectThaw = 0;
                            continue;
                        }
                        member.SuspectThaw++;
                        if (member.SuspectThaw < 2) continue;
                        // Close the record through the normal thaw, never by discarding it:
                        // resuming our own thread ids is a no-op when they are already
                        // running, and it guarantees no suspended thread is left with no
                        // record that could resume it.
                        Log("pid " + member.Pid + " is not suspended any more - closing its record");
                        member.SuspectThaw = 0;
                        Thaw(member, "not suspended any more");
                        changed = true;
                    }
                    if (changed) SaveState();
                }

                // Records from a previous run that needed more than one resume are
                // retried here, so the live watcher finishes the recovery rather than
                // leaving it for the next restart.
                if (Frozen.Count == 0 && Leftovers.Count > 0 && pollCount % 20 == 0)
                    RecoverFromState(false);

                // Host loss must thaw immediately, before any adoption attempt: a
                // suspended helper cannot exit, so waiting for an empty group deadlocks.
                if (!HostStillValid())
                {
                    ReleaseHost("host gone or replaced");
                    AdoptHost();
                }

                if (hostId == 0)
                {
                    // A visible window means the app is in use: make sure nothing is
                    // held suspended, and let a previously banned process be hosted
                    // again now that it has a window.
                    foreach (Member member in new List<Member>(Members.Values))
                    {
                        if (BannedHosts.Count > 0 && AnyTopLevelWindow(member.Pid, false))
                        {
                            string banKey = Key(member.Pid, member.StartTicks);
                            if (BannedHosts.Remove(banKey) ||
                                (member.StartTicks != 0 && BannedHosts.Remove(Key(member.Pid, 0))))
                                Log("pid " + member.Pid + " now has a window - hosting allowed again");
                        }
                    }
                    if (Frozen.Count > 0 && SomeMemberOwnsVisibleWindow())
                        ThawAll("a visible window appeared");
                    Thread.Sleep(pollMilliseconds);
                    continue;
                }

                if (!hostWindowKnown)
                {
                    // Do not freeze until the GUI window exists: the app would
                    // otherwise be frozen while still initialising. Existence only —
                    // no class filter, since the class is a CEF detail.
                    if (AnyTopLevelWindow(hostId, false))
                    {
                        hostWindowKnown = true;
                    }
                    else
                    {
                        long waitedMs = Clock.ElapsedMilliseconds - hostAdoptedMs;
                        // Time-based, not poll-based: the poll interval is a flag.
                        if (waitedMs > WindowWaitMs && OtherRootCandidates(hostId) > 0 &&
                            hostStartTicks != 0)
                        {
                            // A real host creates its window within seconds. One that
                            // never does is a mis-adopted helper: reject and re-pick.
                            // The ban expires, and it is never applied to the only
                            // candidate left, so a slow start cannot lose the app.
                            Log("pid " + hostId + " still has no window after " + (waitedMs / 1000) +
                                "s - rejecting it as host for now");
                            BannedHosts[Key(hostId, hostStartTicks)] =
                                Clock.ElapsedMilliseconds + BanLifetimeMs;
                            hostId = 0;
                            hostStartTicks = 0;
                            hostAdoptedMs = 0;
                            hostWindowKnown = false;
                            Thread.Sleep(pollMilliseconds);
                            continue;
                        }

                        if (!noWindowLogged)
                        {
                            Log("waiting for the GUI window of pid " + hostId + " before freezing anything");
                            noWindowLogged = true;
                        }
                        Thread.Sleep(pollMilliseconds);
                        continue;
                    }
                }

                if (AnyWindowVisible(hostId))
                {
                    hiddenSinceMs = -1;
                    unresponsiveStrikes = 0;
                    if (Frozen.Count > 0) ThawAll("GUI visible");
                    Thread.Sleep(pollMilliseconds);
                    continue;
                }

                if (hiddenSinceMs < 0) hiddenSinceMs = Clock.ElapsedMilliseconds;
                long hiddenFor = Clock.ElapsedMilliseconds - hiddenSinceMs;

                if (Frozen.Count > 0)
                {
                    if (HostResponds(hostId)) unresponsiveStrikes = 0;
                    else
                    {
                        unresponsiveStrikes++;
                        Log("host did not answer a window message (" + unresponsiveStrikes + "/2)");
                        if (unresponsiveStrikes >= 2)
                        {
                            ThawAll("host unresponsive");
                            cooldownUntilMs = Clock.ElapsedMilliseconds + 600000;
                            unresponsiveStrikes = 0;
                            Log("freezing paused for 10 minutes");
                            Thread.Sleep(pollMilliseconds);
                            continue;
                        }
                    }

                    // Freeze late arrivals (thaw retries happen every poll, above).
                    foreach (Member member in new List<Member>(Members.Values))
                    {
                        if (CanFreeze(member)) Freeze(member);
                    }
                }
                else if (hiddenFor >= suspendAfterSeconds * 1000L &&
                         Clock.ElapsedMilliseconds >= cooldownUntilMs &&
                         Members.Count > 1)
                {
                    foreach (Member member in new List<Member>(Members.Values))
                    {
                        if (CanFreeze(member)) Freeze(member);
                    }
                    if (Frozen.Count > 0)
                        Log("GUI hidden for " + (hiddenFor / 1000) + "s - froze " + Frozen.Count +
                            " helper process(es) (host pid " + hostId + ")");
                }

                Thread.Sleep(pollMilliseconds);
            }
        }
        finally
        {
            ThawAll("watcher stopping");
            Log("watcher stopped");
            GC.KeepAlive(instanceMutex);
        }

        return 0;
    }
}
