# JawnPlay remote protocol: P1 wire contract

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
  9. Any exception → `{"ok":false,"err":"error","msg":"…"}` (logged without the token).

  Which error replies carry `state`: `auth`, `expired` and `closing` don't (an unauthenticated or late caller learns nothing); `unknown_cmd`, `dialog`, `bad_args` and command refusals (`not_ready`, `not_downloaded`, `nothing`) do.

### API error codes

`auth`, `expired`, `closing`, `unknown_cmd` (as implemented, msg = "Update JawnPlay on the PC to use that."; only a phone newer than the JawnPlay sends one), `bad_args`, `dialog` (msg = dialog window title), `not_ready` (no media loaded, or duration unknown for `seek_to`), `not_downloaded` (msg = e.g. "Only ready up to 31:20"), `nothing` (no continue target / no next or previous episode), `error`.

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

Bridge error codes (in addition to the API codes): `busy`, `expired`, `superseded`, `not_running`, `not_installed`, `old`, `starting`, `attention`, `unavailable`.

Bridge details:

- A sidecar whose `state` is unknown, or a `ready` one without a valid port and token, counts as unreadable. A `starting` sidecar without a numeric `updated` counts as stale (`attention`).
- If the phone's frame has no `id`, any `id` in JawnPlay's reply is dropped too.
- A forwarded request over 64 KB → `bad_args` without contacting JawnPlay (the API would close on it). A reply line over 1 MB → `error`. (As implemented after review: a reply is written under the connection's write lock, which the read loop also takes for its own replies such as `pong`, so a multi-MB reply over weak Wi-Fi would stall mouse input for seconds. A state snapshot is ~1 KB; a base64 w342 poster is tens of KB. A bigger bulk payload first needs a non-blocking per-connection writer in the server, i.e. a server release.)

## 4. Commands (API, P1)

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
  "last_op": null           // or {"op":7,"cmd":"next","ok":true,"msg":""}; the latest deferred outcome.
                            //   A failure adds "err": the code an immediate refusal would carry, with that
                            //   refusal's msg, e.g. {"op":7,"cmd":"next","ok":false,"err":"dialog","msg":"Settings"}.
                            //   "err" is absent when ok.
}
```

(As implemented) `last_op.err` is `dialog` (msg = the dialog's window title, bare, as for an immediate `dialog` refusal), `closing`, the command's own refusal code (`nothing`, `not_ready`, `not_downloaded`, …), or `error`. Its `msg` is what that immediate refusal's would be. Integration note: the two halves first disagreed here. JawnPlay's review fix sent the `dialog` msg as a whole sentence ("JawnPlay has a dialog open on the PC: Settings") while the phone wraps the bare title in that same sentence, which would have doubled it. JawnPlay now sends the bare title, matching §2's `dialog` (msg = dialog window title).

(As implemented) While a still-downloading file is parked for a reload (an under-run's cooldown, a demuxer hole skip, waiting for the download), `st` is `"paused"`, never `"ended"`. JawnPlay resumes by itself, and `play` retries at once, as on the PC. `pos` is JawnPlay's own position (the reload target during a reload, else the stream position while a file streams, else libvlc's clock), never the 0:00 or downloaded-tail readings libvlc gives around a stall. `dur` is the last length libvlc gave for the file when it has none right now (stopped while waiting).

`buffering` is true while JawnPlay is stalled on a still-downloading file (rebuffer cooldown or reload, or waiting for the download). `st` is then `"playing"` or `"paused"`, never `"ended"`, and `pos` is the resume point, not libvlc's clock.

`prev`/`next` must be computed **without side effects**: no `_resolve_active_parent` (it writes context and logs). Use `_up_next_target()`'s rule for next, and a read-only `locate_episode` lookup for prev. (As implemented: `_up_next_target()` itself goes through `_resolve_active_parent`, so the snapshot uses the read-only `_peek_active_parent()` that `_resolve_active_parent` is now built on, plus `_next_episode_after()`, the rule `_up_next_target()` now shares.)

`cont` is the library's Continue-bar text without its ▶ glyph, e.g. `"Continue: Severance — S02E05 at 12:34"` or `"Up next: Severance — S02E06"`. It's reported whatever the PC's bar is doing (a detail page open, or the bar's × dismissed); `play_continue` plays exactly that offer.

## 6. Phone behaviour (P1)

- **Polling:** send `state` with an incrementing `id`, **one poll in flight**. Send the next poll about 1 s after the reply, or after a **4.5 s** timeout. Ignore replies whose `id` isn't the current one. Poll only while the JawnPlay screen is visible and the link is up.
- **Optimistic UI:** after `play`/`pause`/`seek_*`/`vol_*`/`mute`, show the expected value immediately. Ignore conflicting polled values for up to 1.5 s or until a poll agrees. While a `vol_*` or `seek_to` send is still in flight or queued, a polled value that agrees doesn't end its hold: that snapshot predates the latest send. A refused command's hold is dropped (the position goes back to the last snapshot), and the `state` the refusal carries (§2) is applied at once. (As implemented) The same goes for `play`/`pause` and `mute`: their hold ends only on a snapshot from the reply to that command or to a later request, and only if it agrees or its 1.5 s has passed. Ids increase, and replies carrying state come back in order on one first-in-first-out lane, so a snapshot from the reply to a request sent before the latest such command (a lower `id`) was taken before that command ran, and never ends its hold, agreeing or not, even after 1.5 s. The command's own reply and any later poll can end it as usual, so a reply that never comes is settled by the next poll. A refusal drops the play/pause or mute hold only if it answers the command that set it. An earlier one's refusal leaves the hold alone (each command states its value outright), and its `busy`/`expired` snackbar is skipped, because a newer command is already on its way.
- **Latest-value-wins:** keep one `vol_*` and one `seek_to` in flight. While one is in flight, accumulate rocker or hold-repeat deltas (or keep the latest slider value) and send them when the reply arrives. Slider drags send `vol_set quiet:true`, then a final `quiet:false`. Seek is sent only on slider release.
- Never send `toggle`; choose `play` or `pause` from the current `st`.
- On `ended`, the play button reads "Watch again" and sends `play`.
- **Buffering** (as implemented): while `buffering` is true, the position and the Up-next countdown don't move locally, and the header reads BUFFERING whatever `st` is: `"playing"`, or `"paused"` for a stream parked for a reload or waiting for the download (§5). The exception is `"ended"`, which reads ENDED with Watch again. A parked stream's Play button retries at once, as on the PC. The phone never offers Watch again for a rebuffering stream, because JawnPlay never reports `"ended"` then. A stream the user paused while JawnPlay's Buffering… overlay is up also reads BUFFERING, since that is what `buffering` says. (A review note proposed a buffering spinner over the transport; the app shows the header and the frozen position instead.)
- **Preparing over an ended file:** while `preparing` is true and `st` is `"ended"`, what has ended is the outgoing episode under the PC's "Preparing stream…". JawnPlay leaves a seek there as a no-op (ok, §4), and `play` would replay the outgoing file unseen under the overlay, as Space and Home do on the PC. So the phone shows the Preparing card with Cancel and disables Watch again, ±10 s and the seek bar for the outgoing file (prev/next follow the snapshot as usual). They come back once `preparing` clears. Preparing over a file that is still playing or paused leaves its controls alone.
- **Failed `last_op`** (a queued command of this phone's that didn't run): `err == "dialog"` → snackbar "JawnPlay has a dialog open on the PC: <msg>" (msg is the bare title). The banner itself follows `state.modal`, which the same snapshot carries while the dialog is still open. Other codes are shown like an immediate refusal of that code. With no `err` (a JawnPlay from before it), the msg is shown. (A review note said to show a `dialog` msg as is; JawnPlay now sends the bare title instead, see §5.)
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
| `unknown_cmd` | snackbar "Update JawnPlay on the PC to use that." (the API's msg is not shown) |
| `unavailable` | Card "Phone control isn't working in JawnPlay" / "Restart JawnPlay on the PC.", with no [Open JawnPlay]: JawnPlay is already open, so `launch` would only raise its window, and the bridge refuses it with `unavailable` and starts nothing (§3). Not counted as `busy`. Polling carries on, so the card clears by itself once JawnPlay restarts (`starting`, then `ready`). A `launch` reply with `unavailable` replaces "Starting JawnPlay…" at once, with no snackbar. The bridge's msg is not shown. The volume rocker stays on the PC's volume (it drives JawnPlay only while `ready`). |
