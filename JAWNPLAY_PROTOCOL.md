# JawnPlay remote protocol: P1 wire contract

(Plus P1.5, "Show it on the TV": the `present` command and the bridge's bring-to-front, marked **(P1.5)** below. Plus P2, "Pick something to watch": the library and episode commands, the snapshot's `lib_rev`, the phone's library screens, the browser remote's JawnPlay tab and the JawnPlay-aware Media panel, all in §7 and marked **(P2)**.)

This is the contract shared by three pieces of code:

- **JawnPlay**: `torrentdeck/remote_api.py` and friends, the *API*.
- **JawnRemote server**: `server/jawnplay_bridge.py`, the *bridge*.
- **JawnRemote app**: `app/lib/services/jawnplay.dart` and `jawnplay_screen.dart`, the *phone*.

Design background: [JAWNPLAY_INTEGRATION.md](JAWNPLAY_INTEGRATION.md). If an implementation has to deviate, change this file and say so.

All JSON is UTF-8, one object per line, terminated by `\n`. Unknown fields are ignored everywhere, and new fields may be added within `api: 1`.

---

## 1. Discovery sidecar (written by JawnPlay, read by the bridge)

**Path:** `%LOCALAPPDATA%\jawnplay\jawnplay\remote.json`. This is the same directory as `config.toml`: in JawnPlay, `user_config_path("jawnplay","jawnplay")`; in the bridge, `os.environ["LOCALAPPDATA"] + r"\jawnplay\jawnplay\remote.json"`. JawnPlay writes it atomically with `atomic_io`. Treat the file as private: it holds the token.

```jsonc
{
  "api": 1,
  "state": "starting",        // "starting" | "ready" | "stopped"
  "phase": "waiting_qbit",    // only meaningful while state=="starting":
                              //   "launching" | "waiting_qbit" | "needs_user"
                              //   (as implemented, also "unavailable" in a "stopped" record: see Lifecycle)
  "port": 0,                  // >0 only when state=="ready"
  "token": "",                // non-empty only when state=="ready" (secrets.token_urlsafe(24), new each launch)
  "pid": 12345,               // JawnPlay's own process id
  "image": "C:\\gd\\JawnPlay\\JawnPlay.exe",   // QueryFullProcessImageNameW(own pid); "" if unavailable.
                              //   NOT sys.executable (a venv python.exe is a redirector).
  "exe": "C:\\gd\\JawnPlay\\JawnPlay.exe",     // what to launch: sys.executable when frozen, "" when run from source
  "ver": "0.5.2",             // torrentdeck.__version__
  "updated": 1763049600.12    // time.time() of this write
}
```

**Lifecycle (JawnPlay):**

| When | Write |
|---|---|
| At the top of `main._run`, just **before** `guard.listen(...)` (the lock is already ours; as implemented after e2e testing: the sidecar must exist before the pipe does, see §3 `old`) | `state:"starting", phase:"launching"` |
| On entering `_verify_waiting_for_qbit` (the self-clearing "Waiting for qBittorrent…" wait) | `phase:"waiting_qbit"` |
| Just before any modal that needs the user: `_prompt_for_config`, the `QMessageBox.critical` calls in `_ensure_connected` / `_recover_unreadable_config`, plus (as implemented) the "Config error" box in `_load_initial_config` and the "Settings reset" `QMessageBox.warning` in `_recover_unreadable_config` | `phase:"needs_user"` |
| (As implemented) After a needs_user dialog is answered (Settings accepted, the "Settings reset" warning dismissed), and again just before MainWindow is built (after the qBittorrent connect check) | `phase:"launching"` |
| `RemoteApi.start()` succeeds (after `window.show()`). As implemented, start() fails, closing its port, if the `ready` write fails. | `state:"ready"`, port, token |
| (As implemented) Phone control can't start (`RemoteApi.start()` fails: no loopback port, or the `ready` write failed; or `start_remote_api` raises) | `state:"stopped"`, `phase:"unavailable"`, port 0, token "", exe and ver as usual. Written only over this pid's own `starting` record. JawnPlay runs on without phone control. |
| `RemoteApi.stop()` (closeEvent / aboutToQuit; idempotent), and in `main()` before `guard.release()` | `state:"stopped"`, port 0, token "", **exe and ver kept**. (As implemented after e2e testing: `stop()` writes this **before** closing its port. The write is fsync'd and takes several ms; the other way round, the bridge reads `ready` meanwhile and connects to a closed loopback port, which Windows retries for ~2 s.) |

A write of `stopped` happens **only if the sidecar's current `pid` is our own pid**, so an outgoing instance can't clobber a relaunched successor. Phase writes happen only while `state` is `starting` (and, as implemented, only while `pid` is ours too). `phase` is `""` in `ready` and `stopped` records, except `"unavailable"` in the `stopped` record written when phone control can't start. (As implemented, the later `stopped` write on exit leaves that record alone: it only replaces a record that isn't `stopped` already.)

## 2. Bridge ↔ API (loopback, one request per connection)

- The API listens on `127.0.0.1` (`QHostAddress.LocalHost`) on an OS-assigned port. Only a single JSON line is read per connection.
- **Request** (bridge → API): the phone's frame with `t`, `id` and `lane` removed, plus `token` and `exp`.
  ```json
  {"token":"…","exp":1763049723.4,"cmd":"seek_to","ms":754000}
  ```
  `exp` = bridge `time.time() + 1.0`. The bridge's socket timeout (connect + read) is **1.5 s** (bulk lane: 5 s, `exp` + 4.0). Of that, the connect gets at most 0.5 s. (As implemented after review: a loopback connect to a listening JawnPlay completes in under 1 ms even while its GUI thread is frozen, but one to a closed port or a full backlog is refused only after Windows' ~2 s of SYN retries. A failed connect never delivered the request, so giving up early can't double-fire. The bridge then works out the status afresh, as in §3 `ready`.)
- **Reply** (API → bridge): one line, then the API closes the connection.
  ```jsonc
  {"ok":true,"state":{…}}                         // normal
  {"ok":true,"queued":true,"op":7,"state":{…}}    // deferred command accepted; outcome later in state.last_op
  {"ok":false,"err":"<code>","msg":"<human text>"} // error, may also carry "state"
  ```
  **(P1.5)** An immediate command may add reply fields of its own (`present`: `hwnd`, `pid`). They never replace `ok`, `err`, `msg`, `state`, `queued` or `op`, and an error reply carries none of them.
- **API processing order per connection.** The first line must arrive within 5 s, and the line cap is 64 KB.
  1. Parse JSON. If it isn't a JSON object, close **without replying** (this defeats CSRF and cross-protocol pokes).
  2. `token = req.pop("token")` before anything can log the request. Check it with `hmac.compare_digest`; mismatch → `auth`. **Never log the token or the raw line.**
  3. `time.time() > exp` (or `exp` missing or not a number) → `expired`. The command is not executed.
  4. Main window hidden or closing → `closing`.
  5. Unknown `cmd` → `unknown_cmd`.
  6. Modal policy (§4) → `dialog`.
  7. Argument validation → `bad_args`.
  8. Execute the command:
     - **Immediate** commands run inline and the reply carries the post-command `state`.
     - **Deferred** commands: write the `queued` reply, `flush()` it, disconnect, and *then* run the command via `QTimer.singleShot(0, <owner QObject>, fn)`. The deferred function re-checks that the API is still started and the window isn't closing, and records `last_op`. (As implemented, it also re-checks the modal policy and closes any open popup menu first; a refusal at that point is a `last_op` with `ok:false`.) A deferred command's "nothing to do" check (`nothing` for `next`/`prev`/`upnext_play`/`play_continue`) runs inline *before* queueing, so that refusal is still an immediate reply and uses no `op` number.
     **Ordering (P1.5):** a deferred command runs before any request that arrives after its `queued` reply. So a `present` (or a `state` poll) sent once `next`/`prev`/`upnext_play`/`play_continue` has been accepted sees its effect: the new episode loaded, or its stream preparing. Covered by JawnPlay's `DeferredCommandTests.test_a_request_after_a_queued_command_sees_its_effect` and `PresentTests.test_end_to_end_after_a_queued_next`, and by e2e scenario 26.
  9. Any exception → `{"ok":false,"err":"error","msg":"…"}` (logged without the token).

  Which error replies carry `state`: `auth`, `expired` and `closing` don't (an unauthenticated or late caller learns nothing); `unknown_cmd`, `dialog`, `bad_args` and command refusals (`not_ready`, `not_downloaded`, `nothing`) do.

### API error codes

`auth`, `expired`, `closing`, `unknown_cmd` (as implemented, msg = "Update JawnPlay on the PC to use that."; only a phone newer than the JawnPlay sends one. **(P1.5)** A JawnPlay without `present`, 0.5.3 and earlier, answers it `unknown_cmd` with state. `api` stays 1, so the phone detects `present` support from that reply, never by comparing `ver`), `bad_args`, `dialog` (msg = dialog window title), `not_ready` (no media loaded, or duration unknown for `seek_to`), `not_downloaded` (msg = e.g. "Only ready up to 31:20"), `nothing` (no continue target / no next or previous episode), `error`. **(P2)** `not_found`: a well-formed library id (`c_…` / `e_…`) that isn't in JawnPlay's library any more, or a library page asked for by a `rev` JawnPlay no longer holds (§7.2, §7.4). It carries `state`, like the other refusals.

## 3. Phone ↔ bridge (existing 8770 TCP after hello/PIN; same frames over the browser WebSocket)

- **Capability:** both welcome messages gain `"caps":{"jp":1}`. If the welcome has no `caps.jp`, the phone treats the server as too old.
- **Phone → server:** `{"t":"jp","cmd":"<cmd>","id":<int, optional>,"lane":"bulk"(optional), …args}`.
- **Server → phone:** `{…reply, "t":"jp", "cmd":<cmd>, "id":<id if given>}`. The routing keys are applied **after** the reply fields, so the reply can't override them.
- The server **never blocks the read loop**: `jp` frames go to a per-connection `JpWorker`, and `dispatch` returns `None`.

### JpWorker semantics

- **Control lane:** a FIFO with maxsize 8 and one daemon thread per connection.
  - Full queue → immediate `busy` reply.
  - A queued item older than **2.5 s** when dequeued → `expired` reply, not forwarded.
  - **Coalescing:** when a `vol_set` or `seek_to` is submitted while an unstarted item with the same `cmd` is queued, the queued one is replaced. The replaced frame gets `{"ok":false,"err":"superseded"}`. The new frame is queued at the back, not in the old one's slot, so it still runs after everything the phone sent before it.
- **Bulk lane** (`lane:"bulk"`): a separate FIFO with maxsize 32, expiry 10 s and socket timeout 5 s. Unused in P1, but present. Each reply is capped at 1 MB (see Bridge details).
- **On connection close:** drain both queues and drop the items unanswered. Then stop the threads. The worker must not raise if the socket is already closed: check the handler's closed flag, and catch `OSError` and `ValueError`.

### Bridge status codes

These are synthesized by the bridge before or instead of forwarding, in this order:

1. **Read the sidecar.**
   - (As implemented) Checked first: a `stopped` sidecar whose `phase` is exactly `"unavailable"`, whose `pid` is alive (`GetExitCodeProcess == STILL_ACTIVE`) and whose `image` matches (the same check as below, skipped when `image` is "") → **`unavailable`**, msg "Phone control isn't working in JawnPlay. Restart JawnPlay on the PC." JawnPlay runs on without phone control (§1). This check comes before the pipe and process checks, so JawnPlay's own pipe and its own JawnPlay.exe process never make it read as `old`. The exit-time `stopped` write leaves the record alone (§1), so it reads `unavailable` until that process has exited. Once its pid is no longer `STILL_ACTIVE` (including while a closing or killed one is still being torn down), it is a plain `stopped` record and the rules below apply: `not_running` / `not_installed` while its process is torn down, and `old` only if another JawnPlay's pipe or a long-running stray turns up. A JawnPlay that starts, makes its pipe and gives up on phone control between the sidecar read and the pipe listing first reads as `old`; the re-read-on-`old` rule below then turns that into `unavailable`.
   - It's missing or unreadable, or `state == "stopped"` (other than the `unavailable` case above), or `pid` is not alive (`GetExitCodeProcess == STILL_ACTIVE`), or `image` doesn't match the pid's real image (`normcase(realpath)` comparison, skipped when sidecar `image` is ""):
     - If the exact JawnPlay pipe exists → **`old`** (a pre-API JawnPlay is running). As implemented after e2e testing, **not** while the pipe is still the sidecar's own JawnPlay on its way out: its `pid` still exists (alive, or killed but not yet torn down: `WaitForSingleObject(h, 0) == WAIT_TIMEOUT`; the exit code is set a few ms before the handles, the pipe among them, close) and its image matches (or can't be read mid-exit). That covers a closing JawnPlay (sidecar `stopped`, pipe released last) and a crash. Also, the sidecar is read before the pipes are listed, so a JawnPlay starting in between would look `old`: when the answer is `old`, the bridge reads the sidecar once more and, if it changed, goes by the new one. This is airtight only because JawnPlay writes `starting` before it creates the pipe (§1).
     - Else, as implemented after review, if the sidecar's own JawnPlay isn't on its way out (as above), the bridge looks for a live process in its own logon session whose image (`normcase(realpath)`) is one of the usable exe-resolution candidates below (any of them, not just the first hit), other than the sidecar's `pid`. Such a process is a JawnPlay from before 0.5.0, which has no sidecar, no pipe and no single-instance guard. If the oldest one started ≥ 30 s ago → **`old`**. If it is younger → **`starting`** with msg `launching`, because a current JawnPlay looks the same until `_run` writes its sidecar. The bridge finds these with a Toolhelp32 process snapshot and never opens a connection to the process. The re-read-on-`old` rule above applies to this case too.
     - Else if a JawnPlay exe is resolvable → **`not_running`**.
     - Else → **`not_installed`**.
   - Pipe name: `"JawnPlay.Desktop-" + sha1(str(lock_path).lower().encode("utf-8")).hexdigest()[:16]`, where `lock_path = %LOCALAPPDATA%\jawnplay\jawnplay\jawnplay.lock`. Check its existence by listing `'\\\\.\\pipe\\'` with `os.listdir`. Never connect to it: any connection raises JawnPlay's window.
2. **`state == "starting"`** and the pid is alive:
   - `phase == "needs_user"`, or the sidecar `updated` is more than 75 s old → **`attention`**.
   - Otherwise → **`starting`** (msg = phase).
3. **`state == "ready"`:** forward. A connect, timeout or read failure → **`busy`**. EOF or bad JSON → **`not_running`**. An `auth` reply → re-read the sidecar once and retry once. If it still fails → `not_running`. (As implemented after e2e testing: on a connect, timeout or read failure the bridge works the status out afresh, and replies `busy` only if it is still `ready`; otherwise it replies with that status. A JawnPlay that closed or was killed while the request waited gives `not_running`, not `busy`.)

**Exe resolution** (for `launch` and to tell `not_running` from `not_installed`), first hit wins:

1. sidecar `exe`
2. `HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\{A4E2C3E1-7B6A-4F9E-9D34-1B3F5E8A2C70}_is1` → `InstallLocation`
3. the same key under HKLM (both registry views)
4. `%LOCALAPPDATA%\Programs\JawnPlay\JawnPlay.exe`

The candidate must exist and its basename must be `JawnPlay.exe` (case-insensitive).

**Server-local commands** (never forwarded):

- `launch` → start the resolved exe. If JawnRemote is elevated (`shell32.IsUserAnAdmin()`), start it unelevated via `explorer.exe "<exe>"`. Reply `{"ok":true}` or `{"ok":false,"err":"not_installed"}`, or `{"ok":false,"err":"error","msg":…}` if the exe was found but couldn't be started. As implemented after review: `launch` first works out the status. If it is `starting`, reply `{"ok":true}` and start nothing (JawnPlay is on its way). If it is `old`, reply `{"ok":false,"err":"old","msg":…}` and start nothing (a pre-0.5.0 JawnPlay has no single-instance guard, so each launch opened another copy on the same profile). If it is `unavailable`, reply `{"ok":false,"err":"unavailable","msg":…}` and start nothing, as for `old` (running the exe would only bring that JawnPlay to the front, and the phone would wait for a startup that never comes). Otherwise, as above.
  As implemented after review, the start runs on its own thread, and `launch` waits up to 1 s for the outcome. A start that fails in that time → `{"ok":false,"err":"error",…}`; otherwise `{"ok":true}`. This is because ShellExecute can wait on Windows itself: an exe carrying Mark-of-the-Web (e.g. from a portable zip extracted with Explorer) gets the "Open File – Security Warning" or SmartScreen prompt, and the call returns only once someone at the PC answers it. Replying after 1 s keeps the control lane answering polls. While one start is still waiting, a further `launch` from any connection starts nothing and replies `{"ok":true}`, so prompts don't stack. The shell open is tried once, with no PATH retry, so a cancelled prompt isn't shown again. A start cancelled after the reply isn't reported; the phone goes back to [Open JawnPlay] when its 10 s grace runs out.
- `status` → `{"ok":true,"status":"ready|starting|attention|unavailable|old|not_running|not_installed","msg":…,"ver":…}` without contacting JawnPlay. `msg` is the phase for `starting`/`attention`, "" for `ready`, else human text; `ver` is the sidecar's (kept while stopped), else "".

**Bridge follow-up: `present` (P1.5).** `present` is forwarded like any command, on its lane. JawnPlay un-minimizes its window and names it (`hwnd`, §4), but it usually can't take the foreground itself from the background, so the bridge does that part:

- When JawnPlay's reply is exactly `ok:true` and carries a usable `hwnd` (an int, not a bool, 0 < hwnd < 2⁶⁴), the bridge checks that the window belongs to the sidecar's `pid` (`GetWindowThreadProcessId`; that pid has just passed the alive + image check, and the reply's own `pid` is never trusted). It never brings another process's window forward. It then runs `winfocus.bring_to_front_async(hwnd, pid, timeout=1.0)` (`server/winfocus.py`) on a short-lived daemon thread, one at a time across all connections.
- The phone's reply is JawnPlay's reply (`hwnd`, `pid` and `state` kept) plus `"front": true|false`. With `front:false` it also carries `"front_why"`:
  - `refused`: Windows said no. It has flashed JawnPlay's taskbar button, so clicking that helps.
  - `locked`: the lock screen, a UAC prompt or the screen saver has the PC's input. Nothing can be seen or clicked until it's gone.
  - `gone`: no JawnPlay window to show. It's closing or hidden, or the hwnd JawnPlay named isn't a window of the sidecar's pid (nothing is done to it).
  - `error`: an unexpected failure on the server.

  `front_why` is never sent with `front:true` or when `front` is absent. A phone treats a missing or unknown `front_why` like `refused`.
- `front` is **absent** when the switch didn't settle within 1 s (the thread starts no further rung after that and may still finish), or while another switch is still running. An absent `front` means "no information", not false.
- Every other reply passes through unchanged and no window is touched: refusals (`dialog`, `bad_args`, `closing`, `not_ready`, `unknown_cmd` from a JawnPlay without `present`, …), the bridge's own codes (`busy`, `not_running`, …), and `ok:true` without a usable `hwnd`. A server without this follow-up (P1) forwards `present` and never adds `front`.
- A `present` can hold its lane for up to the API timeout (1.5 s) plus 1.0 s. No new bridge error codes and no caps change: the welcome still says `caps.jp` only, so a phone can't tell a P1 server (no `front`, ever) from a timed-out switch.
- Server log line (no token): `jp present: in front (input, 9 ms; input)`, i.e. the outcome, then `how`, the time and the rungs tried.

The **ladder** (`winfocus.bring_to_front`, from the P1.5 spike: 118 trials on Windows 11, the foreground lock emulated with `LockSetForegroundWindow`):

1. `ShowWindowAsync(SW_RESTORE)` only if `IsIconic` (never on a non-minimized maximized window, which it would shrink), then up to 150 ms for it to land. A minimized fullscreen window comes back fullscreen. JawnPlay has normally un-minimized itself already, so this is a safety net.
2. Already in front: `GetForegroundWindow()` is the hwnd or a popup it owns (`GA_ROOTOWNER`, e.g. a dialog), and the hwnd isn't iconic → done (`already`).
3. `SendInput` one zero-length relative mouse move (`MOUSEEVENTF_MOVE`, dx = dy = 0), then `SetForegroundWindow`, verified for up to 150 ms, then a raise. The process that sent the last input may set the foreground. Spike: 11/11 under the lock, 5–13 ms, no cursor motion, no key, no flash.
4. Plain `SetForegroundWindow`, verified. It works while the lock is open (Windows' idle timeout reached, or `ForegroundLockTimeout` = 0). It also covers input that Windows dropped (UIPI: an elevated app in front).
5. `AttachThreadInput(own thread, foreground thread)` around `SetForegroundWindow` alone, detached in a `finally` block, then a raise after a verified success. Skipped when there's no foreground window, when `IsHungAppWindow`, or when the foreground window doesn't answer `WM_NULL` within 100 ms (`SendMessageTimeout`, `SMTO_ABORTIFHUNG`): while that app is busy, attaching would block (1.87 s measured).
6. Alt + F24 tap: opt-in and off. The bridge never uses it (it never beat rung 3 and hands a real key to the user's app).

Otherwise the result is `failed` (→ `refused`; so is `late`, out of time before the next rung), or `locked` when, asked only once every rung has failed, the session's lock flag (`WTSSessionInfoEx`) is set or the input desktop isn't `Default`. Success is only ever judged by `GetForegroundWindow()`, never by `SetForegroundWindow`'s return value. A hidden (not `WS_VISIBLE`) window is never shown from outside (→ `gone`). The server never waits on JawnPlay's GUI thread, which is often busy right after a `present`: the restore and the raise are posted to it (`ShowWindowAsync`; `SetWindowPos(HWND_TOP)` with `SWP_ASYNCWINDOWPOS | SWP_NOACTIVATE`), because a plain cross-thread `ShowWindow`/`SetWindowPos` waits until that thread pumps messages (606 ms against a 600 ms busy thread, measured).

Bridge error codes (in addition to the API codes): `busy`, `expired`, `superseded`, `not_running`, `not_installed`, `old`, `starting`, `attention`, `unavailable`.

Bridge details:

- A sidecar whose `state` is unknown, or a `ready` one without a valid port and token, counts as unreadable. A `starting` sidecar without a numeric `updated` counts as stale (`attention`).
- If the phone's frame has no `id`, any `id` in JawnPlay's reply is dropped too.
- A forwarded request over 64 KB → `bad_args` without contacting JawnPlay (the API would close on it). A reply line over 1 MB → `error`. (As implemented after review: a reply is written under the connection's write lock, which the read loop also takes for its own replies such as `pong`, so a multi-MB reply over weak Wi-Fi would stall mouse input for seconds. A state snapshot is ~1 KB; a base64 w342 poster is tens of KB. A bigger bulk payload first needs a non-blocking per-connection writer in the server, i.e. a server release.)

## 4. Commands (API, P1 and P1.5)

| cmd | args | kind | Allowed while a modal is open | Notes |
|---|---|---|---|---|
| `state` | – | immediate | ✓ | |
| `play` | – | immediate | ✓ | idempotent; `PlayerPane.play()` (public `_start_playback`, clears the sleep latch). `not_ready` if no media. |
| `pause` | – | immediate | ✓ | idempotent `pause_playback()` |
| `toggle` | – | immediate | ✓ | parity only; the phone never sends it |
| `seek_by` | `ms`: int | immediate | ✓ | `seek_relative` |
| `seek_to` | `ms`: int ≥ 0 | immediate | ✓ | new `seek_to_ms`: end-snap like seek_relative, streaming refusal → `not_downloaded`; `not_ready` when length ≤ 0. (as implemented) The length is the last one libvlc gave for the file, so a stream waiting for the download still takes `seek_to`. On a file that has ended, `seek_to` / `seek_by` replay it from the target, as start_over does from 0:00, except that an Up next the user cancelled stays cancelled (a seek is not a rewatch, and a seek before the end keeps the cancel too), so the replay still stops at its end. Home (start_over) and Watch again (`play` on an ended file) do re-arm the card. While a stream is being prepared (`preparing:true`), the ended file is the outgoing episode under the Preparing overlay, and a seek leaves it ended: the reply is ok and nothing moves, as before P1. A target at the end itself (the 500 ms snap) leaves it ended. |
| `vol_by` | `d`: int | immediate | ✓ | `nudge_volume` (toasts) |
| `vol_set` | `v`: int 0..150, `quiet`: bool (default false) | immediate | ✓ | new `set_volume(v, toast=not quiet)` |
| `mute` | `on`: bool (optional; absent = toggle) | immediate | ✓ | |
| `cycle_sub`, `cycle_audio` | – | immediate | ✓ | |
| `skip_intro` | – | immediate | ✓ | `nothing` if the Skip button isn't showing |
| `upnext_cancel` | – | immediate | ✓ | |
| `cancel_stream` | – | immediate | ✓ | `nothing` if not cancellable. The stream is cancelled before the reply. Releasing a queue-jump force-start (a qBittorrent call) runs just after the reply, so the reply never waits on qBittorrent. |
| `fullscreen` | `on`: bool (optional; absent = toggle) | immediate | ✗ | |
| `next`, `prev` | – | **deferred** | ✗ | `nothing` (immediate) when there is no active series or no further episode. `not_downloaded` (immediate; msg = the PC's toast, e.g. "Episode still downloading: 40%" or "Season 2 · S02E01 still downloading: 40%") when that episode is neither on disk nor streamable. The same check runs again when the queued command does; a refusal then is a failed `last_op`. |
| `upnext_play` | – | **deferred** | ✗ | `nothing` if the Up-next card isn't visible |
| `play_continue` | – | **deferred** | ✗ | `nothing` if there is no continue target |
| `present` | `fs`: bool (optional; absent or null = false) | immediate | ✓ (brings the dialog forward; never fullscreen) | **(P1.5)** Un-minimizes JawnPlay's window by clearing only the Minimized bit, so a maximized or fullscreen window comes back as it was (never `showNormal`). Then raises and activates it, and the modal dialog over it if one is open. `fs:true`: enters fullscreen at once when media is loaded and no stream is preparing. While a stream is preparing (`preparing:true`), it instead arms a one-shot "fullscreen when that stream starts playing", so the outgoing file under "Preparing stream…" never goes fullscreen (see below). With nothing loaded and nothing preparing, `fs` does nothing. `fs:false` or absent leaves fullscreen, and any pending one-shot, as they are. Reply: `{"ok":true,"hwnd":<int>,"pid":<int>,"state":{…}}` (§2). Not a transport command: no `wake()` (entering fullscreen shows the controls anyway). |

**`present` details (P1.5):**

- **`hwnd`** is the native top-level window to bring forward: (a) a Qt modal dialog on screen → that dialog's window; (b) a native dialog such as the Windows file picker, which Qt represents with an off-screen stand-in that is never reported → `GetLastActivePopup(main hwnd)`, if that is a visible, enabled window of JawnPlay's own pid; (c) otherwise the main window. When `hwnd` is a dialog it isn't iconic, and JawnPlay has already un-minimized its owner before replying. **`pid`** is JawnPlay's own process id, the same as the sidecar's `pid`. The bridge relies on exactly this shape; any other (e.g. no `hwnd`) gets no follow-up (§3).
- **Modal policy:** `present` is allowed while a modal dialog is open. It then raises the window and reports the dialog's hwnd, but never goes fullscreen and never arms the one-shot. Its reply is ok, not `dialog`; `state.modal` carries the title as usual.
- **The fullscreen one-shot** (`fs:true` while a stream prepares): when that stream's playback starts, JawnPlay goes fullscreen only if at that moment no modal dialog is open, the window isn't minimized, and JawnPlay's main window is still the active (foreground) window. Otherwise the one-shot is dropped, not re-armed, so a later return to JawnPlay doesn't trigger it. Preparing can take minutes, and `showFullScreen()` would take the keyboard and put the always-on-top controls over whatever the person at the PC switched to. It is also cleared when the stream is cancelled, aborts or is replaced (a new stream, a direct play), when its file is deleted, or when anyone picks fullscreen on or off meanwhile (F, F11, the menu or the player's button, Esc in fullscreen, the phone's `fullscreen`, a download-ready notification click).
- **Why the bridge does the foreground:** JawnPlay's own `activateWindow()` is usually refused by Windows across processes while the foreground lock is active (spike: 0/7). It then only flashes the taskbar button, and Qt can't tell that it failed. With the lock open (e.g. `ForegroundLockTimeout` = 0, as on the dev PC) it can win by itself, so the bridge may find the window already in front (`already`). Measured on the dev PC with a real window: lock open → JawnPlay in front 7–28 ms after the phone's send, bridge `already`; foreground lock emulated → bridge `input` in 1–2 ms.
- Ordering: see §2 step 8. A `present` sent after a deferred command's `queued` reply runs after that command.

**(P2)** `library`, `episodes`, `play_item`, `play_ep` and `start_over` are in §7.3.

Transport commands (play, pause, toggle, seek_*, vol_*, mute, cycle_*, skip_intro) also call `FullscreenController.wake()`, so the TV overlay shows. (As implemented, not while a modal dialog is open: the always-on-top bar would cover it.)

Argument rules (as implemented): integers are bounded, and out of range is `bad_args`: `seek_by.ms` within ±(2³¹−1), `seek_to.ms` 0..2³¹−1, `vol_by.d` −150..150, `vol_set.v` 0..150. A whole-number float (`754000.0`) counts as an integer; a bool never does. A `null` optional argument is the same as an absent one (`mute`/`fullscreen` toggle).

## 5. State snapshot (`state` object in every API reply)

The API caches the snapshot for 250 ms, but rebuilds it right after any command (the `state` poll itself doesn't count: it changes nothing, so polls share the cache).

(Seen in e2e testing.) libvlc applies `muted` asynchronously, like pause and seek: it reads back the new value ~1–4 ms after the call. So the `state` in a `mute` reply usually still shows the old `muted`, and `st`/`pos` can lag `play`/`pause`/`seek_*` the same way. The phone's optimistic hold (§6) covers this; the next poll agrees.

```jsonc
{
  "api": 1, "ver": "0.5.2",
  "st": "playing",          // "idle" (no media) | "playing" | "paused" | "ended"
  "title": "Severance",     // "" when idle
  "ep": "S02E05 · Trojan's Horse",   // episode label or year or ""; same names as the fullscreen pause card
  "pos": 754000, "dur": 2950000,     // ms; 0 when unknown
  "rate": 1.0,
  "vol": 80,                // 0..150
  "muted": false,
  "fs": false,              // fullscreen active
  "streaming": false,       // playing a still-downloading file
  "preparing": false,       // stream-prepare overlay is up (cancel_stream applies)
  "buffering": false,       // the loaded stream's own Buffering… / Waiting for download… overlay is up
                            //   (not the cancellable Preparing one, which is "preparing")
  "prev": true, "next": true,  // previous/next episode exists in the active series
  "intro": false,           // Skip intro button visible
  "upnext": null,           // or {"label":"S02E06 · Attila","left_ms":8200}. Counts down in MEDIA time
                            //   (freezes while paused, scales with rate)
  "modal": null,            // or the active modal dialog's window title
  "cont": null,             // or "Continue · Severance S02E05 · 12:34" (continue target label), else null
  "last_op": null,          // or {"op":7,"cmd":"next","ok":true,"msg":""}; the latest deferred outcome.
                            //   A failure adds "err": the code an immediate refusal would carry, with that
                            //   refusal's msg, e.g. {"op":7,"cmd":"next","ok":false,"err":"dialog","msg":"Settings"}.
                            //   "err" is absent when ok.
  "lib_rev": "9f2c4e7a10b3d685"  // (P2) the library's content revision, §7.7. Absent before P2.
                                 //   As implemented: "0000000000000000" until the first library
                                 //   build after a launch has landed (§7.7).
}
```

(As implemented) `last_op.err` is `dialog` (msg = the dialog's window title, bare, as for an immediate `dialog` refusal), `closing`, the command's own refusal code (`nothing`, `not_ready`, `not_downloaded`, …), or `error`. Its `msg` is what that immediate refusal's would be. Integration note: the two halves first disagreed here. JawnPlay's review fix sent the `dialog` msg as a whole sentence ("JawnPlay has a dialog open on the PC: Settings") while the phone wraps the bare title in that same sentence, which would have doubled it. JawnPlay now sends the bare title, matching §2's `dialog` (msg = dialog window title).

(As implemented) While a still-downloading file is parked for a reload (an under-run's cooldown, a demuxer hole skip, waiting for the download), `st` is `"paused"`, never `"ended"`. JawnPlay resumes by itself, and `play` retries at once, as on the PC. `pos` is JawnPlay's own position (the reload target during a reload, else the stream position while a file streams, else libvlc's clock), never the 0:00 or downloaded-tail readings libvlc gives around a stall. `dur` is the last length libvlc gave for the file when it has none right now (stopped while waiting).

`buffering` is true while JawnPlay is stalled on a still-downloading file (rebuffer cooldown or reload, or waiting for the download). `st` is then `"playing"` or `"paused"`, never `"ended"`, and `pos` is the resume point, not libvlc's clock.

`prev`/`next` must be computed **without side effects**: no `_resolve_active_parent` (it writes context and logs). Use `_up_next_target()`'s rule for next, and a read-only `locate_episode` lookup for prev. (As implemented: `_up_next_target()` itself goes through `_resolve_active_parent`, so the snapshot uses the read-only `_peek_active_parent()` that `_resolve_active_parent` is now built on, plus `_next_episode_after()`, the rule `_up_next_target()` now shares.)

(P1.5) The phone now reads `ver` too. Its only use is to retry `present` after JawnPlay is updated under the same link (§6). No contract change: `ver` was always in the snapshot.

`cont` is the library's Continue-bar text without its ▶ glyph, e.g. `"Continue: Severance — S02E05 at 12:34"` or `"Up next: Severance — S02E06"`. It's reported whatever the PC's bar is doing (a detail page open, or the bar's × dismissed); `play_continue` plays exactly that offer.

## 6. Phone behaviour (P1 and P1.5)

**(P2)** The library and episode screens, the Media panel's routing to JawnPlay and the browser remote's JawnPlay tab are in §7.9–§7.11. The P1.5 automatic `present` also follows `play_item`, `play_ep` and `start_over` (§7.9).

- **Polling:** send `state` with an incrementing `id`, **one poll in flight**. Send the next poll about 1 s after the reply, or after a **4.5 s** timeout. Ignore replies whose `id` isn't the current one. Poll only while the JawnPlay screen is visible and the link is up.
- **Optimistic UI:** after `play`/`pause`/`seek_*`/`vol_*`/`mute`, show the expected value immediately. Ignore conflicting polled values for up to 1.5 s or until a poll agrees. While a `vol_*` or `seek_to` send is still in flight or queued, a polled value that agrees doesn't end its hold: that snapshot predates the latest send. A refused command's hold is dropped (the position goes back to the last snapshot), and the `state` the refusal carries (§2) is applied at once. (As implemented) The same goes for `play`/`pause` and `mute`: their hold ends only on a snapshot from the reply to that command or to a later request, and only if it agrees or its 1.5 s has passed. Ids increase, and replies carrying state come back in order on one first-in-first-out lane, so a snapshot from the reply to a request sent before the latest such command (a lower `id`) was taken before that command ran, and never ends its hold, agreeing or not, even after 1.5 s. The command's own reply and any later poll can end it as usual, so a reply that never comes is settled by the next poll. A refusal drops the play/pause or mute hold only if it answers the command that set it. An earlier one's refusal leaves the hold alone (each command states its value outright), and its `busy`/`expired` snackbar is skipped, because a newer command is already on its way.
- **Latest-value-wins:** keep one `vol_*` and one `seek_to` in flight. While one is in flight, accumulate rocker or hold-repeat deltas (or keep the latest slider value) and send them when the reply arrives. Slider drags send `vol_set quiet:true`, then a final `quiet:false`. Seek is sent only on slider release.
- Never send `toggle`; choose `play` or `pause` from the current `st`.
- On `ended`, the play button reads "Watch again" and sends `play`.
- **Buffering** (as implemented): while `buffering` is true, the position and the Up-next countdown don't move locally, and the header reads BUFFERING whatever `st` is: `"playing"`, or `"paused"` for a stream parked for a reload or waiting for the download (§5). The exception is `"ended"`, which reads ENDED with Watch again. A parked stream's Play button retries at once, as on the PC. The phone never offers Watch again for a rebuffering stream, because JawnPlay never reports `"ended"` then. A stream the user paused while JawnPlay's Buffering… overlay is up also reads BUFFERING, since that is what `buffering` says. (A review note proposed a buffering spinner over the transport; the app shows the header and the frozen position instead.)
- **Preparing over an ended file:** while `preparing` is true and `st` is `"ended"`, what has ended is the outgoing episode under the PC's "Preparing stream…". JawnPlay leaves a seek there as a no-op (ok, §4), and `play` would replay the outgoing file unseen under the overlay, as Space and Home do on the PC. So the phone shows the Preparing card with Cancel and disables Watch again, ±10 s and the seek bar for the outgoing file (prev/next follow the snapshot as usual). They come back once `preparing` clears. Preparing over a file that is still playing or paused leaves its controls alone.
- **Failed `last_op`** (a queued command of this phone's that didn't run): `err == "dialog"` → snackbar "JawnPlay has a dialog open on the PC: <msg>" (msg is the bare title). The banner itself follows `state.modal`, which the same snapshot carries while the dialog is still open. Other codes are shown like an immediate refusal of that code. With no `err` (a JawnPlay from before it), the msg is shown. (A review note said to show a `dialog` msg as is; JawnPlay now sends the bare title instead, see §5.)
- **Showing it on the TV (P1.5).** The phone sends `{"t":"jp","cmd":"present","fs":true|false,"id":<int>}`, always with `fs` explicit. It reads `ok`, the optional `state` (applied like any reply's), `front`, `front_why` and `err`; it ignores `hwnd` and `pid`.
  - **When.** After the phone starts new media (`next`, `prev`, `upnext_play`, `play_continue`, or `play` on an `ended` file, i.e. Watch again), it sends `present` with `fs:true`. After a `play` that resumes paused media it sends `fs:false`. `pause` and everything else send none, and a refused command sends none. Never unless the status is `ready`, the link is up and the server has `caps.jp`; nothing carries over a link drop.
  - **Timing.** `present` goes only once the command it follows has gone through. For an immediate command (`play`) that is its ok reply. For a deferred one, the `queued` reply is not enough: the command runs on JawnPlay's GUI thread next and can hold it past a `present`'s 1 s expiry, and it may still fail. So the phone sends a `state` poll right away. That poll is handled after the command (§2 step 8), so its snapshot carries the command's outcome. The phone sends `present` when a snapshot's `last_op` shows that op ok, or shows a later op (ours ran, but its outcome was replaced). It sends none when `last_op` is that op with `ok:false`; the usual failed-`last_op` snackbar shows instead. Several commands of ours that have all run produce one `present`, fullscreen if any of them asked for it. If the screen is hidden (polling stopped) while a `present` is still waiting, it is sent at once, as is one for a `queued` reply that arrives while hidden: JawnPlay runs it after the command anyway. Waiting presents are dropped on a link change, on any status other than `ready` (a restarted JawnPlay numbers its ops afresh), and on `unknown_cmd`.
  - **Setting.** These automatic presents follow the app setting "Bring JawnPlay to the front when playing from the phone" (Settings screen, default on, read each time). The JawnPlay screen's **Show on TV** chip sends `present` with `fs:false` whatever that setting says. The chip is there whenever JawnPlay answers (`ready`): in the player view's chip row, and in the idle view ("Nothing playing", including while a stream prepares from idle). It is hidden once this JawnPlay has answered `unknown_cmd` to `present`.
  - **Retry.** An automatic `present` answered `expired` or `busy` never ran (JawnPlay's GUI thread was tied up past `exp`, or the bridge stopped waiting at 1.5 s after `exp` had passed). The phone sends it once more, quietly. A second `expired`/`busy` is dropped without a snackbar.
  - **`front`.** Only `front:false` says anything; `front:true` and an absent `front` (a P1 server, a switch that took over 1 s, or one already running) are silent. With `front:false`, by `front_why`: `refused`, missing or unknown → snackbar "Couldn't bring JawnPlay to the front. Click it on the PC's taskbar."; `locked` → "The PC is locked. Unlock it to see JawnPlay."; `gone` or `error` → nothing (the next poll shows JawnPlay's state). For automatic presents these show at most once a minute, the two hints sharing that minute. For Show on TV they show every time, which also restarts the minute. If the bring-to-front fails, a fullscreen still pending for a stream that is preparing happens only if someone clicks JawnPlay on the taskbar before playback starts (§4); otherwise playback starts windowed, and the Fullscreen chip still works.
  - **`unknown_cmd`** (a JawnPlay from before P1.5): silent for an automatic `present`, and it stops further presents. Show on TV says "Update JawnPlay on the PC to use that." and the chip is hidden. Presents resume on a new link (a new welcome/session), or when a snapshot's `ver` changes (JawnPlay updated under the same link). Other errors on an automatic `present` are silent, except that bridge status codes still update the status. Show on TV's errors use the usual table.
  - Not done (decided for P1.5, single-user setup): a `caps.front` welcome flag that would let the phone tell a P1 server, which never brings JawnPlay forward, from a switch that merely timed out; and any "someone is using the PC" guard before taking the foreground.
- **Error and status mapping:**

| Condition | Screen |
|---|---|
| no `caps.jp` | "Update JawnRemote on your PC" |
| `not_installed` | "Get JawnPlay" card; the button calls the existing `launch` with `https://jawnston.com/jawnplay/` (opens the page on the PC) |
| `not_running` | **[Open JawnPlay]** → `launch`. As implemented, a `launch` refused with `error`, `busy` or `expired` returns to [Open JawnPlay] with a snackbar, not "Starting JawnPlay…" |
| `old` | "Update JawnPlay to use phone control" |
| `starting` | spinner + "Starting JawnPlay…" |
| `attention` | "JawnPlay needs you on the PC" |
| `busy` | keep the last state + a subtle spinner; "PC is busy" after 3 consecutive. (As implemented, a `state` poll answered with any other `err` that isn't a status in this table or `dialog`, e.g. `expired` or `closing`, or not answered within 4.5 s, counts the same.) |
| `dialog` | banner "JawnPlay has a dialog open on the PC: <title>" |
| `nothing`, `not_ready`, `not_downloaded`, `bad_args`, `error` | snackbar with `msg` |
| `unknown_cmd` | snackbar "Update JawnPlay on the PC to use that." (the API's msg is not shown). For `present`, see Showing it on the TV: automatic presents stay silent, and the Show on TV chip is hidden. |
| `unavailable` | Card "Phone control isn't working in JawnPlay" / "Restart JawnPlay on the PC.", with no [Open JawnPlay]: JawnPlay is already open, so `launch` would only raise its window, and the bridge refuses it with `unavailable` and starts nothing (§3). Not counted as `busy`. Polling carries on, so the card clears by itself once JawnPlay restarts (`starting`, then `ready`). A `launch` reply with `unavailable` replaces "Starting JawnPlay…" at once, with no snackbar. The bridge's msg is not shown. The volume rocker stays on the PC's volume (it drives JawnPlay only while `ready`). |

## 7. P2: library and episodes (P2)

Everything in this section is **(P2)**. It lets the phone and the browser remote browse JawnPlay's library and a show's episodes, start any of them, and lets the Media panel's transport buttons (⏯, ⏮/⏭) drive JawnPlay while it plays. It adds five API commands, one snapshot field and one error code. The bridge doesn't change (§7.8).

**Status: implemented** in all three pieces and covered end to end (e2e scenarios 27–36, §7.12). Where the code settled something this section left open, or differs from it, the text says "As implemented". The one real deviation is `lib_rev`'s timing (§7.7: the snapshot never builds, so `lib_rev` trails a change by about one poll and reads NO_REV right after a launch). The two product decisions left open by the P2 review are **decided and implemented**: §7.7 option (b), the playing file's own saved position stays out of the library while it plays, so position saves no longer change `lib_rev`; and §7.9 option (C), the Media panel routes transport only, and its volume and mute are always the PC's media keys.

### 7.1 Model (P2)

- **Items.** The library list the phone and browser see is JawnPlay's library, one entry per *item*:
  - **A show** is every season card of one show taken together. A card joins a show when it is TV with a parsed season and a non-empty normalized title: exactly the cards `watchables._merge_tv_series` considers. Seasons stay separate cards on the PC (its Seasons menu links them), but on a phone five look-alike rows would only be noise, so they become one item with its seasons inside.
  - Any other card is an item of its own: a film or any single file (`kind:"movie"`), or a series card without a parsed season, such as a non-TV pack or a TV release named without one (`kind:"show"`, one unlabeled season).
- **Shows group** by `"show:" + watchables._normalize_title(display_title)`. When a title's cards carry two or more *different* known years (a remake), the group splits by year: `"show:<norm>:<year>"` for each year, plus `"show:<norm>:"` for that title's cards with no year. Otherwise year-less cards join the one group. Within a show, cards are in `sibling_seasons` order: season, then newest first.
- **Episodes** are the cards' `WatchableEpisode`s, in each card's own order (the PC's episode rows).
- No disk path, file name, torrent hash or raw torrent name ever leaves JawnPlay. Items and episodes are named by opaque ids (§7.2). Titles and labels are the cleaned names the PC shows.

### 7.2 Ids (P2)

- **Format.** An item id is `c_` plus 16 lowercase hex digits (`^c_[0-9a-f]{16}$`). An episode id is `e_` plus 16 (`^e_[0-9a-f]{16}$`). Clients treat ids as opaque and compare them only for equality. JawnPlay answers a malformed id with `bad_args`.
- **Derivation.** `hmac.new(salt, tag + b"\0" + key.encode("utf-8", "surrogatepass"), hashlib.sha256).hexdigest()[:16]`:
  - item: tag `b"c"`. The key is the show's group key (§7.1) for a show, else the card's `Watchable.key` (`torrent:<hash>`, `file:<path>`, `folder:<path>`).
  - episode: tag `b"e"`. The key is `os.path.normcase(os.path.normpath(episode.path))`.
- **Salt.** 32 random bytes (`secrets.token_bytes(32)`), made the first time it's needed and stored as 64 hex digits under the key `remote/id_salt` in JawnPlay's own `state.ini` (`QSettings(paths.state_path(), IniFormat)`, as `MainWindow._settings()`). It is read once per launch. It is never logged, never written to the sidecar and never sent in a reply. If it can't be read or saved, JawnPlay uses a random salt for this launch only: ids then change on the next launch, which clients recover from through `not_found`. (As implemented: a salt that can't be saved costs only a log warning, which never contains the salt; the e2e harness checks that no log or child output carries it.)
- **Not reversible.** Without the salt, an id says nothing about the title, path or hash it came from, and two installs give the same title different ids.
- **Stable.** An id stays the same across rebuilds and across JawnPlay restarts for as long as its key and the salt do. That covers the common churn:
  - A lone episode torrent that merges into a season card (`torrent:X` becomes `series:…`) keeps its show's id, because shows are keyed by title.
  - An episode keeps its id when it moves between cards (a merge, or an earlier episode shifting the indexes), because it is keyed by path.
  - An id does change when a file is moved or renamed, when a loose library file is claimed by a newly added torrent (`file:` becomes `torrent:`), and when a remake splits a title by year.
- **Resolution.** JawnPlay resolves an id against its library as it is at request time, not against the build the client fetched. A well-formed id that matches nothing gets `{"ok":false,"err":"not_found","msg":"That's no longer in JawnPlay's library.","state":{…}}`. Two keys hashing to the same id (64 bits, so in practice never) resolve to the first item in library order.

### 7.3 Commands (P2)

| cmd | args | kind | lane | Allowed while a modal is open | Notes |
|---|---|---|---|---|---|
| `library` | `since`: rev (optional); `offset`: int ≥ 0 (optional, default 0); `rev`: rev (required when `offset` > 0) | immediate, query | **bulk** | ✓ | The item list, paged (§7.4). |
| `episodes` | `k`: item id; `since`: rev (optional) | immediate, query | **bulk** | ✓ | One item's seasons and episodes (§7.5). A movie item answers too, with its one file as an unlabeled season. |
| `play_item` | `k`: item id | **deferred** | control | ✗ | Play the item's target (§7.6): what the PC card's main action does. |
| `play_ep` | `k`: episode id | **deferred** | control | ✗ | Play that episode as a click on its row on the PC does (§7.6). |
| `start_over` | `k`: item or episode id | **deferred** | control | ✗ | That item's target, or that episode, from 0:00 (§7.6). |

- **Argument rules.** A `rev` (`since`, `rev`) is 16 lowercase hex digits. Ids match §7.2. Anything else, or a string where an int belongs (and the reverse), is `bad_args`. `offset` runs 0..2³¹−1. `rev` is ignored when `offset` is 0, and an `offset` > 0 without `rev` is `bad_args`. `null` means absent, as in §4. (`remote_api.Arg` only knows int and bool in P1. It gains a `str` kind with a full-match pattern; see §7.12.)
- **Reads are queries.** `library` and `episodes` change nothing. They don't invalidate the cached snapshot, don't log, and answer while a modal dialog is open. Their reply carries `state` like every ok reply. (As implemented: a play logs only `Phone control: play_ep queued (op N)`, never the id.)
- **Plays are deferred like `next`/`prev`.** All three load media and may call qBittorrent (a stream start). They are refused with `dialog` while a modal is open, at the request (immediate) and again when they run (a failed `last_op`). Their check runs inline before queueing, so these refusals are immediate replies that use no `op` number:
  1. The id resolves, else `not_found`.
  2. There is something to play, and it can play: on disk (`is_ready`), or `StreamCoordinator.can_stream(ep)`. This is the playability rule `_remote_check_episode` uses. Otherwise `not_downloaded`, with the PC's own words (§7.6).
  
  The check runs again when the queued command does. A refusal then is a failed `last_op` with that code and msg. An ok `last_op` means the play started: the file is loading, or its stream is preparing (`preparing:true`), as for `next`.

  (As implemented: the episodes reply's `stream` flag and these checks use `StreamCoordinator.can_stream` (a stream client exists and the episode is a live torrent file). The item's target itself is the PC's `card_play_target`, which asks only `is_streamable`, so with no stream client, which never happens in practice, a stream target fails its check as `not_downloaded`. In practice every torrent episode is streamable, so `not_downloaded` from these three needs a torrent episode and no stream client; e2e scenario 33 sets that up.)
- **Lanes.** `library` and `episodes` go on the bulk lane (`"lane":"bulk"`): their replies run to hundreds of KB, and on the control lane they would hold up transport commands and polls. The plays go on the control lane, which keeps them in order with the polls and the `present` that follow them (§2 step 8, ordering).

### 7.4 `library` reply (P2)

```jsonc
// The first page (no `since`, or a `since` that is out of date)
{"ok":true,"rev":"9f2c4e7a10b3d685","total":214,"offset":0,"next_offset":null,
 "sort":"Recently added",
 "items":[
   {"k":"c_3fa94c1e0b7d2a55","kind":"show","title":"Severance (2022)",
    "sub":"2 seasons · Resume S02E04","st":"ready","eps":19,"watched":12,"prog":true,
    "play":"Resume S02E04","over":"Start S02E04 over","now":true},   // S02E04 is playing: no timecode (§7.7)
   {"k":"c_81d0a6f4c2e93b17","kind":"show","title":"Curb Your Enthusiasm (2000)",
    "sub":"Season 12 · Stream S12E03","st":"downloading","dl":43,"eps":10,"watched":2,"prog":true,
    "play":"▶ Stream S12E03 (still downloading)","pin":true},
   {"k":"c_0b6e2f9a7d1c4e58","kind":"movie","title":"Tampopo (1985)",
    "sub":"1.4 GiB · Resume 1:02:03","st":"ready","eps":1,"watched":0,"prog":true,
    "play":"Resume at 1:02:03","over":"Start over"}],
 "state":{…}}

// `since` equals the current rev: nothing to send
{"ok":true,"rev":"9f2c4e7a10b3d685","same":true,"total":214,"state":{…}}

// A later page: {"cmd":"library","offset":1480,"rev":"9f2c4e7a10b3d685"}
{"ok":true,"rev":"9f2c4e7a10b3d685","total":2104,"offset":1480,"next_offset":null,"sort":"Recently added","items":[…],"state":{…}}
```

**Top-level fields.**

| field | type | meaning |
|---|---|---|
| `rev` | string | This build's revision. It equals the snapshot's `lib_rev` (§7.7) at the moment of the build. |
| `same` | true | Only in the `since` short form, which has no `items`, `offset`, `next_offset` or `sort`. |
| `total` | int | The number of items in the whole list, over all pages. |
| `offset` | int | The index of this page's first item. |
| `next_offset` | int or null | The next page's `offset`, or `null` on the last page. Always present (`null`, not absent). |
| `sort` | string | How the PC library is sorted right now, as its Sort button names it (`SORT_LABELS`): "Recently added", "Title (A–Z)", "Rating", "Recently watched" or "Size". For display only. |
| `items` | array | This page's items, in library order. |

**Order.** Items are in JawnPlay's own library order: `sort_watchables(cards, pane.sort_order(), <the pane's metadata>, positions, pinned=<the pane's pinned keys>, watched)` over **all** cards, ignoring the PC's Show filter and its search box. That is the grid's order with the "All" filter and pins on top. A show takes the place of its first card in that order. Its other season cards don't appear on their own.

**Paging.**
- JawnPlay ends a page before the item that would take the page's `items` past **262,144 bytes**, measured as JawnPlay encodes them (compact, ASCII-escaped). Every page has at least one item. (As implemented: the budget is `len(encode(items))`, the whole array with its brackets and commas. A page stops before the item that would push it past 262,144 bytes.)
- Pages of one `rev` are contiguous slices of one build: they never overlap or skip. JawnPlay keeps the current build and the one before it.
- A later page asked for by a `rev` JawnPlay no longer holds → `not_found` (msg "The library changed. Fetching it again."). The client then starts over from offset 0, without `since`.
- (As implemented) An `offset` at or past `total`, with a `rev` JawnPlay holds, is `bad_args` ("offset is past the end").
- `since` is looked at only on the first page (`offset` 0).

**Item fields.** Absent optional fields mean false or none. They are left out to save bytes, never sent as `null`.

| field | type | meaning |
|---|---|---|
| `k` | string | The item id (§7.2). |
| `kind` | `"show"` / `"movie"` | `"show"` for a show and for any series card (`Watchable.is_series`); `"movie"` for everything else. These are the PC's Shows/Movies filters. |
| `title` | string | `format_title`, e.g. "Severance (2022)" (the year rides in the title, as on the PC). For a show, the title of its card with the most complete metadata: the same ranking `_synthesize_merged_series` uses for its `ref` (title, then year known, then season known, then newest). |
| `sub` | string | The second line, possibly "" (wording below). |
| `st` | string | `status_key`: `"ready"`, `"downloading"`, `"stalled"`, `"queued"`, `"checking"`, `"paused"` or `"error"`. For a show, its cards' highest state by `_MERGED_STATE_PRIORITY` (error > downloading > paused > ready). A downloading show's activity is `_merged_activity`'s, so its key may be `stalled`, `queued` or `checking`. |
| `dl` | int 0..100 | Present iff `st` isn't `"ready"`. Download progress, truncated as `percent_text` does, so it never reads 100 early. For a show, it is size-weighted over its cards that aren't ready (a finished season doesn't dilute the one arriving). (As implemented: with exactly one card not ready, it is that card's own truncated percent; with several, size-weighted over them.) |
| `eps` | int ≥ 1 | The number of episodes (`episode_counts().total`, summed over a show's cards); 1 for a film. It counts episodes still to come. |
| `watched` | int | How many of them are marked watched (`episode_counts().watched`). `watched == eps` means all watched. |
| `prog` | true | The item counts as "In progress" by the PC's filter rule (`show_filter_keeps(…, SHOW_IN_PROGRESS)`), applied to the item as a whole. That means at least one episode watched or a resume point (`resume_episode` ≥ 0 on any of its cards), and not all watched. So a show whose Season 1 is finished and whose Season 2 is untouched is in progress, although neither season card is on the PC. |
| `play` | string | Present iff the item has a target (§7.6). It is what `play_item` does, in the PC card menu's words (`_card_play_text`): "Play S02E05", "Resume S02E04 at 12:34", "▶ Stream S01E01 (still downloading)", "▶ Stream now (jumps the queue)", "Watch again S01E01", "Play", "Resume at 1:02:03", "Watch again". (As implemented, §7.7 option (b)) While the target is the file that is playing or paused, a resume has no timecode: "Resume S02E04", or "Resume" for a film. |
| `over` | string | Present iff `start_over` would do something `play_item` doesn't: the target has a resume point and is neither a stream nor a rewatch (the card menu's "Start over" rule). "Start S02E04 over" or "Start over". |
| `pin` | true | Pinned on the PC ("Pin to top"); for a show, any of its cards. |
| `now` | true | One of its episodes is what JawnPlay's playback names (`MainWindow._currently_playing_path`) while the player has media. |

**`sub` wording.**
- **Show:** `"<seasons> · <next>"`, either part omitted when empty (and the ` · ` with it).
  - `<seasons>`: the distinct season numbers ≥ 1 the show's cards cover, by `season_span`, so an S01–S03 pack counts 3. Two or more → "3 seasons". One → "Season 2". Only season 0 → "Specials". A series card without a parsed season → "12 episodes" / "1 episode".
  - `<next>`, from the target (§7.6): a rewatch → "✓ All watched"; a stream → "Stream S03E01"; a resume point → "Resume S02E04"; otherwise "S02E05 next". No target → omitted. `<ref>` is `episode_ref` ("S01E03", or "Ep 3" without a season marker). This part carries no timecode, so it doesn't change with every position save.
  - Examples: "3 seasons · S02E04 next", "Season 1 · Resume S01E06", "12 episodes · ✓ All watched".
  - (As implemented, the PC's own wording carried through) `episode_ref` names a season-0 file "Ep N" (season 0 is falsy there), so specials read "Specials · Ep 1 next".
- **Movie:** the PC list card's info without its transfer stats. That is `fmt_size(size)`, then " · ✓ Watched" when watched, or else " · Resume 1:02:03" (`resume_point`, `fmt_time_ms`) when the file is ready and has a resume point. (As implemented, following the PC list card: Resume is shown only when the card's state is `ready`. And, §7.7 option (b): not while the film is the file that is playing or paused, which reads just "1.4 GiB".) Examples: "1.4 GiB", "2.3 GiB · Resume 1:02:03". There is no runtime: the year is already in `title`, and JawnPlay has no runtime it can trust (TMDB search records carry `runtime` 0, which is why `detail_header` leaves it out).

### 7.5 `episodes` reply (P2)

```jsonc
{"ok":true,"k":"c_3fa94c1e0b7d2a55","rev":"1b7e0c9d44a2f310","kind":"show",
 "title":"Severance (2022)","sub":"2 seasons · Resume S02E04",
 "play":{"k":"e_5d1c09ab37f2e684","text":"Resume S02E04","over":"Start S02E04 over"},   // or null
 "seasons":[
   {"label":"Season 1","st":"ready","eps":[
      {"k":"e_77a0c3e91b5d2f40","ref":"S01E01","label":"S01E01 · Good News About Hell","ready":true,"watched":true},
      …]},
   {"label":"Season 2","st":"downloading","dl":43,"eps":[
      {"k":"e_9e41b7d02ca85f13","ref":"S02E03","label":"S02E03 · Who Is Alive?","ready":true,"watched":true},
      {"k":"e_5d1c09ab37f2e684","ref":"S02E04","label":"S02E04 · Woe's Hollow","ready":true,"now":true},   // playing: no `resume` (§7.7)
      {"k":"e_c03f6a18e29d7b45","ref":"S02E05","label":"S02E05 · Trojan's Horse","ready":false,"dl":40,"stream":true},
      {"k":"e_2a8d5f71b06c9e34","ref":"S02E06","label":"S02E06","ready":false,"dl":0}]}],
 "state":{…}}

{"ok":true,"k":"c_3fa94c1e0b7d2a55","rev":"1b7e0c9d44a2f310","same":true,"state":{…}}   // since == rev
```

**Top-level fields.**
- `k`, `kind`, `title` and `sub` are the item's, as in the library list.
- `rev` is a content revision of this reply alone. It is made like `lib_rev` (§7.7) but isn't equal to it, and it changes iff this reply's content does.
- `play` is the target (§7.6) as `{"k":<episode id>,"text":<the item's play>,"over":<the item's over, when present>}`, or `null` when there's none. `play.k` lets the screen mark and scroll to the episode the button names.
- `seasons` is one entry per card, in the order of §7.1, each with these fields:
  - `label`: `season_label(card)` ("Season 1", "Seasons 1–3", "Specials"), or "" for a card with no parsed season (a movie item, a non-TV pack). Two cards of one season (the merge left them apart) are two sections with the same label, as in the PC's Seasons menu.
  - `st` and `dl`: as for an item (§7.4), for that card.
  - `eps`: its episodes in the card's order.
- Not paged. If the reply would come to more than 900,000 bytes (as implemented: measured on the encoded reply without `state`), JawnPlay answers `{"ok":false,"err":"error","msg":"Too many episodes to list (8123).",…}` instead of sending part of the list. At about 110 bytes an episode that is about 8,000 episodes in one item, more than any real show has.

**Episode fields.** Optional ones are absent when false or none.

| field | type | meaning |
|---|---|---|
| `k` | string | The episode id (§7.2). |
| `ref` | string | `episode_ref(card, i)`: "S01E03", or "Ep 3" when the file has no season marker. Short, for snackbars and menus. |
| `label` | string | The PC's episode row text: `episode_label(name)`, plus " · " and the qualifier when another file shares its SxxEyy (`build_rows`' rule, e.g. "S01E03 · Pilot · 1080p HEVC"). |
| `ready` | bool | On disk and complete (`is_ready`): a tap plays it. |
| `dl` | int 0..100 | Present iff not ready. Download progress, truncated. 100 with `ready:false` means complete but missing from disk (the save path is offline, or the file was moved). |
| `stream` | true | Not ready, but JawnPlay can stream it now (`StreamCoordinator.can_stream`). A tap streams it. |
| `watched` | true | Marked watched. |
| `resume` | int ms | Present iff `resume_point(position)` > 0 and not watched. The PC row shows "Resume 12:34" exactly then. (As implemented, §7.7 option (b)) Absent on the row of the file that is playing or paused, which has `now` instead; it comes back once that playback stops, ends or moves on. |
| `now` | true | The file JawnPlay's playback names (as for an item's `now`). |

Clients show a row's right-hand side by the PC row's precedence. Not ready gives "Downloading 40%", or "Missing from disk" for `dl` 100. Otherwise ✓ Watched, then Resume 12:34, then nothing. `stream` adds a "Can stream" hint to a not-ready row.

### 7.6 What the plays do (P2)

**An item's target** is `(card, index, resume_ms, streaming, rewatch)` or none. It is what `play`, `over`, the show's `<next>` and `play_item` all mean:

- **Not a show** (a film, a series card on its own): the PC card's main action, `WatchPane._detail_play_target(card)` (to become `continue_target.card_play_target`, §7.12). `rewatch` = not streaming and the episode is watched and on disk (`WatchPane._is_rewatch`).
- **A show** (one or more season cards), first rule that gives a *fresh* target (one that exists and isn't a rewatch):
  1. The card with the show's newest activity (`continue_target._last_activity`: the newest saved-position or watched time over its episodes; ties to the later season): its detail target.
  2. If that card is all watched (`episode_counts().all_watched`): the directly following season card's (`continue_target._following_season`, the Continue bar's "Up next" rule).
  3. The first card, in season order, with a fresh detail target. This covers a show never started (S01E01), or one watched out of order.
  4. Not fresh after all: the first card's detail target that exists, a rewatch ("Watch again S01E01", so `sub` says "✓ All watched"). (As implemented, read as "the first card in season order whose detail target exists".)
  5. Otherwise there is none: nothing in the show is ready or streamable.
  
  With one season card, rules 1–4 come down to that card's own detail target, which is the PC's card action exactly.

**The commands.** Each runs on the GUI thread after its `queued` reply has gone, and it runs the PC's own handlers:

| cmd | resolves to | runs |
|---|---|---|
| `play_item {k}` | the item's target | `WatchPane._activate(card, index)`, the PC card's main action (as `_play_target`). A watched episode on disk starts again from 0:00 (`start_over_requested`). A series episode plays through `episode_activated`, resuming from its saved position or streaming one still on its way. A film plays through `watchable_activated`. |
| `play_ep {k}` | the card holding that path (series cards first, as `locate_episode`; then any card) and its index | `WatchPane._activate(card, index)`, exactly a double-click on that episode row. |
| `start_over {k}` | an item id → its target; an episode id → that episode | `MainWindow._on_start_over_requested(card, index)`: the saved position is dropped and the file plays from 0:00 ("Start over" / "Watch again"). A target that can only stream streams from the start, as on the PC. |

**Refusal wording** (`not_downloaded`). The msg is the PC's own toast (`_not_ready_reason`), so the phone and the PC agree:
- `play_ep`, `start_over` on an episode: `_not_ready_reason(ep, "Episode")`, e.g. "Episode still downloading: 40%" or "Episode: file missing from disk".
- `play_item`, `start_over` on an item with no target: for a movie, `_not_ready_reason(ep, "")` ("Still downloading: 40%", "File missing from disk"), the toast `_on_watchable_activated` shows. For a show, `_not_ready_reason(ep, "Episode")` of its first unwatched episode in season order, else of its first episode.

The phone never sees `nothing` from these three. An item that resolves always has an episode, so "nothing to play" is `not_downloaded` with the reason.

### 7.7 `lib_rev` (snapshot addition to §5) (P2)

`"lib_rev": "<16 lowercase hex>"` in every state snapshot. It was specified as "the `rev` a `library` request would get right now", which no longer holds exactly. **As implemented (a deviation, after review):** it is the `rev` of JawnPlay's last finished library build, and the snapshot never builds:

- When what the library is made of has changed (the memo inputs under **Cost**), the next snapshot starts a **background build** that runs in short turns on the GUI thread (about 8 ms each, `QTimer.singleShot(0)` between them, so input, paints and API requests are handled in between). The snapshot after it lands carries the new rev: the landing drops the 250 ms snapshot cache. So `lib_rev` usually trails a change by about one poll.
- The background build starts on the first snapshot after the inputs change, not at `start_remote_api`: a JawnPlay that no client polls never builds the library.
- **Right after a launch** the first snapshots carry `"0000000000000000"` (NO_REV) until the first build lands. That build is cold: about 0.7 s of CPU for 1,000 synthetic cards / 20,000 episodes on the dev PC, spread over about 80 turns, plus wall time. Clients treat NO_REV as an ordinary rev (refetch on a change); the phone and the browser do. `library {since}` builds on demand and answers with the real rev. The e2e scenarios don't expect a real `lib_rev` in the very first state reply.
- `library`, `episodes` and the three plays' checks still **build on demand**, finishing any running background build first. So a `library` reply's `rev` is always current and equals its own `state.lib_rev`.

- **Feature test.** A snapshot without `lib_rev` comes from a JawnPlay before P2. Clients then send no library command and say "Update JawnPlay on the PC to browse its library." `api` stays 1. (`unknown_cmd` is still handled, for safety.)
- **Content-derived.** It is a digest (e.g. `blake2b(digest_size=8)`) of everything the `library` pages and every item's `episodes` reply would contain, other than `state` (and `same`/`offset`/`next_offset`). No counter, clock or per-launch value goes in. So an unchanged library has the same `lib_rev` after a JawnPlay restart (same salt), and a client's cached list stays valid. A per-launch counter could repeat a value from the last launch for different content. The ids are part of the content, so the salt is part of the digest.
  - As implemented (`remote_views.iter_build_library`): `lib_rev = blake2b(digest_size=8)` of `b"jawnplay-library-1\0"` + the sort label (UTF-8) + `b"\0"`, then for each item in order its compact ASCII-escaped entry bytes + `b"\0"` + its episodes `rev` + `b"\n"`. An item's episodes `rev` (§7.5) is `blake2b(digest_size=8)` of `b"jawnplay-episodes-1\0"` + the encoded head `{k, kind, title, sub, play}`, then `b"\0"` + each season section's encoded bytes. No clock or counter goes in, so the same salt and the same library give the same rev after a restart (e2e scenario 36 checks this across a real JawnPlay restart).
- **What changes it:** anything those replies show. That covers:
  - items added, removed or reordered (including the PC's sort or pins);
  - titles and wording (a JawnPlay update that rewords things);
  - `st`, and a whole-percent step of `dl`;
  - an episode becoming ready or streamable;
  - watched marks;
  - resume points, except the playing file's own while it plays (below);
  - the playing file (`now`), and the playing file's saved resume point coming back once it stops (below).
  
  So `lib_rev` changes about once per percent while something downloads, and not at all from position saves while something plays.
  - **Decided: option (b), implemented.** (Raised in review: the player saves the playing file's position every few seconds, whenever playback has moved 2.5 s (half of `POSITION_SAVE_INTERVAL_MS`), so a `lib_rev` that followed those saves made an open Library screen refetch the whole list every 5 s during playback, through the playing item's own entry: `play` "Resume S02E04 at 12:34", a film's `sub` "… · Resume 1:02:03". The other options were (a) keep it, (c) round timecodes to whole minutes, (d) split `lib_rev`.) As built:
    - **The live file.** It is the file the player holds and saves the position of (`PlayerPanel.position_key`), while the player has it playing or paused, including a stream parked for a reload (`is_reload_pending`: libvlc sits in Ended during an under-run's cooldown). It is the `now` file, except while "Preparing stream…" is up: the outgoing file plays on (and keeps saving) under the overlay, for up to `PREPARE_TIMEOUT_S` (150 s), while `now` already names the stream's episode. There is no live file once the player has ended (EOF, or libvlc gave up), when nothing is loaded (stopped, released, JawnPlay just started), or once another file has taken over. `MainWindow._remote_live_path`.
    - **Left out.** The library reads the live file's position through `remote_views.LivePositions`: as `RESUME_MIN_MS` (the least resume point, never shown) and as played just now (newest of all, as the Continue bar ranks the playing file). Nothing of its own saved entry reaches a page, an episodes reply or any rev: not the value, not its time, not whether there is one. Every other file reads straight from the store.
    - **Wording while it plays or is paused.** The item reads as in progress, with no timecode: `play` "Resume S02E04" (or "Resume" for a film) where the target is the live file, `over` "Start S02E04 over" / "Start over" as before, a show's `sub` "2 seasons · Resume S02E04" (it never had a timecode), a film's `sub` with no Resume part ("1.4 GiB"), and `prog` unless it is watched. Its episode row has `now` (outside "Preparing stream…") and no `resume`, so the clients' per-row Start over (long-press on the phone, the browser's link), which they offer on rows with `resume`, isn't offered on it; the Episodes header's `over` still is when it is the target. This holds from the first second: a fresh S02E05 reads "Resume S02E05" / "Start S02E05 over" while it plays, where the PC card says "Play S02E05" until 1:00. That is deliberate: no save of the live file changes anything, the one-minute mark included. (The alternative, applying the stand-in only from 1:00, keeps the PC's words but changes the rev once per fresh playback; the lead may still pick it.) `play_item` on it runs the PC's own activation of that episode, which resumes from its real saved point (from 0:00 under a minute).
    - **Order.** Under "Recently watched", the live file's title is the newest, whatever its last save says; the list is sorted through the same `LivePositions` (`MainWindow._remote_lib_steps`). So a watched mark made on another title mid-playback doesn't swap the two on the playing file's next save.
    - **Fold-back.** When the player ends, stops, is released, or another file takes over, the live file's saved resume point is back in the wording, its row and every rev, and `lib_rev` (and that item's episodes rev) changes once, together with whatever else changed then (`now` moving, a watched mark on EOF). Playing the same file again gives back exactly the rev it had while it played before: the digest is content-derived.
    - **No rebuild for its saves.** The memo inputs (**Cost**) count the position store's revision without the live file's own changes (`MainWindow._remote_positions_rev`, checked with `PositionStore.changed_since`), and the live file itself is one of the inputs. So the live file's saves start no background build and no on-demand rebuild; any other file's change, a store reload, or a change of live file counts as before. A build from scratch gives the same rev (tested).
    - **Everything else still changes it during playback:** another file's save, a whole-percent download step, a file arriving, a watched mark (the playing file's included, when it crosses the threshold), library edits, the sort, pins.
  
  Separately, a performance-only improvement left for later: `page()` hands `remote_api` dicts that it re-encodes for every client, while each entry's bytes are already encoded and could be spliced in.
- **What doesn't change it:** download speed, seeds/peers and ETA (never sent), the PC's Show filter and search box (ignored), and the Continue bar (that's `cont`).
- **One revision, not two.** Progress is not carried in a separate channel: that would need another command and merge logic in both clients, and the budget (§7.8) affords a refetch. Clients throttle refetches instead (§7.9).
- **One field covers every screen.** Because `lib_rev` covers the episode lists too, the episode screen needs no poll of its own: on a change it asks `episodes {k, since}` and mostly gets `same`.
- **Cost.** The snapshot works out `lib_rev` lazily (as implemented, it only compares these inputs and leaves the build to the background, see above), memoized on its inputs: the watch pane's watchables list object (replaced on every rebuild, about every 2.5 s with qBittorrent connected), the position and watched stores' revision counters, the sort order, the pinned keys, the playing path and whether a stream client exists. It rebuilds only when one of those has changed. The memo holds the list it was built from and compares it with `is`, so a recycled `id()` can't fool it. The build those inputs produce is what `library` and `episodes` are served from, so building once serves all three. Budget: ≤ 30 ms on the dev PC for 1,000 cards and 20,000 episodes, memoizing `episode_label` by file name and each card's output by its own inputs. Typical libraries (≤ 300 cards) take a few ms.
  - As implemented: the memo inputs also include the TMDB metadata revision (`MetadataStore.revision`, bumped per stored record), only under the Rating sort, so ratings that arrive reorder the list and change `lib_rev` as §7.4's order requires (the PC's own grid re-sorts on its next row refresh). Other sorts don't rebuild on every TMDB result.
  - As implemented (option (b) above): the position store's revision is counted without the live file's own changes, and the live file is an input of its own. The per-card memo (`CardMemo`) also keys each card's view on the live file when it is one of the card's.
  - The ≤ 30 ms budget now applies to background rebuilds (in ≤ 8 ms turns), not to snapshot latency. A cold first build is about 0.7 s on the dev PC and is time-sliced. One turn can overrun 8 ms by one card's work or a GC pause (one 21.7 ms turn seen at 2,000 cards). While any client polls, including the Media panel, each watch-pane rebuild (about every 2.5 s with qBittorrent connected) costs about 20 ms of CPU for 1,000 cards, off the request path. Measured on synthetic cards only, not on the dev PC's real library.
- **Failure.** A build that raises never fails the snapshot. `lib_rev` keeps its last good value ("0000000000000000" before the first), the error is logged once, and `library`/`episodes` answer `error`. As implemented: a failed build isn't retried in the background for the same inputs. Each `library` / `episodes` request (and each play's check) tries again and answers `{"ok":false,"err":"error","msg":"JawnPlay couldn't list its library."}` while it keeps failing (not the API catch-all's "Something went wrong in JawnPlay", which would log a traceback per request). The failure is logged once until a build works. A build that fails part-way leaves the per-card memo as it was.

### 7.8 Size budget and the bridge (P2)

**Measured.** A synthetic 1,000-item library shaped as in §7.4 was measured: 40% shows, titles 10–60 characters, "·" and "▶" as JawnPlay escapes them (6 bytes each).

| What | Bytes |
|---|---|
| One item on JawnPlay's line | mean **172**, max 238 |
| One item as the phone receives it | mean **188** (the server re-encodes with `", "`/`": "` separators) |
| One episode | mean ~110 |
| The snapshot | 0.5–1.2 KB |

| Library | JawnPlay's reply |
|---|---|
| 300 items (typical) | ~52 KB, one page |
| 1,000 items | ~173 KB, one page |
| 1,500 items | ~258 KB, two pages |
| 5,000 items | ~860 KB, four pages |

The bridge's 1 MB reply cap would be reached at ~5,800 items in one reply, so the library is paged (§7.4) rather than ever cut short. A page is ≤ ~262 KB plus the state, whatever the library's size.

(As implemented: every P2 reply stays far under `REPLY_MAX`. A page is at most 262,144 bytes of items plus the state; JawnPlay's 5,000-item test library came to 3 or more pages, each line under 300 KB. Requests are under 200 bytes. Through the real server, e2e scenario 35 pages a 2,602-item library: 2 pages, phone lines of about 282 KB and 166 KB with the server's `", "` / `": "` separators (each page's items ≤ 262,144 bytes as JawnPlay encodes them), each answered in ~10–30 ms, over TCP and the first page as one 64-bit-length WebSocket frame. A typical reply is far smaller: the e2e fixture's two-item first page is a ~1 KB line, `same` ~550 B, a three-episode `episodes` ~1 KB.)

- **Episodes.** A 22-episode season is ~2.4 KB. 800 episodes (a long-running sitcom) is ~88 KB.
- **Why 256 KB pages rather than one 1 MB reply.** A reply goes out under the connection's write lock, which also carries the mouse's pongs (§3, Bridge details). 256 KB takes ~25 ms over 80 Mbps Wi-Fi and ~0.4 s over a weak 5 Mbps link. 1 MB would take 1.6 s.
- **Steady state.** A visible library screen refetches only when `lib_rev` changes, at most once per 5 s. Playback alone no longer changes it (§7.7, option (b)), so during steady playback of one file a visible list refetches nothing; what still does is a real change, e.g. a whole-percent download step (worst case one refetch per 5 s while something downloads: ≈ 10 KB/s for 300 items, ≈ 70 KB/s for 2,000). The `same` short form is ~1.3 KB.

**The bridge needs no change; its numbers fit:**
- `call()` forwards any `cmd` unread, with `t`/`id`/`lane` stripped, and the envelope puts the routing keys back.
- The bulk lane has a FIFO of 32, a 10 s queue age, a 5 s socket timeout and `exp` + 4.0 s. A library build is tens of ms.
- `REQUEST_MAX` is 64 KB; P2 requests are < 200 bytes.
- `REPLY_MAX` is 1 MB on JawnPlay's raw line; P2 replies are ≤ ~265 KB, and episode lists over 900 KB are refused by JawnPlay itself.
- The bridge's statuses (`busy`, `expired`, `not_running`, …) apply on the bulk lane as on the control lane.
- No new `caps`: clients detect P2 by `lib_rev`.
- (As implemented, unchanged bridge) `call()` forwards `library`, `episodes` and the plays unread. `test_jawnplay_bridge` shows the bulk lane carrying ~300 KB pages intact with their `id`, `REPLY_MAX` + 1 becoming `error`, and a bulk request not held up behind control-lane polls. The WebSocket writer already sends frames of 64 KB and more (length 127 + a 64-bit length).

The only server change is the browser page in `server/web_remote.py` (§7.11). It reaches users with the next server reinstall; the WebSocket's `jp` plumbing shipped in P1. `server.py` is unchanged.

### 7.9 Phone behaviour (§6 additions) (P2)

**Ownership and polling.**
- RemoteScreen owns one `JawnPlayController` per link. The JawnPlay, Library and Episodes screens get it through their `controller:` parameter (JawnPlayScreen already takes one).
- Polling is driven by demand: each visible JawnPlay screen and the visible Media panel register an interest. With a JawnPlay screen visible, it polls every 1 s, as in P1. With only the Media panel, every 2 s. Otherwise, and in the background, not at all. The one-poll-in-flight and 4.5 s timeout rules of §6 are unchanged.
- As implemented: 1 s while any JawnPlay screen (now playing, Library, Episodes) is visible, in every status. With only the Media panel, and only while RemoteScreen is the current route: every 2 s while JawnPlay is `ready`, checking or `starting`; every 15 s while it is `not_installed`, `not_running`, `old`, `unavailable` or `attention` (the bridge's status for those does real OS work: sidecar, pipe listing, process scan, registry). A panel tap in those states (it goes out as a media key) also asks at once, at most once per 2 s however long a button is held. Once a snapshot says `ready`, the next poll is back on the 2 s pace. Nothing in the background.

**Entry.**
- The JawnPlay screen gets an app-bar **Library** action whenever the status is `ready`, and a **Browse library** button in the idle view under Continue.
- Without `lib_rev` in the snapshot, both say "Update JawnPlay on the PC to browse its library." and send nothing.
- (As implemented) The library also counts as missing after an `unknown_cmd` to `library` or `episodes`, and comes back when the snapshot's `ver` changes, as for `present` (§6).

**The cache.**
- The controller keeps the library in memory: `rev`, `sort` and all items. It is keyed by the PC (`serverMac`, else the host; as implemented, the host comes from a new `RemoteClient.host` getter), and it survives screen pops, link drops and JawnPlay restarts.
- Episode replies are cached per item id (the last ~20).
- A different PC, or an app restart, starts empty. Nothing is written to disk in P2.

**Fetching the list.**
- Opening the Library screen shows the cache at once. If the cache's `rev` equals the snapshot's `lib_rev`, that's all. Otherwise the phone sends `library {since: cache.rev}` (bulk lane, with an `id`).
- Pages: follow `next_offset` with `{offset, rev}` until it is `null`. A new list replaces the cache only once every page of one `rev` has arrived; a partial list is never shown.
- `same:true` keeps the cache, as is.
- `not_found` while paging: start again from offset 0 without `since`, silently.
- One library request in flight. A reply whose `id` isn't the current one is dropped.
- While the screen is visible, a snapshot whose `lib_rev` differs from the cache's starts a refetch, at most once per 5 s (a change inside the 5 s waits it out). Pull-to-refresh fetches at once, without `since`.
- The scroll position survives a refresh: ids are stable. (As implemented: the list's keys are item ids, and one `ScrollController` keeps its place across refreshes.)
- (As implemented) Pages accumulate and replace the cache only once `next_offset` is `null`; `same:true` keeps it. NO_REV (`"0000000000000000"`, §7.7) is an ordinary rev: a snapshot that moves from it to the real one starts a refetch like any change, and the `library {since}` reply always carries the real rev.
- (As implemented, after review) The "The PC is busy. Pull down to try again." bar, and the stop on automatic refetches that goes with it, lasts only while the screen that hit it stays open. Opening the Library again, a link change, or JawnPlay going back to `ready` clears it and fetches as usual. The Episodes screen's bar clears the same way on a link change or a return to `ready`.

**The list.**
- **Filters.** Chips **All / Shows / Movies / In progress** filter by `kind` and `prog`. One chip at a time; All by default; remembered for the session.
- **Search.** A box filters by case-insensitive substring over `title`, together with the chip. It is filtered on the phone over the list it has, with no requests.
- (As implemented, after review) A chip or search change shows the filtered list from its top; re-tapping the selected chip changes nothing. A refresh (`lib_rev`) keeps the scroll position.
- **Header.** "Sorted like the PC: <sort>".
- **Empty states**, in the PC's nouns (`SHOW_NOUNS`):
  - empty library: "Nothing in JawnPlay's library yet."
  - a chip leaves nothing: "No shows." / "No movies." / "No titles in progress."
  - a search leaves nothing: 'No shows match "dune".', or with All, 'No matches for "dune".'
- **Row.** Title (one line, ellipsized), then `sub` (one line), then a marker on the right. The marker is the first that applies:
  1. `st` isn't `ready`: "↓ 43%", "Stalled 7%", "Queued", "Checking 40%", "Paused 43%" or "Error", in the PC's state colours (blue working, amber stalled, grey queued/paused, red error).
  2. `watched == eps`: "✓".
  3. `prog`: a small progress mark (watched/eps for a show; a dot for a film).
  4. Nothing.
  
  `now` adds a ▶ "Playing" badge; `pin` a small pin.
- **Tap.** A show opens the Episodes screen. A movie sends `play_item`.
- **Long-press.** A sheet with `play` (→ `play_item`) and, when present, `over` (→ `start_over` with the item id). A show's sheet also has "Episodes". With neither `play` nor `over` there's no sheet.

**The Episodes screen.**
- **Opening.** It shows the cached reply (or the item's title and sub) at once and sends `episodes {k}` (bulk). While visible, a `lib_rev` change sends `episodes {k, since: rev}`, at most once per 2 s.
- **Header.** Title, `sub`, a large button with `play.text` (→ `play_item {k: item}`), and `play.over` as a second button (→ `start_over {k: item}`). No `play`, no buttons.
- **Sections.** Labeled by `label` (none when ""), with the section's state when it isn't ready ("Season 3 · ↓ 43%").
- **Rows.** `label` on the left, the right side as in §7.5, and ▶ Playing for `now`. On first open the `play.k` row is highlighted and scrolled into view.
- (As implemented, after review) The header (title, `sub`, `play.text`, `play.over`) scrolls with the episode rows, so landscape and large text keep several rows on screen. On first open the `play.k` row is scrolled to only if it isn't already fully visible below the header; it then lands a third of the way down. So in portrait with a nearby target, the header's buttons stay on screen.
- **Tap.** A row sends `play_ep`. Rows that are neither ready nor `stream` are dimmed, but a tap still sends: JawnPlay's refusal carries the PC's words.
- **Long-press.** A row with `resume` offers "Start over" (→ `start_over {k: episode}`).

**Starting playback.**
- `play_item`, `play_ep` and `start_over` are new-media commands like `next` in §6. They go on the control lane with an `id`. A `queued` reply registers the P1.5 automatic `present` with `fs:true`, sent once a snapshot's `last_op` shows that op ok. The "Bring JawnPlay to the front" setting applies, as do the retry and `unknown_cmd` rules.
- On the `queued` reply the phone pops back to the JawnPlay now-playing screen, removing the Library and Episodes routes. That screen shows "Preparing stream…" or the new title. A failed `last_op` gets its usual snackbar there.
- An immediate refusal stays on the screen it came from.
- (As implemented) All three go through `_presentWhenAccepted(fs:true)`: the `present` waits for an ok `last_op`, follows the "Bring JawnPlay to the front" setting, and keeps the P1.5 retry and `unknown_cmd` rules. The pop is `popToNowPlaying`, which pops every route named `jawnplay/library` or `jawnplay/episodes`.

**Errors (P2 additions to the §6 table).**

| Condition | Screen |
|---|---|
| `not_found` while paging | Start over from page 0, silently. |
| `not_found` from `episodes` or a play | Snackbar "That's no longer in JawnPlay's library." and a forced library refetch. An Episodes screen for an item that's gone pops back to the list. |
| `not_downloaded`, `bad_args`, `error` | Snackbar with `msg`, as in §6. |
| `dialog` (a play) | The §6 dialog banner/snackbar (as implemented: the refusal's `state` sets the banner). The list and episodes stay browsable: the reads are allowed under a modal. |
| `busy` / `expired` on `library` or `episodes` (as implemented, also `closing` and no reply within the timeout) | Keep showing the cache. Retry once after 2 s. If that fails too, an inline bar "The PC is busy. Pull down to try again." No snackbars, and not counted toward §6's "PC is busy" (that is the poll's). The bar lasts only while that screen stays open (see Fetching the list). |
| `unknown_cmd` | "Update JawnPlay on the PC to browse its library." |
| A bridge status (`not_running`, `starting`, …) | The §6 status card. The cached list comes back when the status is `ready` again. (As implemented: a status on the bulk lane sets the controller's status like a poll's, and the screens then show the §6 card.) |

**Media panel routing (decision 6; volume and mute: option (C), decided and implemented).** The Media panel's transport buttons drive JawnPlay instead of sending media keys, but only while JawnPlay is the one playing. Its volume and mute buttons never do:

- **When.** The panel routes when the server has `caps.jp`, the controller's status is `ready`, its last ok snapshot is ≤ 5 s old, and either:
  - `st` is `"playing"`; or
  - `st` is `"paused"` and the panel's own routed ⏯ paused it. Otherwise the next tap would go out as a media key that Windows may hand to another app.
  
  That "paused by the panel" flag clears when the panel sends a transport media key (⏯, ⏮/⏭ or ⏹ going out as a key), when `st` becomes anything but `"paused"`, and on a link change. (As implemented, "becomes" is the optimistic `st` of §6.) The panel's volume and mute keys leave it as it is: they don't change which app plays, and clearing it would send the next ⏯ to whatever Windows picks. (As implemented: when a transport key clears it, the routed cue goes at once, not at the next poll.)
- **The buttons, while routed:**
  - ⏯ → `pause` / `play`, with the §6 optimistic hold.
  - ⏮ / ⏭ → `prev` / `next` when the snapshot's `prev` / `next` is true. When it is false (a film, the last episode), the media key goes out as today, with no round trip.
  - ⏹ always stays the media key.
  - Volume −/+ and Mute always stay the PC's media keys (`volumedown` / `volumeup` / `volumemute`, i.e. `VK_VOLUME_*`), exactly as before P2, routed or not. They send nothing to JawnPlay and keep their plain labels ("Volume down", "Volume up"). JawnPlay's own volume and mute are on the JawnPlay screen (its buttons, slider and the rocker override there), unchanged.
  - The panel never sends `present`: it stands in for media keys, which never brought JawnPlay forward.
- **Fallback.** A routed command answered with any error except `dialog`, `not_downloaded`, `nothing` and `superseded`, or not answered within 4.5 s, sends that button's media key once. Routing then pauses until a later snapshot is ok.
  - `dialog` gets the §6 dialog snackbar and no media key: the key would make JawnPlay do under the dialog exactly what its modal policy just refused.
  - `not_downloaded` and `nothing` get a snackbar with `msg`. JawnPlay answered, and a media key would reach the same JawnPlay and fail silently.
  - `superseded` gets nothing.
- **Cue.** While routed, the "JawnPlay ›" row reads "JawnPlay · <title>" over "Play, pause and skip control JawnPlay", and the transport buttons' semantic labels say "JawnPlay play or pause", "JawnPlay previous episode", "JawnPlay next episode". The volume buttons keep "Volume down" / "Volume up". The phone's volume rocker is unchanged: JawnPlay's only on the JawnPlay screens, as in P1.
- Errors from routed commands show on RemoteScreen. The JawnPlay screens keep their own snackbars.
- (As implemented) All of the above, as written: `JawnPlayController.routesMedia`, `panelPlayPause()`, `panelPrev()`, `panelNext()`, `panelStop()`; `_MediaBar` sends the volume and mute keys itself.
- **Decided: option (C), implemented** (raised in review). Routing volume and mute (as first built: `vol_by` ∓5 with held-button accumulation, `mute {on}`) had snags: JawnPlay's volume runs 0–150 (libvlc amplifies above 100; its default is 80), `vol_by` clamps silently at 150, the mute icon didn't show JawnPlay's mute, and a JawnPlay mute set from the panel was left behind when routing ended. The other options were (A) keep that and (B) route volume only within 0–100 plus a sticky mute. With (C) the panel's volume and mute behave exactly as before P2, `panelVolBy` / `panelMute` and their fallback handling are gone, and the JawnPlay screen's own volume controls and rocker override are unchanged.

### 7.10 Errors and codes summary (P2)

- **New API code:** `not_found` (§2, §7.2, §7.4).
- **No new bridge codes, and no new caps.**
- Replies to `library` and `episodes` that fail with a bridge code (`busy`, `expired`, a status) carry no `state`, as in §3.

### 7.11 Browser remote: JawnPlay tab (P2)

`server/web_remote.py`'s `PAGE` gains a **JawnPlay** tab after Media. It is shown only when the WebSocket welcome has `caps.jp`. It uses the same `jp` frames over the existing WebSocket (`{t:"jp",cmd,id,lane?,…}`; replies carry `t:"jp"`, `cmd` and the `id`).

(As implemented) Every frame the page sends matches §3/§7.3: `{t:"jp", cmd, id, lane:"bulk"?, …args}`. `library` and `episodes` always go on the bulk lane; the plays and every other command go on the control lane. Optional arguments that are undefined are left out, never sent as `null`. Ids are opaque and compared only for equality: the page never builds an id or a path. The feature test is `lib_rev` in the snapshot (§7.7), with no new caps.

**Polling.**
- A `state` poll with an incrementing `id`, one in flight, the next 1 s after each reply, and a 4.5 s timeout.
- Only while the JawnPlay tab is shown and `document.visibilityState` is `visible`. A reply whose `id` isn't the current poll's is ignored.

**Status views**, the §6 wording:
- `not_installed`: Get JawnPlay, which sends the Apps tab's own `launch` frame with `https://jawnston.com/jawnplay/`.
- `not_running`: **Open JawnPlay** (`launch`).
- `old`, `starting`, `attention`, `unavailable`.
- Busy: "PC is busy" after 3 in a row.
- `modal`: "JawnPlay has a dialog open on the PC: <title>".

**Now playing.**
- **Header.** The state word: PLAYING, PAUSED, ENDED, BUFFERING, or PREPARING with a Cancel (`cancel_stream`). Then `title` and `ep`.
- **Seek bar.** An `<input type=range>`, interpolated locally while playing and frozen while `buffering`. It sends `seek_to` only on `change` (release).
- **Transport.**
  - ⏮ / ⏭ (`prev` / `next`), enabled by the snapshot.
  - −10 s / +10 s (`seek_by` ∓10000).
  - ⏯: `play` or `pause` chosen from `st`, never `toggle`. It reads "Watch again" on `ended`.
- **Volume.** A 0–150 slider: `vol_set quiet:true` while dragging (one in flight, latest wins), then a final `quiet:false` on `change`. Plus a mute button (`mute {on}`).
- **Buttons.** Subs (`cycle_sub`), Audio (`cycle_audio`), Fullscreen (`fullscreen {on: !fs}`), and Skip intro (only while `intro`).
- **Up next.** A banner with its countdown (media time) and Play now / Cancel (`upnext_play` / `upnext_cancel`).
- **Continue.** When idle, a Continue button from `cont` (`play_continue`).
- **Optimistic UI**, simplified from §6: show the expected `st`, position or volume at once, and hold it until a poll agrees or 1.5 s pass.

**Library.**
- A **Library** button switches the tab to a plain-text list: one row per item, `title` and then `sub`, the §7.9 marker as text, and ▶ for `now`. A search box (the §7.9 matching) sits on top. No chips.
- Tapping a show opens its episodes in place, with a Back link: section headers, rows of `label` and the right-hand text, and the header's `play.text` / `play.over` buttons. Tapping a movie row or an episode row sends `play_item` / `play_ep`. A row with `over` (items) or `resume` (episodes) has a small "Start over" link (`start_over`). No long-press menus.
  - (As implemented, after review) The row's "Start over" link takes a confirming second tap, because `start_over` drops the resume point for good. The first tap arms it: it reads "Tap again" and the status line says "Tap again to start over from 0:00.". A second tap within 4 s sends `start_over`. It lapses after 4 s or on any other tap, and a row tap while armed disarms it and plays or resumes, never starts over. The link is a full-height zone at the row's right edge, at least 44 px. The Episodes header's labelled `play.over` button ("Start S02E04 over") stays one tap, as on the phone.
- Fetching, paging, `since`, `same`, `not_found` recovery and the 5 s / 2 s refetch throttles are as on the phone (§7.9), on the bulk lane, cached in memory for the page's lifetime.
- (As implemented, after review) The Now playing / Library buttons, the search box with Refresh (Library view only) and Episodes' "‹ Library" link sit in a bar that stays at the top of the tab while the list scrolls. Library and Episodes each add a browser history entry, so the phone's Back goes up one view (Episodes, then Library, then Now playing) before it leaves the page. Entries are pushed only on taps, and removed when going up in the page or switching tabs; a reload resets the current entry to the top level.
- (As implemented, after review) On first open of a show's episodes, the `play.k` row is highlighted, and scrolled to only when it isn't already fully visible below the bar, so for short lists the header's play/over buttons stay on screen.

**After a start.** That means `play_item`, `play_ep`, `start_over`, `next`, `prev`, `upnext_play`, `play_continue`, or `play` on an ended file. The tab returns to Now playing. Once a snapshot's `last_op` shows its op ok (immediately, for the `play`), it sends `present` with `fs:true` once. A JawnPlay that answers `present` with `unknown_cmd` gets no more presents for the page's life. The browser has no setting for this: it is always on. A failed `last_op` shows its msg. (As implemented: only after starts, always `fs:true`; unlike the phone, no `present` with `fs:false` after resuming paused media.)

**Errors.** Shown as a one-line status under the header for 4 s (there are no snackbars), with the §6/§7.9 texts. `busy`/`expired` on `library` keep the shown list and retry once after 2 s.

The Media tab is unchanged (media keys). Routing it to JawnPlay is phone-only in P2.

### 7.12 Implementation map (P2)

**JawnPlay** (`C:/gd/browser_app/.claude/worktrees/jawnremote-api-p1`):

| File | Change |
|---|---|
| `torrentdeck/remote_views.py` (new, Qt-free) | `LibraryIds(salt)`: `item_id(key)` / `episode_id(path)` (§7.2). `group_cards(ordered)`: shows and lone cards (§7.1, year split). `item_target(group, positions, watched, can_stream, watchables)` (§7.6). `build_library(ordered, positions, watched, can_stream, playing_path, sort_label, ids) -> LibraryBuild`, which holds the items, the episode replies per item, `rev`, per-item `rev`, id→(group, key) and id→path maps. `page(build, offset)` (§7.4 byte budget). `episodes_reply(build, k)` with the 900 KB refusal. The wording helpers `show_sub` and `movie_sub`. `not_ready_text(...)` takes `_not_ready_reason` injected, so wording stays MainWindow's. Pure; tested with fake stores. (As implemented, §7.7 option (b)) `LivePositions` / `live_positions(positions, live_path)`, and a `live_path` keyword on `build_library`, `iter_build_library`, `item_target` and `movie_sub`; `Target.live` drops the timecode from `play_text`. |
| `torrentdeck/ui/continue_target.py` | `card_play_target(w, positions, watched) -> (index, resume_ms, streaming) \| None`: the body of `WatchPane._detail_play_target`, moved. Public `last_activity` and `following_season` (today's `_last_activity` / `_following_season`; keep the old names as aliases). |
| `torrentdeck/ui/watch_pane.py` | `_detail_play_target` delegates to `card_play_target` (no behaviour change). Public `activate(w, ep_index)` (wraps `_activate`), `pinned_keys()`, `metadata_source()` (the `_posters` used for the Rating sort), `sort_label()`. |
| `torrentdeck/library.py` | `PositionStore.revision` and `WatchedStore.revision`: ints bumped by every mutation (set/clear/clear_many/prune/mark/unmark/mark_many/unmark_many and reloads), for §7.7's memo. |
| `torrentdeck/remote_api.py` | `Arg` gains `kind=str` with `pattern` (full match) and `max_len`. Add `ERR_NOT_FOUND = "not_found"`. `parse_args` maps a `str` that is too long or doesn't match to `bad_args`. The P2 reply fields (`rev`, `same`, `total`, `offset`, `next_offset`, `sort`, `items`, `k`, `kind`, `title`, `sub`, `play`, `seasons`) are none of `_RESERVED_REPLY_KEYS`. |
| `torrentdeck/ui/main_window.py` | Command table: `library` and `episodes` (`query=True`, `modal_ok=True`, str args); `play_item`, `play_ep`, `start_over` (`deferred=True`, `modal_ok=False`, `check=`). New methods:<br>- `_remote_id_salt()`: QSettings `remote/id_salt`, created once.<br>- `_remote_library_build()`: the memo of §7.7, keeping the current and previous builds.<br>- `_remote_library(since, offset, rev)`, `_remote_episodes(k, since)`.<br>- `_remote_resolve_item(k)` / `_remote_resolve_episode(k)`.<br>- `_remote_check_play(cmd, k)`, raising `not_found` or `not_downloaded`.<br>- `_remote_play_item(k)`, `_remote_play_ep(k)`, `_remote_start_over(k)`: re-check, then `self._watch_pane.activate(...)` or `self._on_start_over_requested(...)`.<br>`_remote_state()` adds `"lib_rev"`.<br>(As implemented, §7.7 option (b)) `_remote_live_path()` (the file whose position the player saves, while playing or paused) and `_remote_positions_rev(live)` (the store's revision without that file's own saves), both in the memo key; `_remote_lib_steps` sorts through `remote_views.live_positions`. |
| `torrentdeck/ui/player_panel.py` | (As implemented, §7.7 option (b)) A read-only `position_key` property: the path the loaded media's position is saved under. |
| `torrentdeck/self_test.py` | Add `"torrentdeck.remote_views"` to `STARTUP_MODULES`. |
| `tests/test_remote_views.py` (new) | **Ids:** stable for one salt, different for another; no path, title or hash text in them.<br>**Grouping:** one show across seasons, the year split, non-TV series and TV without a season stay alone, and the item order follows `sort_watchables` incl. pins.<br>**Item fields:** `title`'s reference card; `st`/`dl` aggregation (dl over non-ready cards); `eps`/`watched`/`prog` (S01 done + S02 untouched → `prog`).<br>**Targets:** rules 1–5; `play`/`over`/`sub` wording.<br>**Paging:** at exactly 262,144 bytes; ≥ 1 item per page; escapes counted.<br>**`rev`:** content-derived (same inputs → same rev across a fresh `LibraryIds` with the same salt). A whole-percent step, a ready flip, a watched mark, a resume save, `now`, the sort and a pin each change it; speed and ETA don't. The episode `rev` changes only for its own item.<br>**Limits:** the 900 KB refusal. |
| `tests/test_remote_api.py` | The `str` `Arg` (pattern, `max_len`, `null` = absent, int ≠ str), and that a query command doesn't invalidate the snapshot. |
| `tests/test_main_window.py` (`RemoteLibraryTests`) | `library`/`episodes` answered under a modal. Plays refused with `dialog` (immediate, and as a failed `last_op` when a modal opens in between). `not_found` for stale and unknown ids, `bad_args` for malformed ones. `not_downloaded` wording equal to the PC toast. `queued`, then `last_op` ok. `play_ep` on a watched episode starts from 0:00. `start_over` clears the position. `lib_rev` is in the snapshot, unchanged by polls. The salt lives in a temp `state.ini` (never the real profile). |

**JawnRemote server** (`server/`):

| File | Change |
|---|---|
| `jawnplay_bridge.py` | None. |
| `test_jawnplay_bridge.py` | Confirm the budget with the fake JawnPlay: a ~300 KB `library` reply on the bulk lane arrives intact with its `id`. A 1 MB + 1 reply becomes `error`. A bulk request waits behind no control-lane poll. |
| `web_remote.py` (`PAGE`) | Add `<button class="tab hidden" data-tab="jp">JawnPlay</button>` and a `<section class="panel" data-panel="jp">` with the Now playing, Library and Episodes views.<br>JS:<br>- keep `caps` from the welcome and show the tab iff `caps.jp`;<br>- an `m.t==='jp'` branch in `onmessage`, dispatched by `cmd` and `id`;<br>- start/stop polling from `showTab` and `visibilitychange`;<br>- the library cache and paging;<br>- present-after-op;<br>- the status views.<br>No change to the Python around `PAGE`. |
| `server.py` | None. |

**JawnRemote app** (`app/lib`):

| File | Change |
|---|---|
| `services/jawnplay.dart` | `JpState.libRev` (from `lib_rev`; null when absent).<br>Poll demand: `want(Object who, {Duration every})` / `unwant(who)`, replacing the plain `start`/`stop` booleans; keep `start`/`stop` as thin wrappers.<br>Models `JpLibrary`, `JpItem`, `JpEpisodes`, `JpSeason`, `JpEpisode`; the library cache keyed by PC; `refreshLibrary({force})` with paging, `since`, throttles and in-flight ids; `loadEpisodes(k)`.<br>`playItem(k)`, `playEpisode(k)`, `startOver(k)` through `_startNew`'s present-after-op (`fs:true`); `not_found` handling.<br>Media panel: `routesMedia`, and `panelPlayPause()` / `panelPrev()` / `panelNext()` / `panelStop()`, each returning false when the caller should send the media key (§7.9 rules), with the sticky pause flag, the fallback callback and no presents. (As implemented, §7.9 option (C): no `panelVolBy` / `panelMute`; the panel's volume and mute never reach the controller.) |
| `screens/jawnplay_library_screen.dart` (new) | Chips, search, rows, markers, long-press sheet, empty states, busy bar, and the pop-to-now-playing on `queued`. |
| `screens/jawnplay_episodes_screen.dart` (new) | Header buttons, sections, rows, long-press Start over, first-open scroll to `play.k`, and the pop on `not_found`. |
| `screens/jawnplay_screen.dart` | The Library app-bar action and the idle "Browse library" button. Register poll demand instead of `start()`/`stop()`. |
| `screens/remote_screen.dart` | Own the `JawnPlayController` (made for the link and disposed with the screen) and pass it to `JawnPlayScreen`. `_MediaBar` becomes a `StatefulWidget`: poll demand while shown, routed transport buttons with the media-key fallback (volume and mute stay the PC's keys, §7.9 option (C)), the JawnPlay row's cue, and snackbars for the panel's errors. |
| `test/…` (`features_test.dart`, or a new `jawnplay_library_test.dart`) | **FakePc protocol:** paging and `same`; refetch on a `lib_rev` change, throttled; restart on `not_found`; play → `queued` → present `fs:true` after `last_op` → pop.<br>**Widgets:** filters and search; empty states; marker precedence; episode-row precedence.<br>**Media panel:** routed only while playing; the sticky pause; `next:false` → media key; fallback on `busy`; snackbar and no key on `dialog`; no `present` from the panel. (As implemented, §7.9 option (C)) Volume and mute send their keys and nothing to JawnPlay while routed, keep their plain labels, leave the panel's pause alone and don't trigger the away poll; a transport key ends the panel's pause and its cue at once. |

The O(n²) `_onData` named in JAWNPLAY_INTEGRATION.md is already fixed: `_pending` is a `BytesBuilder`, linear in the frame. A 256 KB page arrives in ~4 reads. (As implemented: kept linear, with the double copy removed and tests in `remote_client_test.dart` that prove it.)

**e2e** (the harness outside both repos, `run_e2e.py`). Scenarios to add after 26:
- `library` first page, then `same` with `since`;
- `episodes` for the Harness Show (three rows, S01E02 `resume` 70000);
- `play_ep` S01E03 → `queued` → `last_op` ok → `present`;
- `start_over` S01E02 → `pos` near 0;
- `not_found` for a made-up id;
- `play_ep` under a modal → `dialog`;
- `lib_rev` stable across a JawnPlay restart (same salt, in the sandbox's `state.ini`);
- `library` over the browser WebSocket on the same port.

**As built** (36 scenarios, all passing, run twice; after the two review decisions, again 36/36, run twice; the fixture adds a film, "Harness Movie (2001)", at the library root). The P2 scenarios run after 26 with playback paused between steps, so `lib_rev` holds still, and they check rows against JawnPlay's own stores (by then the P1 scenarios have moved the resume points, so S01E02 is no longer at 70000):
- **27** `library` on the bulk lane: `rev` == the reply's `state.lib_rev` == the settled snapshot's; two items, typed, never `null`; no path, file name, card key or torrent hash; `since` → `same`; argument errors, offset past the end, a page of an unheld rev → `not_found`; with JawnPlay's GUI thread held 2 s, a control-lane poll is `busy` at 1.5 s while the bulk read answers at 2 s.
- **28** `episodes`: rows' `watched`/`resume`/`now` equal JawnPlay's stores and playing file, except that the file the player holds (paused there, so live, §7.7 option (b)) has no `resume` whatever its store says; `play.k` is a row; `since` → `same`; the film's one unlabeled row.
- **29** `play_ep` → `queued` → the poll sent at once already has `last_op` ok (§2 step 8) → `present fs:true` → in front, fullscreen, the right file; `play_item` (film) plus an immediate `present`: the film loaded first; `now` moves.
- **30** `start_over` on an episode with a 2:00 resume point and on the film item with a 1:30 one: 0:00, the stored position dropped, `resume`/`over` gone. And §7.7 option (b) with real playback: the film playing on from 1:30 for 6 s while JawnPlay saves its position (the store moves ≥ 2.5 s), `lib_rev` holds still and the film reads `play` "Resume", `over` "Start over", `sub` without Resume; left for S01E01, its saved point is back (`play` "Resume at …", `sub` "… · Resume …"). Right after `start_over` the paused film still reads "Resume" / "Start over" (it is the live file); once left, `play` is "Play" with no `over`.
- **31** under a modal: reads answer, the three plays → `dialog`, nothing loaded.
- **32** a new episode + rescan: `lib_rev` moves (~0.35 s), `since` the old rev → the list, ids kept; removed again: the rev returns to the first one (content-derived) and its id → `not_found`; made-up ids → `not_found`, malformed → `bad_args`.
- **33** `not_downloaded`: two downloading season torrents group into one show item (dl 16, "2 seasons · Stream S02E01", S02E01 `dl` 40 with `stream`); with no stream client the plays give "Episode still downloading: 40%".
- **34** the browser WebSocket: `library`, `episodes`, `same`, and a start the browser's way (`play_ep`, poll, `present fs:true`).
- **35** paging: 2,602 items in 2 pages over TCP and a 64-bit-length WebSocket frame; a page of the previous build still answers after one change, not after two.
- **36** (after 21) a JawnPlay restart on the same sandbox: the first snapshot may carry NO_REV, then the same `lib_rev`, items and episode ids as before; the salt is in `state.ini`, never in a reply. Scenario 25 also checks that no log carries the salt.
