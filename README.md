# SoundID Reference system-wide: crash fix + idle resource reduction

Investigation notes and tools for a deterministic startup crash in SoundID
Reference 5.12.1.8 (system-wide) on Windows 11, plus a small watcher utility
that reduces the app's idle resource use.

Licence: MIT (see `LICENSE`)

---

## 1. The crash ("SoundID Reference has stopped working")

### Evidence

| Item | Value |
|---|---|
| Exception | `0xC0000005` (read of address `0x0`, both params 0) |
| Fault offset | `SoundID Reference.exe+0x10322F` — identical in every dump |
| Dumps | `36dc6ffd…` (15:24), `55871f1d…` (15:42) |
| Time to crash on launch | 7–10 s, deterministic |
| Last log line before crash | `license status true - active license product 81` (after audio-device init) |
| Surrounding log noise | `IMMDevice::Activate(__uuidof(IAudioClient)) failed with 0x88890004` / `0x80070002` storm, `Failed to initialise ASIO device (Yamaha Steinberg USB ASIO) - Device could not be opened.` |

### Root cause

The settings DB `%LOCALAPPDATA%\Sonarworks\SoundID Reference\Systemwide\Systemwide.cfg`
(SQLite) still had the **Yamaha/Steinberg UR22C ASIO device configured as an ASIO
output** (`Devices` row `{CB7F9FFD-A33B-48B2-8BC0-437D94F37142}`, `driverType = 2`).

On every start the app tried to open that ASIO device, the open failed (driver
not usable in its current state), and the device-object handler dereferenced a
null pointer → the fixed-offset AV. It crashed with the UR22C plugged in as well
as unplugged.

A/B evidence:

| Config | Result |
|---|---|
| Original config (ASIO configured) | crashed 3/3 times, ~10 s |
| Same config, that one row switched to `driverType = 0` | ran fine, 4/4 launches |
| Config deleted entirely (app rebuilds a default) | ran fine, 2/2 |

So the crash is bad persisted device state — not the app binary, not the
Windhawk `no-gui` mod, not CEF.

### Fix applied

In `Systemwide.cfg`, one row:

```sql
UPDATE Devices SET value_integer = 0
WHERE dataset_id = '{CB7F9FFD-A33B-48B2-8BC0-437D94F37142}' AND name = 'driverType';
```

All 25 preset datasets, the calibration profiles (e.g. *Audio-Technica ATH-M40x
Average*), MixCheck data and window state were kept — nothing was reset.

Verification: the app has since been launched repeatedly and has run for hours
with zero new crash dumps (previously it never survived 10 s). The app rewrites
`Systemwide.cfg` on start; the edited value persists across launches.

> Do **not** re-select "Yamaha Steinberg USB ASIO" in Preferences until the
> Yamaha/Steinberg USB driver is reinstalled or fixed — that recreates the
> crashing state. WASAPI/APO output (Realtek, UR22C "Music/DAW/Voice" endpoints)
> is fine.

Backups of every config state touched are in this folder
(`Systemwide.cfg*.bak`, `cfg-A-sanitized-asio0-*.cfg`, `fresh-created.cfg`).

---

## 2. Idle resource use

The hidden GUI is CEF/Chromium: browser + GPU + 2 utility + 2 renderer
processes. It renders continuously (VU meters, React timers) even though the
window is hidden, so it burned CPU and memory 24/7.

### Measured with the GUI hidden and the app idle

| Metric | Before | After |
|---|---|---|
| CPU | 14–18 % of one core (≈ 10 CPU-seconds/min) | **≈ 1 % of one core** (0.6 CPU-s/min total) |
| Working set (app + watcher) | ~388 MB | **~131 MB** (app 100 MB + watcher 31 MB) |
| Processes | 6 | 6 (nothing killed) |

How that was measured (GUI hidden, helpers frozen, nothing playing):

* a 120 s sample of the first instance (launched at logon with
  `--hide-systemwide`, never shown) gave 0.03–0.05 CPU-seconds per 30 s window
  (≈ 0.09 % of one core) and a flat 121.4–121.8 MB working set;
* after a relaunch plus a show/hide cycle the same app settles at 0.62 % of one
  core for the browser host and 0.43 % for the watcher, with every helper at 0 %
  and 0 MB resident (working sets trimmed by `EmptyWorkingSet`). The 100 MB is
  the host, which is deliberately never frozen.

Frozen helpers accumulate exactly 0 CPU and 0 resident memory; `audiodg.exe`
(the APO host) keeps its own ~3 % while an audio stream is active, which is the
correction working, not the GUI.

`vuRefreshDelay` alone (50 → 250 ms) made no measurable difference; the win
comes from freezing the Chromium helpers while the GUI is hidden. Suspending was
chosen after measuring the alternatives: `disableGpuProcess=1` (SwiftShader)
17.8 %, hardware ANGLE 16.1 %, `--disable-gpu` 14.6 % — all essentially the same
as baseline.

### Settings changes (kept)

| Key | Old | New | Why |
|---|---|---|---|
| `vuRefreshDelay` | 50 | 250 | fewer UI redraws when the GUI *is* open |
| `disableGpuProcess` | 1 | 1 | unchanged: SwiftShader costs ~45 MB less than hardware GPU |
| everything else | — | unchanged | |

### The watcher

`src/soundid-idle-watch.cs` → `soundid-idle-watch.exe` (~36 KB) is a tiny
GUI-subsystem .NET Framework app that runs at logon.

* finds the host process by **parent/child structure** (the member that parents
  the others and is not itself a child), validated by `(pid, start time)`, never
  promotes a process it has already seen acting as a helper, and rejects a
  candidate that produces no window within 10 minutes;
* freezes **only descendants of that host**, and does it **one thread at a time**
  rather than with process-wide `NtSuspendProcess`, recording the exact thread ids
  it suspended — so a second SoundID instance's host, or any process that owns a
  visible window, is never frozen;
* proves ownership per thread: `NtSuspendThread` reports the suspend count the
  thread already had. A thread the app had suspended itself (the main renderer
  keeps one) is released again immediately and never enters the record, so a thaw
  resumes exactly what this watcher suspended and cannot over-resume an
  app-owned suspend. An earlier "record the suspended count and compare" design
  could do exactly that on a retry, which is why it was replaced;
* trims each frozen helper's working set with `EmptyWorkingSet`;
* waits until the host's GUI window exists before freezing anything, so helpers
  are not frozen while the app is still initialising;
* if no SoundID window has been visible for 30 s, it freezes the helpers;
* if a SoundID window becomes visible (Win+Shift+I via the
  `local@soundid-reference-no-gui` Windhawk mod), it thaws them immediately;
* freezes helpers that appear while the group is already frozen, and repeats the
  thread pass until the process stops producing new threads, so a helper cannot
  spawn its way back to running;
* thaws everything when the host exits, so nothing can linger frozen;
* if the host stops answering window messages for two polls (~9 s at the default
  poll), it thaws the helpers and pauses freezing for 10 minutes;
* rejects a host candidate that produces no top-level window within 10 minutes,
  re-picks, and lifts the rejection if that process later shows a window (the last
  remaining candidate is never rejected, so a slow start cannot lose the app);
* writes down what it suspended (`suspended.txt`, `t2 <pid> <startTicks> <tid,tid,…>`
  per helper), so a hard kill is recoverable — the next start, `--resume`, or the
  live watcher resumes exactly those ids (repeating a resume is a no-op), keeps any
  record it could not resume and retries it in the background, stops automatic
  retries after 8 attempts while still recording it, and refuses to freeze a
  process whose start time it could not read (such a record could not be trusted
  after a crash). A record is only dropped when the process is gone, its start time
  proves the pid was reused, or every recorded id verifiably resumed — never because
  a read failed. The `t2` prefix versions the format: a pre-upgrade record whose
  third field is a small number is an old *suspended-thread count*, so it is resumed
  process-wide once (logged loudly) instead of being misread as a thread id;
* only one process touches threads at a time: `--resume` and `--show` from the CLI
  drop a `resume` file for the running watcher instead of resuming behind its back
  (the watcher holds the live records), and resume from the file directly only when
  no watcher is running;
* ignores a `stop` file that predates its own start, so a stale file cannot keep
  the logon instance off for the whole session;
* enforces a single instance (the mutex is held for the process lifetime).

The host process — which owns the audio engine and device handling — is **never**
frozen, and nor is any process that owns a visible top-level window.

Deployed build (2026-12-14): `soundid-idle-watch.exe` SHA256
`5AB12F3EFAC79E5A61D6C7A8A64F1A47BD660BC9BA693D79E3EF158C169510FC`, bit-identical
to `dist/soundid-idle-watch.exe` in this folder.

SoundID's system-wide correction is a **per-endpoint APO**: it registers child APO
instances under `HKLM\SOFTWARE\Sonarworks\APO\ChildAPOs\{endpoint-guid}` (one per
device it is enabled on), and audio processing unit effects run inside
`audiodg.exe`. That is why correction survives while the Chromium helpers are
frozen.

Verified by WASAPI loopback capture, playing the same 440 Hz + 660 Hz tone into
two UR22C endpoints (the tone generator emits both partials at equal level, so an
unprocessed capture reads 1.000):

| Capture | Endpoint | 660/440 | Meaning |
|---|---|---|---|
| `evidence/loopback-daw.raw` | UR22C **DAW** (no Sonarworks APO) | **1.000** | raw tone, no processing |
| `evidence/loopback-music.raw` | UR22C **Music**, helpers frozen | **0.841** | correction applied |
| `evidence/loopback-music-shown.raw` | UR22C **Music**, GUI shown | **0.841** | identical correction |

Same source, same correction whether the UI processes are frozen or running —
the frozen processes are not in the audio path.

#### Why the status output can be trusted

Thread state is read through a fresh `Process.GetProcessById(pid)` + `Refresh()`
(.NET caches `Process.Threads` on the object, so a long-lived handle reports the
state from the first access), and the query is tri-state (`Gone` / `Unknown` /
`Ok`): "could not read" is never treated as "thawed".

Thawing does not depend on that read at all. It resumes the recorded thread ids
and drops each id as soon as the resume succeeds, so repeating a thaw is
harmless and an id that no longer exists is simply gone. Verified by hand-
suspending one helper thread before the freeze (`NtSuspendThread` from
PowerShell), then hiding the window: the watcher recorded 32 of that process's
33 threads, logged `1 thread(s) were already suspended - left them alone`, and
after `--resume`, `show`, `stop` and a full freeze/thaw cycle the hand-suspended
thread was still suspended exactly once — resumed only when it was released by
hand.

If the record and reality ever disagree (something resumed the helpers behind the
watcher's back), the daemon notices on two consecutive checks, closes the record
through the normal thaw path — so nothing is left suspended without a record —
and freezes again.

Exercised end to end (host pid 17128, 5 helpers, 105–107 threads total):

| Step | Result |
|---|---|
| hide for 30 s | 5 helpers frozen, 105–107 threads held, 0 % CPU, 0 MB resident |
| a helper thread suspended by hand before the freeze | excluded from the record ("1 thread(s) were already suspended - left them alone") and still suspended exactly once after `resume`, `show`, `stop` and a hard-kill recovery |
| `show` | each helper "thawed"; the app's own thread alone stays suspended; state file deleted |
| `hide` again | frozen again within 30 s |
| `--resume` while hidden | asks the running watcher (message file), which thaws the helpers and re-freezes on the next poll |
| `taskkill /F` the watcher while frozen | helpers stay suspended (expected) |
| start the watcher | "leftovers recorded by a previous run (5 entries) - thawing them", all 5 thawed, state file deleted |
| record with a pre-upgrade `pid ticks count` line | read as a count: one process-wide resume, logged "legacy record … resumed process-wide", never misread as a thread id |
| record with an unparseable third field | "unreadable thread list - keeping it recorded", file kept, exit code 1 |
| record whose pid is gone | "gone - dropped", state file deleted |
| launch the app fresh under the watcher | host adopted within 1 s, frozen after 30 s hidden, zero crash dumps |

#### Installing

1. Build (`powershell -ExecutionPolicy Bypass -File .\src\build.ps1`) or use
   `dist\soundid-idle-watch.exe` as shipped.
2. Put `soundid-idle-watch.exe` and `soundid-idle-watch-control.ps1` in the same
   folder (the control script also finds the exe in `..\dist`, so it works straight
   from a checkout).
3. `.\soundid-idle-watch-control.ps1 start`
4. Autostart at logon, if you want it:
   `reg add HKCU\Software\Microsoft\Windows\CurrentVersion\Run /v SoundIDIdleWatch /t REG_SZ /d "\"<folder>\soundid-idle-watch.exe\""`
5. To remove: `.\soundid-idle-watch-control.ps1 stop`, then delete the Run value.

Nothing is installed system-wide; the watcher runs as the current user, and the only
persistent state is under `%LOCALAPPDATA%\SoundIdIdleWatch`.

#### Operating it

```powershell
cd <repo>
.\control\soundid-idle-watch-control.ps1 status      # what the watcher sees
.\control\soundid-idle-watch-control.ps1 show        # thaw helpers + show and focus the GUI
.\control\soundid-idle-watch-control.ps1 hide
.\control\soundid-idle-watch-control.ps1 resume      # thaw now: asks the running watcher, else resumes from the record
.\control\soundid-idle-watch-control.ps1 resume-all  # emergency: process-wide resume of every SoundID process
.\control\soundid-idle-watch-control.ps1 stop        # graceful stop (thaws first)
.\control\soundid-idle-watch-control.ps1 restart
.\control\soundid-idle-watch-control.ps1 log         # last 40 log lines
```

The exe itself takes the same operations as flags: `--status`, `--show`,
`--hide`, `--resume` (from the record), `--resume-all` (process-wide), plus
`--suspend-after <sec>`, `--poll <ms>` and `--log <path>`. It is a
GUI-subsystem binary, so run it through the control script (or redirect its
output) to see the text.

`resume-all` is the only path that decrements every thread, including one the app
suspended itself, so it is not used anywhere automatically — `--resume` reads the
record (or asks the running watcher to thaw) instead, which is why the normal
recovery paths cannot over-resume.

`show`/`resume` are the guaranteed way back if the Win+Shift+I hotkey ever fails
while the helpers are frozen — nothing depends on the hotkey alone.

#### Files

| Path | What |
|---|---|
| `%LOCALAPPDATA%\SoundIdIdleWatch\watcher.log` | activity log, rotates to `.log.1` at 200 KB |
| `%LOCALAPPDATA%\SoundIdIdleWatch\suspended.txt` | crash-recovery record: `t2 <pid> <startTicks> <tid,tid,…>` per frozen helper |
| `%LOCALAPPDATA%\SoundIdIdleWatch\stop` | create this file to stop the watcher cleanly (a file older than the running watcher is deleted at startup) |
| `%LOCALAPPDATA%\SoundIdIdleWatch\resume` | create this file to ask the running watcher to thaw its helpers (what `--resume` does when a watcher is running) |
| `%LOCALAPPDATA%\SoundIdIdleWatch\show` | create this file to thaw helpers and show the GUI |
| `…\Scripts\soundid\soundid-idle-watch.stop` | legacy stop-file location, still honoured (next to the exe) |
| `HKCU\…\CurrentVersion\Run\SoundIDIdleWatch` | autostart entry (`"…\soundid-idle-watch.exe"`) |

---

## 3. Rollback

| Change | Undo |
|---|---|
| Watcher | `.\control\soundid-idle-watch-control.ps1 stop` — it thaws the helpers before exiting, and if the watcher is already dead but `suspended.txt` still lists helpers, `stop` runs `--resume` for them before reporting. Then remove the `SoundIDIdleWatch` Run value. |
| ASIO downgrade | `UPDATE Devices SET value_integer = 2 WHERE dataset_id = '{CB7F9FFD-A33B-48B2-8BC0-437D94F37142}' AND name = 'driverType';` with the app closed (this brings the crash back) |
| `vuRefreshDelay` | `UPDATE Settings SET value_integer = 50 WHERE name = 'vuRefreshDelay';` |
| Whole config | stop the app, copy one of the `Systemwide.cfg*.bak` files over `Systemwide.cfg` (delete `-wal`/`-shm` first) |

Two hazards worth knowing:

* **Never run two watchers at once.** The `Local\…` mutex blocks a second copy of
  the exe (it logs "another watcher is already running - exiting"); it does *not*
  block the retired PowerShell daemon (which used a `Global\` mutex), so that one
  was removed from autostart and its scripts deleted. Since the upgrade to
  per-thread records a stray extra resume is a no-op rather than a stacked suspend,
  but the mutex is what keeps the bookkeeping honest.
* `stop` waits up to 45 s for the daemon to thaw and exit before offering `-Force`.
* After a thaw the working sets have to fault back in, so the GUI can be slow for
  a second or two the first time it is shown.

---

## 4. Still open

* The loopback captures prove the DSP is applied while the helpers are frozen, but
  an actual listening test (music, correction on, GUI hidden) is still the last
  word — the loopback was a synthetic two-partial tone.
* Win+Shift+I is proven registered by the mod (`RegisterHotKey` returns 1409 for
  other processes); the show/hide round trip was exercised through
  `ShowWindow`/`--show`, not with a physical key press.
* Sonarworks support ticket could include the two dumps and the ASIO-open
  failure: the app should not crash on an unavailable ASIO device.
* The hidden-UI render cost is an app defect; only the vendor can remove it
  properly.

---

## 5. Repository layout

| Path | What |
|---|---|
| `README.md`, `LICENSE` | this analysis; MIT |
| `src/soundid-idle-watch.cs` | the watcher: one C# file, no dependencies beyond .NET Framework 4.x |
| `src/build.ps1` | compiles it with the in-box compiler into `dist/soundid-idle-watch.exe` |
| `dist/soundid-idle-watch.exe` | the binary actually deployed here (SHA256 above) |
| `control/soundid-idle-watch-control.ps1` | operator front-end (`status`, `show`, `hide`, `resume`, `resume-all`, `stop`, `start`, `restart`, `log`); put it next to the exe, or call it by path |
| `tools/…` | the measurement, window, SQLite and dump helpers used for the investigation (below) |
| `evidence/…` | the WASAPI captures quoted above and the scripts that produced and analysed them |
| `private/…` | **not published**: crash-time screenshots, the HKCU Run dump and the settings backups taken from this machine are kept in a private copy of the tree only |

A rebuild is functionally identical but not byte-identical to `dist/`: the in-box C#
compiler embeds a timestamp, so the SHA256 changes with every build.

### tools/

| File | Purpose |
|---|---|
| `analyze-cfg.py`, `validate-presets.py`, `inspect-preset.py` | SQLite settings inspection (devices, presets, integrity) |
| `walk-dump.py`, `parse-dump.ps1` | minidump exception/module/stack parser |
| `measure-soundid.ps1`, `steady.ps1`, `trial.ps1` | launch + sample working set / CPU / handles |
| `suspend-test.ps1` | suspend/resume experiment on the CEF children |
| `probe.ps1`, `visibility.ps1`, `print-window.ps1`, `focus-gui.ps1`, `show-gui.ps1`, `show-external.ps1` | window state and screenshots |
| `audio-test.ps1`, `makewav.py` | `audiodg` load probe during playback |
| `install-cfg.ps1`, `set-setting.ps1`, `set-setting.py` | replace or patch `Systemwide.cfg` safely |
| `close-soundid.ps1` | enumerate windows / post `WM_CLOSE` |

### evidence/

| File | Purpose |
|---|---|
| `wasapi-tone.ps1`, `wasapi-capture.ps1`, `analyze-raw.ps1` | play a tone into a chosen endpoint, loopback-capture it, Goertzel ratio analysis |
| `loopback-*.raw` | the captures quoted above (2.7 MB each, stereo float32 @ 44.1 kHz); `daw` = endpoint without the APO, `music` = endpoint with it |
