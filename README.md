# JawnRemote

Turn your phone — or any device with a web browser — into a **mouse, keyboard, and
remote control** for a Windows PC over your local Wi-Fi.

**Free. No ads, no accounts, no cloud.** Everything stays on your network: the phone
talks straight to a tiny server on your PC, PIN-protected, and nothing ever leaves
your LAN. It's built to be firewall-friendly: the open port is scoped to your own
subnet, so it works even on a "Public" Wi-Fi profile — a common reason phone-remote
apps fail to connect on Windows 11.

![JawnRemote — a phone acting as a trackpad and keyboard for a Windows PC](webpage/demo_2x.gif)

Two ways to connect:

- **Android app** — the full-featured client (trackpad gestures, custom macros,
  file transfer, Wake-on-LAN, auto-discovery).
- **Browser remote** — open `http://<pc-ip>:8770/` on *any* device on the Wi-Fi.
  Nothing to install. Scan the QR code in the server window to connect in one tap.

---

## Features

| Feature | App | Browser |
|---|:---:|:---:|
| Trackpad (move, tap, right/middle-click, scroll, drag-select) | ✅ | ✅ |
| Full keyboard — typing, shortcuts (Ctrl+C/V…), F-keys, modifiers | ✅ | ✅ |
| Media & volume keys | ✅ | ✅ |
| Presentation controls (start, next/prev, black, end) | ✅ | ✅ |
| App launcher (your own quick-launch tiles) | ✅ | ✅ |
| Clipboard sync (push/pull text between phone and PC) | ✅ | ✅ |
| **Quick View** — pull a screenshot of the PC, pinch-to-zoom, pick a monitor | ✅ | ✅ |
| Power (lock, sleep, restart, shut down, log off) | ✅ | ✅ |
| Custom macros — buttons that fire keystrokes or launch apps | ✅ | — |
| **Gamepad** — virtual Xbox 360 controller; on-screen pad or forward a real one | ✅ | — |
| File transfer (phone ↔ PC) | ✅ | — |
| Wake-on-LAN — turn the PC on from your phone | ✅ | — |
| Auto-discovery (finds your PC on the Wi-Fi) | ✅ | — |
| Browser client — zero install, QR scan-to-connect | — | ✅ |

Nothing is stored in the cloud; Quick View screenshots are never written to disk —
they're streamed once and dropped when you close the viewer.

The **Gamepad** feature emulates an Xbox 360 controller through the ViGEmBus driver
(an optional, opt-in component the PC installer offers) — drive it with the on-screen
pad, or pair a real controller to your phone and forward it. Releasing or
disconnecting always returns the pad to neutral, so nothing stays "held."

---

## Install (end users)

Grab the latest **`JawnRemote-Server-Setup.exe`** (PC) and **`JawnRemote.apk`**
(Android) from the [**Releases**](https://github.com/GameJawnsInc/JawnRemote/releases/latest)
page — or from [jawnston.com/jawnremote](https://jawnston.com/jawnremote/).

**PC server (Windows):** run the installer. One UAC prompt, then Next → Install →
Finish. It drops a single self-contained `JawnRemoteServer.exe` (Python bundled in
— no install needed) and opens the firewall for TCP+UDP `8770`, scoped to
`localsubnet` so the port is invisible to the internet. A small window shows your
PC's address, the PIN, and live status.

**Phone:** install the APK (enable "install unknown apps" when prompted), make sure
it's on the same Wi-Fi, tap your PC under **Discovered**, and enter the PIN.

**Browser:** open `http://<pc-ip>:8770/` on any device on the network, or scan the QR
code shown in the server window. Enter the PIN and you're in.

---

## Privacy & security

- **Local-only.** The phone/browser connects directly to your PC over the LAN. There
  is no cloud service, no account, no telemetry. JawnRemote never phones home.
- **PIN handshake** on every connection, with a brute-force lockout after repeated
  bad PINs.
- **Firewall scoped to `localsubnet`** — the port is reachable from your own network
  only, not the internet.
- **Open source.** The whole thing is in this repo — read it, audit it, build it
  yourself. The PC server is ~zero-dependency Python standard library; you can run it
  straight from source with `py server/server.py` if you'd rather not run the `.exe`.
- **SmartScreen note:** the installer isn't code-signed yet, so Windows may show
  "Windows protected your PC / unknown publisher." Click **More info → Run anyway**,
  or build it yourself from source (below).

---

## How it works

| Part | Folder | Tech |
|---|---|---|
| PC server | [`server/`](server/) | Python 3 (standard library only) — injects input via the Win32 `SendInput` API; captures the screen via GDI; serves the browser client over a hand-rolled HTTP/WebSocket on the same port |
| Phone app | [`app/`](app/) | Flutter (Dart) — gesture trackpad, keyboard, and the rest |

The app speaks a tiny newline-delimited JSON protocol over TCP (PIN handshake + UDP
broadcast for auto-discovery). The browser speaks the **same** JSON schema over a
WebSocket multiplexed onto the same port, so both clients share one server with one
firewall rule.

---

## Build from source

### PC server (.exe + installer)
```
pip install pyinstaller
cd server
py -m PyInstaller --noconfirm JawnRemoteServer.spec
cd ..
"C:\Program Files (x86)\Inno Setup 6\ISCC.exe" installer\JawnRemote.iss
```
Output: `installer\Output\JawnRemote-Server-Setup.exe`. For development, run the
console server directly — no build needed:
```
cd server
py server.py            # --pin 1234 to set a PIN, --no-auth to disable auth, --port to change port
```

### Android app
```
cd app
flutter run                  # on a connected device/emulator
flutter build apk --release  # build/app/outputs/flutter-apk/app-release.apk
```
Release builds are signed with a local keystore referenced by
`app/android/key.properties` (git-ignored; create your own with `keytool`, e.g.
`storeFile=%USERPROFILE%/jawnremote-release.jks`). Debug builds need no signing.

---

## Protocol reference (TCP / WebSocket, newline-delimited JSON)

Client → server (selected):
```jsonc
{"t":"hello","pin":"0957","name":"Pixel 7"}   // first message; auth
{"t":"m","x":12,"y":-3}                        // relative mouse move
{"t":"m","x":1.25,"y":-0.5,"p":1}              // exact move, logical px (caps.mp)
{"t":"click","b":"left"}                       // b: left|right|middle
{"t":"kd","k":"shift"}  {"t":"ku","k":"shift"} // hold / release ctrl|shift|alt|win (caps.hold)
{"t":"scroll","y":-120}                        // wheel units (120 = one notch)
{"t":"text","s":"hello"}                       // type unicode text
{"t":"key","k":"enter","m":["ctrl"]}           // named key + modifiers
{"t":"power","action":"lock"}                  // lock|sleep|restart|shutdown|logoff
{"t":"launch","target":"vlc.exe","id":7}       // launch an app-list entry (id optional)
{"t":"clipset","s":"..."}  {"t":"clipget"}     // clipboard sync
{"t":"displays"}                               // list monitors
{"t":"shot","display":0}                       // screenshot (display omitted = whole desktop)
{"t":"jp","cmd":"state","id":41}               // JawnPlay: forwarded to JawnPlay on this PC
{"t":"jp","cmd":"seek_to","ms":754000}         //   (commands: JAWNPLAY_PROTOCOL.md)
{"t":"jp","cmd":"present","fs":true,"id":42}   // JawnPlay to the front (+ full screen); see below
{"t":"jp","cmd":"library","id":43,"lane":"bulk"}  // big replies: the bulk lane (library, episodes)
{"t":"jp","cmd":"play_ep","k":"e_5d1c09ab37f2e684","id":44}  // ids from those replies
{"t":"jp","cmd":"status"}  {"t":"jp","cmd":"launch"}  // answered by the server itself
```
Server → client:
```jsonc
{"t":"welcome","ok":true,"server":"JawnPC","caps":{"jp":1,"launch":1,"mp":1,"hold":1}}  // or ok:false, err:"bad_pin"
{"t":"launched","id":7,"state":"waiting"}      // how a launch with an id went (see below)
{"t":"clip","s":"..."}                         // clipboard contents
{"t":"displays","list":[{"index":0,"w":1920,"h":1080,"primary":true}, ...]}
{"t":"shot","w":1600,"h":900,"img":"<base64 png>"}
{"t":"jp","cmd":"state","id":41,"ok":true,"state":{...}}  // JawnPlay's reply, id echoed
{"t":"jp","cmd":"status","ok":true,"status":"not_running","msg":"...","ver":"0.6.0"}
{"t":"jp","cmd":"play","ok":false,"err":"busy","msg":"..."}  // or not_running, starting, ...
{"t":"jp","cmd":"present","id":42,"ok":true,"hwnd":1234,"pid":5678,"state":{...},"front":true}
{"t":"jp","cmd":"library","id":43,"ok":true,"rev":"9f2c4e7a10b3d685","total":214,"offset":0,
 "next_offset":null,"sort":"Recently added","items":[{"k":"c_3fa94c1e0b7d2a55",...}],"state":{...}}
```
`caps.jp` in the welcome means the server has the JawnPlay bridge. `jp` replies arrive
asynchronously (input keeps flowing meanwhile), so match them by `cmd` and `id`.
`"lane":"bulk"` puts a frame on a second queue per connection, with a 5 s timeout and a
1 MB reply cap, so a big reply never holds up transport commands and polls. JawnPlay's
library list comes that way, in pages of at most ~260 KB (`next_offset`), and a show's
episodes too; items and episodes are named by opaque ids (`c_…`, `e_…`), never by disk
paths. A snapshot with `lib_rev` comes from a JawnPlay that has them. The browser remote
shows a JawnPlay tab (now playing and the library) when its welcome has `caps.jp`.

`present` is forwarded like any other command; JawnPlay un-minimizes its window and
names it (`hwnd`). Once JawnPlay accepts it, the server brings that window to the front
(Windows lets JawnPlay itself only flash its taskbar button from the background), but
only a window of the JawnPlay process its sidecar names, never another program's. The
reply then gains `front`: `true` (in front) or `false`, and with `false` a `front_why`:
`refused` (Windows said no; JawnPlay's taskbar button flashes), `locked` (the lock
screen or a UAC prompt has the PC: nothing to click until it's gone), `gone` (no
JawnPlay window to show, e.g. it's closing) or `error`. `front` is absent when that took
over ~1 s or another attempt was still running, and on any refusal (`dialog`,
`unknown_cmd` from an older JawnPlay, ...), which passes through unchanged. A server
without this just forwards `present`, so its replies never carry `front`.

`caps.launch` means a `launch` frame that carries an `id` is answered on the same
connection with `{"t":"launched","id":<id as sent>,"state":...}`; a frame without an
`id` gets no reply (older servers ignore the key). `state` is one of:
`ok` (opened), `failed` (not found, couldn't be opened, prompt cancelled at the PC,
or empty target), `already` (the same target is still starting from an earlier tap;
nothing new started), `busy` (too many launches still starting; nothing started),
or `waiting` — not final: still running after ~2 s, most likely a prompt on the PC.
Each id gets exactly one final state, and at most one `waiting` before it.

`caps.mp` means `"p":1` on an `m` frame moves the cursor exactly `x`, `y` logical
pixels (1/96 inch at the monitor's scale; fractions add up across frames) by placing it
with absolute input, so Windows' pointer speed and "Enhance pointer precision" don't
apply. Edges stop it like a mouse. While the cursor is hidden (a game's mouse-look,
pointer lock) the same frame is a relative move instead, since those read raw counts.
Without `p`, `m` is a relative move in mouse counts, as before.

`caps.hold` means `kd` presses one of `ctrl`, `shift`, `alt`, `win` and keeps it down
until `ku` (other names are ignored), for Shift+click, Ctrl+click, Ctrl+scroll and
modified drags. The server lets go of whatever a connection still holds when it drops.
Releasing Alt or Win taps an unassigned key first, so it doesn't open the menu bar or
Start; `key` frames leave a held modifier down.

UDP discovery: client broadcasts `{"t":"discover","app":"JawnRemote"}` to port 8770;
the server replies with its name and address.

---

## Troubleshooting

- **Can't connect / times out:** the firewall isn't open, or your Wi-Fi is `Public`.
  The installer opens the firewall for all profiles; if you're running from source,
  add the rule manually (TCP+UDP 8770) or run `server/setup_firewall_ADMIN.bat`.
  Make sure phone and PC are on the **same** network (not a guest/IoT SSID).
- **"Wrong PIN":** check the PIN in the server window (`server/pin.txt`).
- **Discovery finds nothing, but manual IP works:** the UDP rule is missing or the
  router blocks broadcast. Tap **Add PC** and type the IP shown in the server window.
- **Cursor too fast/slow:** Settings → Pointer speed. (Turning off Windows "Enhance
  pointer precision" makes movement perfectly linear.)

---

## License

[MIT](LICENSE) © Jawnston Inc.
