# JawnRemote × JawnPlay: what it would take

*Investigation, 2026-11-13. Nothing was implemented then; since, P1, P1.5 and P2 have been (the wire contract is [JAWNPLAY_PROTOCOL.md](JAWNPLAY_PROTOCOL.md); P2 is its §7). References: `JR:` = this repo, `JP:` = `C:/gd/browser_app`.*

## TL;DR

- **Yes, have JawnPlay expose an API, but bind it to loopback only and let JawnRemote's server proxy it.**
  - JawnPlay gets a small `QTcpServer` on `127.0.0.1` with a random port and a per-launch token. It runs on the Qt GUI thread and calls the same handlers its SMTC media keys and keyboard shortcuts already use.
  - JawnRemote's server forwards one new message type, `{"t":"jp",…}`, behind the existing PIN, on port 8770 under its existing firewall rule.
  - The phone gets a **JawnPlay screen** that polls a ~400-byte state snapshot about once a second.
- **Why not have the phone talk to JawnPlay directly?**
  - JawnPlay installs per-user with no UAC and no firewall section (`JP: build/jawnplay.iss:25-68`), and portable or self-updated copies never run an installer. So it can't open a LAN port.
  - JawnRemote already has the firewalled port, the PIN, lockout and discovery.
- **The bridge forwards payloads unread; it doesn't translate them.** JawnPlay owns the command schema. JawnRemote's server, which only updates through an admin reinstall with no updater, handles only the envelope, presence, launch and timeouts. New JawnPlay features then ship through JawnPlay's self-updater plus the app.
- **First useful ship (P1, now-playing remote): about 2,700 LOC including tests, ~9–10 dev-days.** It covers:
  - what's playing, a seek bar, ±10 s, previous/next episode
  - player volume 0–150% (the phone's volume rocker too), mute, subs/audio cycling
  - fullscreen, Skip intro, Up-next Play now/Cancel, Continue watching, Open JawnPlay
- **Everything else:**
  - P2: library and episode picking, plus a JawnPlay tab in the browser remote (**implemented**, with the JawnPlay-aware Media panel; see "Picking something to watch (P2)" below)
  - P3: posters, downloads, add-magnet, track picker, sleep timer
  - P4: push updates, share-sheet magnets
  - About 7,000–7,500 LOC and 30–34 dev-days in total, plus calendar time for Play review and for users reinstalling the server.
- **Zero code today:** the Media panel's ⏯ ⏮ ⏭ probably already drive JawnPlay through Windows media controls (SMTC). It's untested end to end, with no feedback or seek, and Windows may send the keys to whichever app it considers the active player.

## What already works today (zero code)

| Path | What works | Limits |
|---|---|---|
| App Media panel / browser Media tab send `VK_MEDIA_*` (`JR: server/input_win.py:210-212`). JawnPlay's SMTC wiring handles them (`JP: torrentdeck/ui/main_window.py:369-384`). | Play/pause, next/prev episode, Stop (app only; it pauses). Works with JawnPlay minimized or unfocused. | **Not verified end to end. Worth a 10-second try.** Windows sends the keys to whichever media session it considers current (a browser tab or Spotify can win). Next/prev do nothing for movies (`main_window.py:1755, 1772`). Play on a finished video restarts it at 0:00. No title, position or seek. Does nothing if winrt SMTC failed to load. |
| Volume buttons and the phone's volume rocker | Windows master volume | Not JawnPlay's 0–150% player volume. |
| Keyboard screen with JawnPlay in the foreground (Space, ←/→, M, V/B, F, E/R, S…) | Most player functions | The library list, grid and filter swallow Space, letters and arrows (`JP: ui/library_widgets.py:33-118`, `library_grid.py:871-979`), and focus probably starts there. A background JawnRemote can't reliably bring JawnPlay to the front. Doesn't work while the PC is locked. |
| Trackpad + Quick View | Everything is reachable by clicking (the ⋯ menu, the seek bar, the library) | Works, but it's driving a desktop UI from a phone. |
| Apps quick-launch with JawnPlay's **full exe path** | Starts JawnPlay | There's no App Paths entry, so "JawnPlay" won't resolve by name. A launch from the tray may only flash the taskbar button. |

## Recommended architecture

```
 PHONE (Flutter)                           WINDOWS PC (same user, same session)
 +--------------------------+ LAN TCP 8770  +---------------------------------------------+
 | RemoteScreen             | PIN, lockout, | JawnRemoteServer.exe                        |
 |  Media panel [JawnPlay >]| LAN-only      |  Handler thread (one per phone)             |
 | JawnPlayScreen           |---{t:"jp"}--->|   dispatch: t=="jp" -> JpWorker.submit()    |
 |  1 poll in flight, ~1 Hz |<--{t:"jp",ok, |   (read loop never blocks on JawnPlay)      |
 |  optimistic UI           |    state}-----|  JpWorker: control lane + bulk lane         |
 |  latest-value-wins for   |               |   latest-wins coalescing of vol/seek        |
 |  sliders / rocker        |               |   jawnplay_bridge.call(): sidecar, pid+image|
 +--------------------------+               |   check, token, exp, 1.5 s timeout, launch  |
   browser /ws (P2) ----------------------->|  winfocus.bring_to_front(hwnd)  (P1.5)      |
                                            +----------------------+----------------------+
       %LOCALAPPDATA%\jawnplay\jawnplay\remote.json                | 127.0.0.1:<ephemeral>
       {api,state,phase,port,token,pid,image,exe,ver}              | 1 JSON line in, 1 out, close
                                            +----------------------v----------------------+
                                            | JawnPlay.exe  (Qt GUI thread)               |
                                            |  RemoteApi(QObject) + QTcpServer(LocalHost) |
                                            |   JSON -> token -> exp -> closing -> modal  |
                                            |   policy -> command table -> reply+flush -> |
                                            |   (deferred commands run after the flush)   |
                                            |  -> PlayerPane / MainWindow / WatchPane /   |
                                            |     FullscreenController public methods     |
                                            +---------------------------------------------+
 Unchanged: media keys -> VK_MEDIA_* -> Windows SMTC -> JawnPlay SMTCManager
```

| Concern | Design |
|---|---|
| **JawnPlay side** | New `torrentdeck/remote_api.py`: a `RemoteApi(QObject)` that owns a `QTcpServer` bound to `QHostAddress.LocalHost`. It runs on the GUI thread, like the existing single-instance `QLocalServer` (`JP: single_instance.py:258-333`), so nothing is marshalled across threads; PlayerPane, `keep_awake` and QbitClient all require the GUI thread. `QtNetwork.pyd` is already in the frozen bundle, so the spec doesn't change. The command table is built in `MainWindow` (at the end of `__init__`, after `_fullscreen` exists) and wraps the SMTC/shortcut handlers. |
| **Discovery + auth** | Sidecar `%LOCALAPPDATA%\jawnplay\jawnplay\remote.json`, next to `config.toml`, written atomically. States: `starting`, then `ready` (port + token), then `stopped` (port 0, `exe` kept so JawnRemote can launch it). `phase` (`waiting_qbit` / `needs_user`) tells the phone whether JawnPlay is just waiting for qBittorrent or needs someone at the PC. The token is `secrets.token_urlsafe(24)`, new every launch. It's popped from the request before anything can log it, because the log redaction only matches `token=`, not JSON. `image` comes from `QueryFullProcessImageNameW` on JawnPlay's own pid, **not** `sys.executable`: in a venv, `python.exe` is only a redirector, so `sys.executable` breaks dev runs. |
| **Bridge** | New `server/jawnplay_bridge.py`, stdlib + ctypes only. Before connecting it checks that the sidecar's pid is alive and its image matches. This matters because a refused loopback connect takes about 2.05 s on Windows (measured), so a crashed JawnPlay would otherwise look "busy" forever. Each request uses a 1.5 s socket timeout. The bridge stamps `exp = now + 1.0` and JawnPlay drops expired requests, so a command the bridge has given up on can't run later and get double-fired by a retap. |
| **Never block the phone's input** | Today `dispatch` runs inline in a serial read loop (`JR: server/server.py:192-203`), and the app declares the link dead after 9 s. So `t:"jp"` goes onto a per-phone `JpWorker` and `dispatch` returns `None`. There are two lanes: **control** (in order, with latest-wins replacement of queued `vol_set`/`seek_to`) and **bulk** (posters, library). The bulk lane goes in now so P3 needs no server release. This holds while each bulk reply stays under 1 MB, e.g. one base64 w342 poster per request. Larger payloads need a non-blocking outbound writer per connection first, which means a server release. Replies go through the already-locked `Handler.send`; the worker checks `_closed` first and catches `ValueError` as well as `OSError`. |
| **Modal dialogs on the PC** | If `QApplication.activeModalWidget()` (or `modalWindow()`, to cover native file dialogs) is set: `state` still answers and reports `modal:"<title>"`, and transport commands still run (as SMTC already does). Commands that load media or change the window get `err:"dialog"`. Commands that load media or call qBittorrent are **deferred**: JawnPlay writes and flushes the `queued:true` reply first, then runs the command via `QTimer.singleShot(0, self, …)`. The command's outcome shows up later as `last_op` in the snapshot. |
| **Startup / shutdown** | `write_starting()` right after `guard.listen` (`JP: main.py:448`). `start_remote_api()` after `window.show()`, so the many `MainWindow` constructions in tests and the build self-test never bind a port. `stop()` in `closeEvent` before `_player.shutdown()` (Qt 6.11's `QApplication.quit()` does run `closeEvent`, verified). `write_stopped()` only if the sidecar pid is ours, called before `guard.release()` so it can't clobber a relaunched successor. |
| **Launching JawnPlay** | Resolve the exe from the sidecar `exe`, then the `{A4E2C3E1-…}_is1` Uninstall key under HKCU and HKLM, then `%LOCALAPPDATA%\Programs\JawnPlay\JawnPlay.exe`. Require the basename `JawnPlay.exe`. If JawnRemote is elevated, launch through Explorer (non-elevated); otherwise one tap would start a user-writable exe path with admin rights. Not elevated, it opens the exe with ShellExecute (`os.startfile`, Windows' prompts included), on a thread of its own: an internet-zone exe's security prompt holds that call until someone answers at the PC, and the phone's lane must not wait on it. (As implemented: `launch` waits up to 1 s for the outcome, then replies ok; see JAWNPLAY_PROTOCOL.md §3.) |
| **Showing it on the TV (P1.5)** | **Implemented** (contract: JAWNPLAY_PROTOCOL.md §3 "Bridge follow-up: `present`", §4 `present`, §6 "Showing it on the TV"). A JawnPlay `present` command un-minimizes the window (clearing only the Minimized bit, so maximized/fullscreen come back as they were), raises it and the modal dialog over it, optionally enters fullscreen (or, while a stream prepares, once it starts playing, if JawnPlay is still the active window then), and returns the `hwnd` to bring forward plus its `pid`. The bridge checks the hwnd belongs to the sidecar's pid, then `winfocus.bring_to_front_async(hwnd, pid, timeout=1.0)` runs on its own short-lived thread, one at a time, with the ladder the spike measured: `ShowWindowAsync(SW_RESTORE)` only if minimized → already in front? → **one zero-length `SendInput` mouse move, then `SetForegroundWindow`** (11/11 under the emulated lock, 5–13 ms, no flash) → plain `SetForegroundWindow` → `AttachThreadInput` around `SetForegroundWindow` alone, skipped if the foreground app is hung or slow to answer `WM_NULL`. The Alt-tap rung exists but is off and unused. Success is judged only by `GetForegroundWindow()`. The phone's reply gains `front` (and `front_why`: refused / locked / gone / error). Nothing waits on JawnPlay's GUI thread (posted restore and raise). |
| **Picking something to watch (P2)** | **Implemented** (contract: JAWNPLAY_PROTOCOL.md §7). JawnPlay's new Qt-free `torrentdeck/remote_views.py` turns the library into items: every season card of a show (TV with a parsed season, by normalized title, split by year only for remakes) becomes one show item; any other card is an item of its own. Items and episodes are named by opaque ids, `c_`/`e_` + 16 hex of an HMAC-SHA256 with a per-install salt in JawnPlay's `state.ini`, so no path, file name or hash leaves the PC and the ids survive restarts. `library {since, offset, rev}` and `episodes {k, since}` are queries on the **bulk lane**, allowed under a PC dialog; the list is paged at 256 KB. `play_item`, `play_ep` and `start_over` are deferred like `next` (refused with `dialog` under a modal, `not_found` / `not_downloaded` in the PC's own words) and run the PC's own handlers. The snapshot's content-derived `lib_rev` lets clients keep their list and refetch only on a change; the snapshot never builds the library (a background build in ≤ 8 ms turns does), so `lib_rev` trails a change by about one poll. The phone gets Library and Episodes screens (chips, search, markers; tap plays, long-press Start over; the P1.5 present after a start), and the Media panel's transport buttons drive JawnPlay while it plays (decision 6; volume and mute stay the PC's keys). The browser remote gets a JawnPlay tab: now playing plus a plain-text library and episodes. The bridge is unchanged. |
| **State** | Polling: one `state` request in flight, tagged with an `id`, about 1 Hz while the screen is open. libvlc applies pause and seek asynchronously, so the phone shows the expected state optimistically until the next poll confirms it. The snapshot is cached for about 250 ms so several phones or browsers share one computation. |

### Alternatives considered

| Option | Verdict | Why |
|---|---|---|
| Keystroke automation (focus JawnPlay, inject keys) | Rejected; stays as the zero-code fallback | Focus-stealing prevention, plus focus traps in the library list, grid, filter, browse window, modals and ⋯ menu. No readback. Doesn't work while the PC is locked. |
| Reuse JawnPlay's single-instance pipe | Rejected | Every connection raises the window and the payload is never read (`JP: single_instance.py:295-333`). Changing that risks the relaunch hand-off. |
| JawnPlay listens on the LAN; the phone connects directly | Rejected | Needs a firewall rule, which needs UAC, and a second pairing and discovery system. |
| JawnRemote reads JawnPlay's SMTC session (GSMTC / `Windows.Media.Control`) | Rejected | Adds winrt dependencies to the stdlib-only server. JawnPlay publishes no timeline, so there's no seek. No library. |
| JawnRemote calls qBittorrent's Web API directly | Rejected | Bypasses StreamCoordinator's force-start bookkeeping and "pause all skips the streamed torrent" (`JP: main_window.py:696-731`). Would read JawnPlay's qBit password. |
| Read or write `position.json` / `watched.json` from outside JawnPlay | Rejected | JawnPlay's in-memory stores are authoritative and rewrite those files wholesale. |
| `QWebSocketServer` / `QtHttpServer` in JawnPlay | Rejected | Neither Python binding is in the frozen bundle, and PySide6 is unpinned (`>=6.6`). |
| A bridge that translates or whitelists commands | Rejected | Every new JawnPlay feature would need an admin-installer server release. |
| Push/subscribe in v1 | Deferred to P4 | A 1 Hz, ~400 B poll is invisible on a LAN. Push needs a persistent upstream connection, fan-out, a WS write lock and re-subscribe. |
| A heavyweight "JawnPlay Link" (threaded server, executor, big presence state machine) | Rejected for now | About 10,900 LOC and 40+ days. Its only real gain over the timeout + `busy` approach is answering while JawnPlay's GUI thread is blocked. |

## Protocol sketch

**Phone ↔ JawnRemote** (existing TCP 8770 after hello/PIN; the browser WebSocket uses the same frames from P2)

```jsonc
// welcome gains caps on both paths (server.py:296-298, web_remote.py:235-236); old apps ignore it
{"t":"welcome","ok":true,"server":"JAWNPC","app":"JawnRemote","v":1,"mac":"…","caps":{"jp":1}}

{"t":"jp","id":41,"cmd":"state"}                  // poll; one in flight; id echoed
{"t":"jp","cmd":"play"} {"t":"jp","cmd":"pause"}  // app never sends "toggle" (retaps can't undo)
{"t":"jp","cmd":"seek_by","ms":-10000}
{"t":"jp","cmd":"seek_to","ms":754000}            // slider release only
{"t":"jp","cmd":"vol_by","d":5}                   // buttons and rocker (deltas accumulated)
{"t":"jp","cmd":"vol_set","v":120,"quiet":true}   // slider drag, latest-wins; final one quiet:false
{"cmd":"mute"} {"cmd":"next"} {"cmd":"prev"} {"cmd":"cycle_sub"} {"cmd":"cycle_audio"}
{"cmd":"fullscreen"} {"cmd":"skip_intro"} {"cmd":"upnext_play"} {"cmd":"upnext_cancel"}
{"cmd":"play_continue"} {"cmd":"cancel_stream"}
{"t":"jp","cmd":"launch"}                         // handled by JawnRemote, never forwarded
{"t":"jp","cmd":"present","fs":true}              // P1.5
{"t":"jp","lane":"bulk","cmd":"poster","k":"c_9f2…"}  // P3, bulk lane

// server -> phone
{"t":"jp","id":41,"cmd":"state","ok":true,"state":{
  "api":1,"ver":"0.6.0","st":"playing",           // idle|playing|paused|ended
  "title":"Severance","ep":"S02E05 · Trojan's Horse",
  "pos":754000,"dur":2950000,"rate":1.0,"vol":80,"muted":false,
  "fs":false,"streaming":false,"preparing":false,"prev":true,"next":true,"intro":false,
  "upnext":null,     // {"label":"S02E06 · Attila","left_ms":8200}  (media time: freezes while paused)
  "modal":null,      // "Add torrent" while a PC dialog is open
  "cont":null,       // "Continue · Severance S02E05 · 12:34" when idle
  "last_op":null}}   // {"id":7,"ok":false,"msg":"Already in qBittorrent"} for deferred commands
{"t":"jp","cmd":"next","ok":false,"err":"dialog","msg":"Add torrent"}
{"t":"jp","cmd":"seek_to","ok":false,"err":"not_downloaded","msg":"ready up to 31:20"}
```

**JawnRemote ↔ JawnPlay** (127.0.0.1, port from the sidecar, one request per connection)

```jsonc
JR -> JP: {"token":"…","exp":1763049723.4,"cmd":"seek_to","ms":754000}\n
JP -> JR: {"ok":true,"state":{…}}\n   then close
          {"ok":false,"err":"auth|expired|closing|dialog|unknown_cmd|bad_args|not_ready|not_downloaded|error","msg":"…"}
```

| Status | Detected by | What the phone shows |
|---|---|---|
| no `caps.jp` | phone | "Update JawnRemote on your PC" |
| `not_installed` / `not_running` | bridge | "Open JawnPlay once on this PC" / **[Open JawnPlay]** |
| `old` | bridge: the exact computed pipe name `JawnPlay.Desktop-<sha1>` exists but there's no live sidecar | "Update JawnPlay to use phone control" (media keys still work) |
| `starting` | sidecar `phase:waiting_qbit` | "Starting JawnPlay…" |
| `attention` | sidecar `phase:needs_user`, or `starting` for more than ~75 s | "JawnPlay needs you on the PC" + **[See PC screen]** (Quick View) |
| `unavailable` | bridge: a `stopped` sidecar with `phase:unavailable` whose pid is alive and whose image matches (JawnPlay runs on, but its phone control couldn't start) | "Phone control isn't working in JawnPlay. Restart JawnPlay on the PC." (no Open button) |
| `busy` / `expired` | bridge timeout, full queue | Keep the last state. Show a "PC is busy / qBittorrent not responding" banner after several in a row. |
| `unknown_cmd` | older JawnPlay | Hide that control |

Versioning: API 1 only ever gains things. `api` and `ver` ride in every snapshot.

## Changes by repo (P1 unless noted)

**JawnPlay (`C:/gd/browser_app`)**

| File | Change | ~LOC |
|---|---|---|
| `torrentdeck/remote_api.py` (new) | `RemoteApi`: listen, token, sidecar (`write_starting/ready/stopped`), own-image lookup via ctypes. Per socket: 64 KB line cap and a 5 s first-line timer. Pipeline: JSON → pop token → `compare_digest` → exp → closing → modal policy → table → reply + `flush` → deferred run. | 330 |
| `torrentdeck/ui/player_panel.py` | `play()` (public `_start_playback`, clears the sleep latch). Refactor `seek_relative`'s tail into `_seek_to`; `seek_to_ms` (needs length > 0; streaming refusal returns its "ready up to" text). `set_volume(v, toast)`. Getters: `is_playing/is_ended/is_muted/intro_skip_visible/up_next_info/now_playing_names`. `cancel_stream()`. | 140 |
| `torrentdeck/ui/main_window.py` | Build the command table (about 20 entries over existing handlers). `_remote_state()` takes `next` from `_up_next_target()` and `prev` from a side-effect-free `locate_episode`. Don't use `_resolve_active_parent`: it writes state and logs. `start_remote_api()`; stop in `closeEvent`. | 180 |
| `torrentdeck/ui/fullscreen.py` | Public `wake()` so remote commands show the TV overlay (it wakes only on real input today, `fullscreen.py:229-265`). | 6 |
| `torrentdeck/ui/watch_pane.py` | `continue_offer()` / `play_continue()` (same logic as the Continue bar, `:2853`, `:2934-2945`). | 25 |
| `main.py`, `paths.py`, `self_test.py` | Sidecar lifecycle and startup `phase` writes. `remote_api_path()`. Add to `STARTUP_MODULES`. | 35 |
| `tests/test_remote_api.py` (new) + `test_main_window.py` | Bad token, non-JSON first line, expired, closing, modal (`state` ok / `next` refused), deferred command blocks for 2 s but `queued` arrives fast, unknown/bad args, sidecar lifecycle, no token in logs, prev/next at series ends. | 380 |
| **P1.5** `main_window.py`, `remote_api.py` | **Done.** `present` command (`_remote_present`, `_raise_for_remote`, the hwnd choice incl. `GetLastActivePopup` for native dialogs, the stream-start fullscreen one-shot); immediate commands may return reply fields of their own. Tests: `PresentTests`, deferred-ordering test. | ~230 (+330 tests) |
| **P2** `torrentdeck/remote_views.py` (new) + wrappers | **Done.** Library and episode serializers using `library_model` helpers. Opaque `c_`/`e_` ids (no disk paths leave the PC), resolved against the library at request time (§7.2). Deferred `play_item`/`play_ep`/`start_over` (the P1 `play` name was taken). A content-derived `lib_rev` (blake2b over what the replies would carry) in place of a structural counter, so a restart keeps it. As built: `remote_views.py` (~1,000 lines: grouping, targets, wording, paging, a per-card memo and a stepwise build), `main_window.py` (command table, salt, the memoized build that the snapshot runs in the background in ≤ 8 ms turns while requests build on demand), `continue_target.card_play_target`, `WatchPane.activate`/`pinned_keys`/`metadata_source`/`sort_label`/`metadata_revision`, store `revision` counters, `MetadataStore.revision`, a `str` `Arg` and `not_found` in `remote_api.py`. Tests: `tests/test_remote_views.py`, `tests/test_remote_library.py`, additions to `tests/test_remote_api.py`. | 400 planned; as built ~1,500 (+~2,000 tests) |
| **P3** | `poster` (bulk lane, base64 w342 JPEGs). `downloads` from the pane's cached poll. `dl_pause/dl_resume`, and a non-modal `add` (deferred, `last_op`). `tracks/set_track`. `sleep`. **Never remove/delete.** | 550 |
| **P4** | `subscribe` (persistent socket, diffed snapshots) | 260 |

**JawnRemote server (`server/`)**. Server updates mean an admin reinstall and there's no updater, so **ship as much as possible in the first server release.**

| File | Change | ~LOC |
|---|---|---|
| `server/jawnplay_bridge.py` (new) | Sidecar read, pid/image check, exact pipe name for `old`, exe resolution (HKCU+HKLM), safe launch when elevated, `call()`, `JpWorker` with control + bulk lanes, latest-wins coalescing, drain on stop, envelope `{**reply,'t':'jp',…}` so a reply field can't override routing keys. All OS lookups are injectable for tests. | 300 |
| `server/server.py` | `if t == "jp": worker.submit(msg); return None` after the auth gate (`:301`). `caps` in the welcome. Stop the worker in `handle()`'s `finally`. | 15 |
| `server/web_remote.py` | `caps` in the WS welcome. Take `handler._wlock` in `_ws_send_frame` (currently unlocked, `:162-175`). A `jp` branch in `_ws_loop` plus worker teardown in its `finally`. Ship the plumbing in P1; the UI tab is P2. | 40 |
| `server/winfocus.py` (new) | **Done (P1.5)**, with the `present` interception in `jawnplay_bridge.py` (`_present`, `front`/`front_why`). `bring_to_front(hwnd, pid)` + `bring_to_front_async` (single-flight, bounded), the spike's input-first ladder, every OS call injectable (`OS_HOOKS`); `server/test_winfocus.py`. It shipped after the P1 server release, so it needs another server reinstall. | ~540 (+870 tests) |
| `server/test_jawnplay_bridge.py` (new) + `test_client.py` | The first unittest in `server/`: fake JawnPlay listener, temp LOCALAPPDATA, every OS lookup patched (the dev PC really runs JawnPlay, so an unpatched test reports `old` or launches it). | 250 |
| **P2** `server/web_remote.py` `PAGE` | **Done.** "JawnPlay" tab (shown only with `caps.jp`): now playing, slider, transport, volume, chips, Up next, Preparing with Cancel, Continue, the status states, and a plain-text library and episodes view with search, paging and `since`, one poll in flight at ~1 s only while the tab is visible, and a `present fs:true` after each start. As built after review: a sticky top bar, Back walking up the views through history entries, and a two-tap "Start over" link. The bridge needed no change (§7.8); `test_jawnplay_bridge.py` gained the bulk-lane budget tests and page-behaviour tests (headless Chrome). It needs a server reinstall to reach users. | 350 planned; as built ~765 (+~450 tests) |
| **P4** | Persistent upstream `subscribe`, fan-out to subscribed phones and browsers | 320 |

**JawnRemote app (`app/`)**

| File | Change | ~LOC |
|---|---|---|
| `lib/services/remote_client.dart` | Parse `caps`. A broadcast `Stream` for `jp` frames, kept off `notifyListeners` (otherwise RemoteScreen and the trackpad rebuild every second) like `onFileFrame`. `jp(cmd, args)` sender. | 30 |
| `lib/services/jawnplay_state.dart` (new) | A `ChangeNotifier` owned by RemoteScreen (not AppScope, so the test pump helpers don't churn). Holds the one-in-flight poll with ids, optimistic state, latest-wins slider/rocker sends, and status mapping. | 200 |
| `lib/screens/jawnplay_screen.dart` (new) | Status states (old server / not installed / old JawnPlay / not running / starting / attention / busy / PC dialog). Idle with a big **Continue** button. Playing, paused and ended views: poster-less header, interpolated slider, ⏮ −10 ⏯ +10 ⏭, volume, Subs/Audio/Fullscreen chips, Skip intro, Up-next banner, "Preparing stream…". | 750 |
| `remote_screen.dart`, `hardware_volume.dart`, `hold_repeat_button.dart` | "JawnPlay ›" row in `_MediaBar`. Rocker override (one owner of the volume channel). Extract `_HoldRepeatButton`. (As implemented: the volume −/+ buttons, on the JawnPlay screen and in the Media panel, step once on a tap and repeat while held. A screen reader sees each as one button named "Volume down" / "Volume up", whose tap steps once. The hold is not exposed to screen readers.) | 35 |
| `test/…` | FakePc protocol tests and widget tests for every state | 330 |
| **P2** | **Done.** Library screen (one list in JawnPlay's order, chips All/Shows/Movies/In progress, search on the phone, text rows with a marker), then episodes with watched/resume/downloading; tap plays, long-press for Start over; a start pops back to now-playing and sends the P1.5 present (`fs:true`, following the setting). The O(n²) `_onData` was already linear (`BytesBuilder`); the double copy is gone and tests prove it. JawnPlay-aware Media panel (transport only; volume and mute stay `VK_VOLUME_*`) that falls back to `VK_MEDIA_*` on jp errors (§7.9). As built: `services/jawnplay.dart` (poll demand, library cache keyed by PC, paging, throttles, Media panel routing), `screens/jawnplay_library_screen.dart`, `jawnplay_episodes_screen.dart`, `jawnplay_widgets.dart`, `remote_screen.dart` (owns the controller; `_MediaBar` stateful); tests in `test/jawnplay_library_test.dart` and `features_test.dart`. | 750 planned; as built ~2,350 (+~1,750 tests) |
| **P3** | Poster grid with an LRU, a downloads screen (reuses the `_TransferCard` layout) + paste-magnet, track and sleep-timer sheets | 850 |
| **P4** | Android share sheet / `magnet:` intent → pick PC → connect → `add` | 510 |

## Phased rollout

| Phase | Scope | User value | ~LOC | ~Dev-days |
|---|---|---|---|---|
| **P0** | Try the Media panel against JawnPlay. Add JawnPlay to Apps by full exe path. | Basic transport today (if SMTC routing cooperates) | 0 | 0.25 |
| **P1: Now-playing remote** | Everything in the P1 rows above, plus docs, site, privacy and changelog updates | See what's playing, scrub, skip, episode prev/next, player volume via the rocker, subs/audio, fullscreen, skip intro, Up next, Continue, Open JawnPlay. Works without focus and regardless of which app owns the media keys. | ~2,700 (40% tests) | 9–10 |
| **P1.5: Show it on the TV** | **Implemented.** `present` + `winfocus` (spike on Windows 11 26200: 118 trials, minimized / behind / fullscreen / busy foreground app; Windows 10 untested), the phone's automatic presents (Settings switch, default on) and a Show on TV chip | Playback started from the phone actually appears full-screen, on the display JawnPlay's window is on (picking the TV display stays P4) | ~250 planned; as built ~1,030 (JawnPlay ~230, server ~540, app ~260) + ~1,700 tests | 1.5 |
| **P2: Pick something to watch** | **Implemented.** Library and episodes, browser-remote JawnPlay tab, JawnPlay-aware Media panel (contract: JAWNPLAY_PROTOCOL.md §7). Covered end to end by e2e scenarios 27–36 (real JawnPlay offscreen, real server and bridge, TCP and WebSocket): 36/36 passing, run three times, and again 36/36 twice after the two review decisions (§7.7 option (b), §7.9 option (C)). | Choose any show, season or episode from the couch. iPhone and guest users get it via the browser with nothing to install. | ~1,500 planned; contract estimate ~2,100 + ~1,300 tests; as built roughly 4,600 + 4,200 tests (counted from the uncommitted diffs, which also hold P1.5's smaller share) | 6 planned; 7–8 estimated |
| **P3: Posters, downloads, ⋯-menu** | Poster grid, downloads list, pause/resume, add magnet, track picker, sleep timer | The full "TV app" feel; queue the next show from the couch | ~1,600 | 8 |
| **P4 (optional)** | Push updates, share-sheet magnets, lock-screen banner, pick the TV monitor | Instant updates; "Share magnet → JawnRemote" from any app | ~1,400 | 7 |

**Totals:** about 11 dev-days to a first good ship (P1 + P1.5), about 25 through P3, and about 32 with everything (~7,400 LOC). Add roughly 1 day per release round: JawnPlay, the server installer and the Play build are three separate pipelines. Play review and users reinstalling the server add calendar time on top of dev time.

**Release order:** JawnPlay 0.6 first (its API is dormant on its own), then the JawnRemote server (with the bridge, lanes, `winfocus` and WS plumbing all in one reinstall), then the app.

## Risks & mitigations

| Risk | Mitigation |
|---|---|
| JawnPlay's GUI thread stalls. Each qBit call can block up to ~5 s plus a retry, a stream start chains up to 5 calls, and the 2.5 s library poll also runs on the GUI thread. | 1.5 s timeout → `busy`; `exp` 0.5 s inside the timeout; explicit `play`/`pause` (no `toggle`) so a retap can't undo; reply flushed before deferred work; a banner after repeated `busy`. |
| Commands run inside nested event loops (a dialog or ⋯ menu open on the PC that the phone user can't see) | Modal policy: transport only, media-loading commands get `dialog` + title. Close popups before deferred commands. Also check `modalWindow()` for native file dialogs (needs a manual test). |
| Phone starts playback while JawnPlay is minimized or behind other windows: you get audio only | P1.5 `present` + `winfocus` (implemented). Fallback hint on `front:false`: "Couldn't bring JawnPlay to the front. Click it on the PC's taskbar." (or "The PC is locked…" for `front_why:"locked"`). Untested: Windows 10, the real default lock's idle timeout (the spike emulated the lock), an elevated server, an elevated or exclusive-fullscreen app in front, multiple monitors. |
| Stale sidecar after a crash or kill | pid-alive + image check before every connect; `auth` or EOF → `not_running`. |
| Elevated JawnRemote launching a user-writable exe path | Basename check; launch through Explorer when elevated. |
| Local attack surface (other processes, browser CSRF/DNS rebinding to localhost) | Loopback only, per-launch token, `compare_digest`, a non-JSON first line closes the socket, token never logged. Same-user processes can already inject input, so this adds no new privilege. |
| LAN posture: a 4-digit PIN over cleartext now also guards library titles and downloads | Same model as today, where PIN access already means full PC control. Add-magnet is your call; remove/delete is never exposed. |
| Version skew across three update channels | `caps.jp`, `api`/`ver` in snapshots, `unknown_cmd` hides controls, `old` / `not_installed` states. |
| Seeking a streaming file past what's downloaded, or onto the very end (triggers auto-advance) | `seek_to_ms` shares the 500 ms end-snap and the `not_downloaded` refusal. |
| Toast spam and a hidden fullscreen overlay | Seek only on release, quiet volume drags, `FullscreenController.wake()`. |
| PC locked or display asleep | Control keeps working; the TV shows the lock screen. Documented; P4 banner. |
| (P2) Building the library for the phone on JawnPlay's GUI thread: a cold build is ~0.7 s for 1,000 cards / 20,000 episodes, and the snapshot runs on every poll | The snapshot never builds. A changed library is built in the background in ≤ 8 ms turns (a JawnPlay no client polls never builds it); `library`/`episodes` build on demand within the bulk lane's 5 s. Steady state while a client polls: ~20 ms of CPU per 2.5 s watch-pane rebuild at 1,000 cards, off the request path. The playing file's position saves start no rebuild (§7.7 option (b)). Measured on synthetic libraries, not yet on the dev PC's real one. |
| (P2) A library reply too big for the bridge's 1 MB cap, or stalling the phone's link | Pages of 256 KB (≈ 1,500 items each), JawnPlay's episodes lists refused over 900 KB; e2e scenario 35 pages 2,602 items through the real server. |
| (P2) Library ids leaking what's on the PC | Ids are HMAC-SHA256 of keys with a per-install salt (never logged or sent); replies carry only the PC's display names. The e2e harness checks no path, file name, card key, torrent hash or salt goes out or into a log. |

## Decisions for you (recommended default in bold)

1. **Entry point:** a **"JawnPlay ›" row in the Media panel**, or a 10th feature tile. The nine-cell bar doesn't scroll, so a tile narrows every other cell. *Changed 2026-11-29 (app 1.15.2): JawnPlay has its own feature tile, the bar moved to the bottom of the remote for one-handed reach, and the Media panel keeps only a one-line cue while its transport is routed.*
2. **Show the JawnPlay entry when JawnPlay isn't installed?** **Yes, with a "Get JawnPlay" card.** It doubles as promotion. Hiding it until JawnPlay has been seen is the alternative.
3. **Always-on API or a toggle?** **Always on** (loopback + token + PIN). Optionally add "Allow control from JawnRemote" in JawnPlay's File menu (~30 LOC).
4. **When the phone starts playback, should JawnPlay jump to the front and go fullscreen?** **Yes** (P1.5, implemented, with a phone setting to turn it off). Is an Alt-tap fallback acceptable if the clean foreground calls fail? Answered by the spike: **not needed**. A zero-length mouse move does the same job without a key, so the Alt-tap rung is off.
5. **Volume rocker on JawnPlay screens:** **JawnPlay player volume (0–150%)**, or Windows volume.
6. **Media panel buttons go to JawnPlay while it's playing** (P2): **yes, only while `st:"playing"`**, falling back to media keys on error. **Implemented** as refined in JAWNPLAY_PROTOCOL.md §7.9: it also keeps routing ⏯ while the panel's own routed pause holds JawnPlay paused; `dialog`, `not_downloaded` and `nothing` show a snackbar instead of a media key; ⏮/⏭ send the key directly when the snapshot says there is no previous/next; the panel never sends `present`. **Volume and mute: decided, option (C), implemented** (JAWNPLAY_PROTOCOL.md §7.9): the panel routes transport only (⏯ with the sticky pause, ⏮/⏭); volume −/+ and mute always send the Windows media keys, as before P2, even while JawnPlay plays, with their plain labels. The routed cue reads "Play, pause and skip control JawnPlay". `panelVolBy`/`panelMute` are gone; the JawnPlay screen's own volume controls and rocker override are unchanged.
   Also from the P2 review, **`lib_rev` churn during playback: decided, option (b), implemented** (JAWNPLAY_PROTOCOL.md §7.7): while a file plays or is paused, its own saved position is left out of the library's wording (a show's play "Resume S02E04", a film's "Resume" and a sub without the timecode), its episode row (`now`, no `resume`) and every rev, so position saves no longer change `lib_rev` and an open Library screen refetches nothing during steady playback. Once playback stops, ends or moves on, the saved point is folded back in and the rev changes once. Other changes (download steps, watched marks, library edits) still change it. The live file is the one the player saves (under "Preparing stream…", the outgoing file, which plays on). Still the lead's to confirm: it reads as in progress from its first second, so a fresh episode says "Resume S02E05" where the PC card says "Play S02E05" until 1:00.
7. **Downloads from the phone** (P3): **add-magnet + pause/resume, never delete.** Show the tracker disclaimer once? **Yes.**
8. **Posters** (P3): **base64 over the bulk lane** (no extra server release), or an authenticated HTTP route (scales better, needs a server release).
9. **Push updates** (P4): **keep polling** unless the ≤1 s lag bothers you.

## Key code references

- `JP: torrentdeck/ui/main_window.py:362-385`: SMTC wiring. The remote command table reuses these handlers.
- `JP: torrentdeck/single_instance.py:258-333`: GUI-thread `QLocalServer` template; why the pipe can't be reused (any connect = come to front).
- `JP: torrentdeck/ui/player_panel.py:2675-2736, 2797-2829, 3832-3862`: toggle/pause/`_start_playback`, `seek_relative` end-snap, the undownloaded-seek refusal.
- `JP: torrentdeck/ui/player_panel.py:808-834`: `play_file`'s modal `QMessageBox` (why media-loading commands are deferred).
- `JP: torrentdeck/ui/main_window.py:1227-1240, 1752-1801`: `_play_episode_at` → `StreamCoordinator.begin` (sync qBit); next/prev and `_up_next_target`.
- `JP: torrentdeck/ui/watch_pane.py:832-850, 1861-1882, 2853, 2934-2945`: `all_watchables`/`get_watchable`, `_activate`, Continue target.
- `JP: torrentdeck/watchables.py:98-144, 749-835`: Qt-free `Watchable` model, `find_watchable`, `locate_episode`.
- `JP: torrentdeck/ui/fullscreen.py:229-265`: the overlay wakes only on real input.
- `JP: main.py:96-101, 363-376, 443-483`: qBit startup waits, the "closing" rule, startup order.
- [`JR: server/server.py:142-149, 192-203, 267-302`](server/server.py:142): locked `send`, serial read loop, auth gate and welcome.
- [`JR: server/web_remote.py:162-178, 181-276`](server/web_remote.py:162): unlocked WS writes, the separate WS dispatcher.
- [`JR: app/lib/services/remote_client.dart:37, 80-81, 186-221`](app/lib/services/remote_client.dart:37): `onFileFrame` pattern, 9 s dead-link check, O(n²) `_onData`, welcome parsing.
- [`JR: app/lib/screens/remote_screen.dart:52-54, 629-714`](app/lib/screens/remote_screen.dart:52): rocker wiring, `_MediaBar`, `_HoldRepeatButton`.
