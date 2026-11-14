"""
Browser remote for JawnRemote -- lets ANY device on the LAN control the PC from
a web browser, no app install. Multiplexed onto the same TCP port (8770) as the
app: server.Handler peeks the first request line and, if it's HTTP, hands the
socket here.

Zero external dependencies -- a tiny stdlib HTTP responder plus a minimal
WebSocket (RFC 6455) implementation. The browser speaks the SAME JSON event
schema as the app, so events route straight through the existing
Handler.do_input(); PIN auth + brute-force lockout are reused verbatim.
"""
import base64
import hashlib
import json
import struct

import apps_store
import clipboard_win as clip
import jawnplay_bridge as jp
import screen_win

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

# A live page pings every few seconds, so a WebSocket idle longer than this is
# gone (phone asleep, Wi-Fi roamed, tab closed without a close frame). Let the
# read time out and free the handler thread instead of blocking on it forever.
WS_IDLE_TIMEOUT = 30

# Event types a browser is allowed to send (everything do_input handles except
# nothing dangerous; no file frames over the browser channel in v1).
SAFE_INPUT = {"m", "click", "down", "up", "scroll", "text", "key",
              "power", "launch", "clipset"}

HTTP_VERBS = (b"GET", b"POST", b"HEAD", b"PUT", b"DELETE", b"OPTIONS")


def looks_like_http(first_line):
    """True if a connection's first line is an HTTP request (vs app JSON)."""
    return first_line.split(b" ", 1)[0] in HTTP_VERBS


# --------------------------------------------------------------------------- #
#  HTTP
# --------------------------------------------------------------------------- #
def serve(handler, first_line, log=print):
    """Handle one HTTP(S-less) connection: serve the page or upgrade to WS."""
    if not getattr(handler.server, "web_enabled", True):
        _http(handler, "403 Forbidden", "text/plain", b"Browser remote is off.")
        return
    try:
        method, target, _ = first_line.decode("latin-1").strip().split(" ", 2)
    except ValueError:
        _http(handler, "400 Bad Request", "text/plain", b"bad request")
        return
    headers = _read_headers(handler.rfile)
    path = target.split("?", 1)[0].split("#", 1)[0]

    if path == "/ws" and "websocket" in headers.get("upgrade", "").lower():
        _websocket(handler, headers, log)
        return
    if method == "GET" and path in ("/", "/index.html"):
        _http(handler, "200 OK", "text/html; charset=utf-8", PAGE.encode("utf-8"))
        return
    _http(handler, "404 Not Found", "text/plain", b"not found")


def _read_headers(rfile):
    headers = {}
    for _ in range(80):  # bounded; defend against a header flood
        line = rfile.readline()
        if not line or line in (b"\r\n", b"\n"):
            break
        if b":" in line:
            k, v = line.split(b":", 1)
            headers[k.strip().decode("latin-1").lower()] = v.strip().decode("latin-1")
    return headers


def _http(handler, status, ctype, body):
    head = (
        f"HTTP/1.1 {status}\r\n"
        f"Content-Type: {ctype}\r\n"
        f"Content-Length: {len(body)}\r\n"
        "Cache-Control: no-store\r\n"
        "Connection: close\r\n\r\n"
    ).encode("latin-1")
    try:
        handler.wfile.write(head + body)
        handler.wfile.flush()
    except OSError:
        pass


# --------------------------------------------------------------------------- #
#  WebSocket (RFC 6455, minimal: small single text frames)
# --------------------------------------------------------------------------- #
def _websocket(handler, headers, log=print):
    key = headers.get("sec-websocket-key")
    if not key:
        _http(handler, "400 Bad Request", "text/plain", b"missing ws key")
        return
    accept = base64.b64encode(
        hashlib.sha1((key + WS_GUID).encode("latin-1")).digest()).decode("ascii")
    try:
        handler.wfile.write((
            "HTTP/1.1 101 Switching Protocols\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
        ).encode("latin-1"))
        handler.wfile.flush()
    except OSError:
        return
    try:
        handler.connection.settimeout(WS_IDLE_TIMEOUT)
    except OSError:
        pass
    # Replies do_input sends (quick-launch "launched", possibly from the launch
    # thread) now go out as WebSocket frames, not app lines.
    handler.reply = lambda obj: _ws_send(handler, obj)
    _ws_loop(handler, log)


def _recv_exact(rfile, n):
    buf = b""
    while len(buf) < n:
        chunk = rfile.read(n - len(buf))
        if not chunk:
            return None
        buf += chunk
    return buf


def _ws_recv(rfile):
    """Read one frame -> (opcode, payload) or None on EOF/oversize."""
    head = _recv_exact(rfile, 2)
    if not head:
        return None
    b1, b2 = head[0], head[1]
    opcode = b1 & 0x0F
    masked = b2 & 0x80
    length = b2 & 0x7F
    if length == 126:
        ext = _recv_exact(rfile, 2)
        if not ext:
            return None
        length = struct.unpack("!H", ext)[0]
    elif length == 127:
        ext = _recv_exact(rfile, 8)
        if not ext:
            return None
        length = struct.unpack("!Q", ext)[0]
    if length > 1_000_000:          # our messages are tiny; refuse anything huge
        return None
    mask = _recv_exact(rfile, 4) if masked else b""
    if masked and mask is None:
        return None
    payload = _recv_exact(rfile, length) if length else b""
    if length and payload is None:
        return None
    if masked and payload:
        payload = bytes(payload[i] ^ mask[i % 4] for i in range(len(payload)))
    return opcode, payload


def _ws_send_frame(handler, opcode, payload):
    n = len(payload)
    if n < 126:
        head = struct.pack("!BB", 0x80 | opcode, n)
    elif n < 65536:
        head = struct.pack("!BBH", 0x80 | opcode, 126, n)
    else:
        head = struct.pack("!BBQ", 0x80 | opcode, 127, n)
    # The Handler's write lock: JawnPlay replies come from a worker thread, and
    # two writers interleaving would corrupt the frame stream.
    with handler._wlock:
        try:
            handler.wfile.write(head + payload)
            handler.wfile.flush()
        except (OSError, ValueError):   # ValueError: wfile already closed
            pass


def _ws_send(handler, obj):
    _ws_send_frame(handler, 0x1, json.dumps(obj).encode("utf-8"))


def _ws_loop(handler, log=print):
    peer = handler.client_address[0]
    srv = handler.server
    authed = not srv.require_auth
    who = None
    jpw = None                          # JawnPlay request worker (on first jp frame)
    log(f"[+] {peer} connected (browser)")
    try:
        while True:
            frame = _ws_recv(handler.rfile)
            if frame is None:
                break
            # "Allow browser remote" unticked in the GUI -> drop live pages too,
            # not just new ones. A connected page pings every 4 s, so it's cut
            # off within one ping; tell it why so it can show the user.
            if not getattr(srv, "web_enabled", True):
                if authed:
                    _ws_send(handler, {"t": "bye", "err": "web_off"})
                    _ws_send_frame(handler, 0x8, struct.pack("!H", 1008) +
                                   b"Browser remote is off")
                    log(f"    browser @ {peer}: closed (browser remote turned off)")
                break
            opcode, payload = frame
            if opcode == 0x8:                       # close
                break
            if opcode == 0x9:                       # ping -> pong
                _ws_send_frame(handler, 0xA, payload)
                continue
            if opcode != 0x1:                       # only text carries JSON
                continue
            try:
                msg = json.loads(payload.decode("utf-8"))
            except (ValueError, UnicodeDecodeError):
                continue
            if not isinstance(msg, dict):
                continue
            t = msg.get("t")

            if not authed:
                if t != "hello":
                    continue
                if handler._auth_locked(peer):
                    _ws_send(handler, {"t": "welcome", "ok": False, "err": "locked"})
                    continue
                ok = (not srv.require_auth) or \
                     (str(msg.get("pin", "")) == srv.pin)
                if not ok:
                    handler._record_auth_fail(peer)
                    _ws_send(handler, {"t": "welcome", "ok": False, "err": "bad_pin"})
                    continue
                handler._record_auth_ok(peer)
                authed = True
                who = (str(msg.get("name") or "Browser"))[:40]
                log(f"    browser hello @ {peer}: OK")
                srv.on_event("connected", who)
                _ws_send(handler, {"t": "welcome", "ok": True,
                                   "server": srv.server_name,
                                   "caps": dict(handler.caps)})
                continue

            if t == "ping":
                _ws_send(handler, {"t": "pong"})
            elif t == "clipget":
                try:
                    _ws_send(handler, {"t": "clip", "s": clip.get_text()})
                except Exception as e:
                    log(f"    web clipget error: {e!r}")
            elif t == "getapps":
                try:
                    _ws_send(handler, {"t": "apps", "apps": apps_store.load_apps()})
                except Exception as e:
                    log(f"    web getapps error: {e!r}")
            elif t == "displays":
                try:
                    _ws_send(handler, {"t": "displays",
                                       "list": screen_win.list_displays()})
                except Exception as e:
                    log(f"    web displays error: {e!r}")
                    _ws_send(handler, {"t": "displays", "list": []})
            elif t == "shot":
                try:
                    png, w, h = screen_win.capture_png(display=msg.get("display"))
                    _ws_send(handler, {"t": "shot", "w": w, "h": h,
                                       "img": base64.b64encode(png).decode("ascii")})
                except Exception as e:
                    log(f"    web shot error: {e!r}")
                    _ws_send(handler, {"t": "shot", "err": True})
            elif t == "jp":
                # Same frames as the app; replies arrive from the worker thread.
                if jpw is None:
                    jpw = jp.JpWorker(send=lambda obj: _ws_send(handler, obj), log=log)
                jpw.submit(msg)
            elif t in SAFE_INPUT:
                try:
                    handler.do_input(t, msg)
                except Exception as e:              # never kill the stream
                    log(f"    web input error on {t!r}: {e!r}")
    except (ConnectionError, OSError):
        pass
    finally:
        if jpw is not None:             # drop queued requests unanswered
            jpw.stop()
        log(f"[-] {peer} disconnected (browser)")
        if who:
            srv.on_event("disconnected", who)


# --------------------------------------------------------------------------- #
#  The page (self-contained: no external assets)
# --------------------------------------------------------------------------- #
PAGE = r"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
<meta name="color-scheme" content="dark">
<title>JawnRemote</title>
<style>
  :root{--bg:#0E1116;--card:#161C24;--accent:#4F8CFF;--ink:#fff;--muted:#8A94A6;--amber:#E8A33D;--green:#3DDC84;--red:#FF6B6B}
  *{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
  html,body{margin:0;height:100%;background:var(--bg);color:var(--ink);
    font-family:'Segoe UI',system-ui,Arial,sans-serif;overscroll-behavior:none}
  body{display:flex;flex-direction:column;height:100dvh;
    -webkit-user-select:none;user-select:none;-webkit-touch-callout:none}
  input,textarea{-webkit-user-select:text;user-select:text;-webkit-touch-callout:default}
  header{display:flex;align-items:center;gap:10px;padding:12px 16px;flex:none;
    border-bottom:1px solid #ffffff14;font-weight:600}
  #dot{width:10px;height:10px;border-radius:50%;background:var(--amber);flex:none}
  #dot.on{background:var(--green)}
  #title{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
  main{flex:1;min-height:0;display:flex;flex-direction:column}
  .panel{flex:1;min-height:0;display:none;flex-direction:column;gap:12px;padding:12px;
    overflow-y:auto;-webkit-overflow-scrolling:touch}
  .panel.on{display:flex}
  #pad{flex:1;min-height:200px;border-radius:14px;background:var(--card);
    display:flex;align-items:center;justify-content:center;text-align:center;
    color:var(--muted);font-size:14px;line-height:1.6;padding:16px;
    touch-action:none;user-select:none;-webkit-user-select:none}
  .row{display:flex;gap:10px}
  .btn{padding:16px;border:none;border-radius:12px;background:var(--card);
    color:var(--ink);font-size:15px;font-weight:600;cursor:pointer;
    touch-action:manipulation}
  .row .btn{flex:1}
  .btn:active{background:#1F2733}
  .btn.danger{color:var(--red)}
  #typer{width:100%;padding:14px;border-radius:12px;border:1px solid #ffffff1f;
    background:var(--card);color:var(--ink);font-size:16px}
  .keys{display:flex;gap:8px;flex-wrap:wrap}
  .key{padding:11px 15px;border:none;border-radius:10px;background:var(--card);
    color:var(--ink);font-size:14px;cursor:pointer;touch-action:manipulation}
  .key:active{background:#1F2733}
  .key.mod.on{background:var(--accent);color:#08101f}
  .label{color:var(--muted);font-size:12px;letter-spacing:.08em;text-transform:uppercase}
  details summary{color:var(--muted);font-size:13px;cursor:pointer;padding:4px 0}
  #clipbox{width:100%;height:88px;padding:12px;border-radius:12px;resize:none;
    border:1px solid #ffffff1f;background:var(--card);color:var(--ink);
    font-size:15px;font-family:inherit}
  .grid3{display:grid;grid-template-columns:repeat(3,1fr);gap:10px}
  .bigbtn{padding:20px 4px;border:none;border-radius:14px;background:var(--card);
    color:var(--ink);font-size:15px;font-weight:600;cursor:pointer;
    touch-action:manipulation}
  .bigbtn:active{background:#1F2733}
  #appgrid{display:grid;grid-template-columns:repeat(2,1fr);gap:10px}
  .app{padding:18px 12px;border:none;border-left:4px solid var(--accent);
    border-radius:12px;background:var(--card);color:var(--ink);font-size:15px;
    font-weight:600;text-align:left;cursor:pointer;touch-action:manipulation;
    overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
  .app:active,.app.sent{background:#1F2733}
  .hint{color:var(--muted);font-size:13px;text-align:center;padding:16px}
  nav#tabs{display:flex;flex:none;border-top:1px solid #ffffff14}
  .tab{flex:1;padding:13px 2px;background:none;border:none;color:var(--muted);
    font-size:13px;font-weight:600;letter-spacing:.03em;cursor:pointer}
  .tab.on{color:var(--accent);box-shadow:inset 0 2px 0 var(--accent)}
  #login{position:fixed;inset:0;background:var(--bg);display:flex;
    flex-direction:column;align-items:center;justify-content:center;gap:16px;
    padding:24px;z-index:10}
  #login h1{font-size:1.6rem;letter-spacing:.15em;text-transform:uppercase;margin:0}
  #login p{color:var(--muted);margin:0;text-align:center}
  #pin{font-size:24px;letter-spacing:.3em;text-align:center;width:200px;padding:12px;
    border-radius:12px;border:1px solid #ffffff1f;background:var(--card);color:var(--ink)}
  #go{padding:14px 28px;border:none;border-radius:12px;background:var(--accent);
    color:#08101f;font-weight:700;font-size:16px;cursor:pointer}
  #msg{color:var(--amber);min-height:1.2em;text-align:center}
  #shot{position:fixed;inset:0;z-index:20;background:#000;display:flex;flex-direction:column}
  #shotstage{flex:1;min-height:0;position:relative;overflow:hidden;touch-action:none}
  #shotimg{position:absolute;left:0;top:0;transform-origin:0 0;
    will-change:transform;user-select:none;-webkit-user-select:none;-webkit-user-drag:none;
    pointer-events:none;-webkit-touch-callout:none}
  #shotmsg{position:absolute;top:50%;left:0;right:0;transform:translateY(-50%);
    text-align:center;color:var(--muted)}
  #shotbar{flex:none;display:flex;gap:8px;padding:10px;background:var(--bg);
    border-top:1px solid #ffffff14}
  #shotbar .btn{flex:1;padding:13px}
  #shotbar .btn.wide{flex:2}
  #shotdisp{flex:none;display:flex;gap:6px;padding:8px;background:var(--bg);
    overflow-x:auto;border-bottom:1px solid #ffffff14}
  #shotdisp:empty{display:none}
  #shotdisp .chip{flex:none;padding:8px 14px;border:none;border-radius:8px;
    background:var(--card);color:var(--ink);font-size:13px;white-space:nowrap;
    cursor:pointer}
  #shotdisp .chip.on{background:var(--accent);color:#08101f;font-weight:600}
  /* landscape phone: slimmer bars, click buttons beside the pad instead of below */
  @media (max-height:500px){
    header{padding:6px 16px}
    .tab{padding:8px 2px}
    #pad{min-height:0}
    .panel[data-panel=touch]{flex-direction:row}
    .panel[data-panel=touch] .row{flex:0 0 28%;flex-direction:column}
    .panel[data-panel=touch] .row .btn{flex:1}
  }
  @media (max-width:400px){ .tab{font-size:12px;letter-spacing:0} }
  /* JawnPlay tab */
  #jptop{flex:none}
  #jpbar,#jpline{padding:8px 16px;font-size:14px;line-height:1.35;text-align:center;
    color:var(--amber);background:#E8A33D1A;border-bottom:1px solid #ffffff14}
  #jpbar:empty,#jpline:empty{display:none}
  .jpv{display:flex;flex-direction:column;gap:12px}
  /* The nav and each view's toolbar stay put while a long list scrolls under them.
     Sticky stops at the panel's padding edge: -12px puts it flush with the top. */
  .jphead{position:sticky;top:-12px;z-index:2;flex:none;display:flex;flex-direction:column;
    gap:8px;margin:-12px -12px 0;padding:12px 12px 8px;background:var(--bg);
    border-bottom:1px solid #ffffff14}
  .jpnav{display:flex;gap:8px}
  .jpnav .btn{flex:1;padding:11px 8px}
  .jpnav .btn.on{background:var(--accent);color:#08101f}
  .jpcard{background:var(--card);border-radius:14px;padding:22px 16px;text-align:center;
    display:flex;flex-direction:column;align-items:center;gap:10px}
  .jpcard h2{margin:0;font-size:18px}
  .jpcard p{margin:0;color:var(--muted);font-size:14px;line-height:1.5}
  .jpcard .btn{align-self:stretch}
  .jpspin{width:22px;height:22px;border-radius:50%;border:3px solid #ffffff22;
    border-top-color:var(--accent);animation:jpspin 1s linear infinite}
  @keyframes jpspin{to{transform:rotate(360deg)}}
  .jpword{font-size:12px;font-weight:700;letter-spacing:.12em;color:var(--accent)}
  .jph{font-size:20px;font-weight:700;line-height:1.25;word-break:break-word}
  .jpsub{color:var(--muted);font-size:14px;line-height:1.4}
  .jprange{width:100%;margin:0;height:30px;accent-color:var(--accent)}
  .jptimes{display:flex;justify-content:space-between;margin-top:-6px;color:var(--muted);
    font-size:13px;font-variant-numeric:tabular-nums}
  .jptr{display:grid;grid-template-columns:1fr 1fr 1.5fr 1fr 1fr;gap:8px}
  .jptr .bigbtn{padding:18px 2px;font-size:14px}
  .bigbtn:disabled,.btn:disabled,.jpb:disabled{opacity:.35;cursor:default}
  .jpb{padding:11px 14px;border:none;border-radius:10px;background:var(--card);
    color:var(--ink);font-size:14px;cursor:pointer;touch-action:manipulation}
  .jpb:active{background:#1F2733}
  .jpbs{display:flex;flex-wrap:wrap;gap:8px}
  .jpbs .jpb{flex:1 1 auto}
  .jpvol{display:flex;align-items:center;gap:10px}
  .jpbox{background:var(--card);border-radius:12px;padding:12px;display:flex;
    flex-direction:column;gap:8px}
  .jpbox .row .btn{padding:12px}
  .btn.go{background:var(--accent);color:#08101f}
  #jpq{flex:1;min-width:0;padding:12px;border-radius:12px;border:1px solid #ffffff1f;
    background:var(--card);color:var(--ink);font-size:16px}
  .jprow{display:flex;align-items:center;gap:10px;padding:11px 12px;margin-bottom:8px;
    border-radius:12px;background:var(--card);cursor:pointer;touch-action:manipulation}
  .jprow:active,.jprow.sent{background:#1F2733}
  .jprow.dim .jpt{color:var(--muted)}
  .jprow.hl{box-shadow:inset 3px 0 0 var(--accent)}
  .jpmain{flex:1;min-width:0}
  .jpt{font-size:15px;font-weight:600;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
  .jps{margin-top:2px;color:var(--muted);font-size:13px;overflow:hidden;
    text-overflow:ellipsis;white-space:nowrap}
  .jpm{flex:none;color:var(--muted);font-size:13px;font-weight:600;white-space:nowrap}
  .jpm.b{color:var(--accent)} .jpm.a{color:var(--amber)} .jpm.r{color:var(--red)} .jpm.ok{color:var(--green)}
  .jplink{flex:none;min-height:44px;padding:0 8px;border:none;background:none;
    color:var(--accent);font-size:13px;font-weight:600;cursor:pointer;touch-action:manipulation}
  /* A row's Start over: its own full-height zone at the right edge, apart from the row's tap */
  .jprow .jplink{align-self:stretch;margin:-11px -12px -11px 0;padding:0 12px;
    border-left:1px solid #ffffff14}
  .jplink.arm{color:var(--amber)}
  .jpsec{margin:14px 2px 8px;color:var(--muted);font-size:12px;letter-spacing:.08em;
    text-transform:uppercase}
  /* landscape phone: the sticky bar on one line, so the list keeps the height */
  @media (max-height:500px){
    .jphead{flex-direction:row;align-items:center}
    .jphead>*{flex:1 1 0;min-width:0}
    .jpnav .btn{padding:8px}
  }
  .hidden{display:none!important}
</style>
</head>
<body>
  <div id="login">
    <h1>JawnRemote</h1>
    <p>Enter the PIN shown in the PC server window.</p>
    <input id="pin" inputmode="numeric" autocomplete="off" placeholder="PIN">
    <button id="go">Connect</button>
    <div id="msg"></div>
  </div>

  <header><span id="dot"></span><span id="title">Connecting…</span></header>
  <div id="jptop" class="hidden"><div id="jpbar"></div><div id="jpline" role="status" aria-live="polite"></div></div>

  <main>
    <section class="panel on" data-panel="touch">
      <div id="pad">Drag to move &middot; tap to click<br>Two fingers: scroll &middot; two-finger tap: right-click<br>Double-tap &amp; hold to drag</div>
      <div class="row">
        <button class="btn" id="lclick">Left&nbsp;click</button>
        <button class="btn" id="rclick">Right&nbsp;click</button>
      </div>
    </section>

    <section class="panel" data-panel="keys">
      <input id="typer" placeholder="Tap to type on the PC…" autocomplete="off"
             autocapitalize="off" autocorrect="off" spellcheck="false">
      <div class="keys">
        <button class="key" data-k="backspace">⌫</button>
        <button class="key" data-k="enter">⏎</button>
        <button class="key" data-k="tab">Tab</button>
        <button class="key" data-k="escape">Esc</button>
        <button class="key" data-k="delete">Del</button>
        <button class="key" data-k="up">▲</button>
        <button class="key" data-k="down">▼</button>
        <button class="key" data-k="left">◀</button>
        <button class="key" data-k="right">▶</button>
      </div>
      <div class="label">Modifiers — tap, then a key or letter</div>
      <div class="keys">
        <button class="key mod" data-mod="ctrl">Ctrl</button>
        <button class="key mod" data-mod="alt">Alt</button>
        <button class="key mod" data-mod="shift">Shift</button>
        <button class="key mod" data-mod="win">Win</button>
      </div>
      <div class="label">Shortcuts</div>
      <div class="keys">
        <button class="key" data-k="c" data-m="ctrl">Copy</button>
        <button class="key" data-k="v" data-m="ctrl">Paste</button>
        <button class="key" data-k="x" data-m="ctrl">Cut</button>
        <button class="key" data-k="z" data-m="ctrl">Undo</button>
        <button class="key" data-k="a" data-m="ctrl">All</button>
        <button class="key" data-k="s" data-m="ctrl">Save</button>
        <button class="key" data-k="tab" data-m="alt">Alt+Tab</button>
        <button class="key" data-k="f4" data-m="alt">Alt+F4</button>
        <button class="key" data-k="d" data-m="win">Win+D</button>
        <button class="key" data-k="e" data-m="win">Win+E</button>
        <button class="key" data-k="printscreen">PrtSc</button>
      </div>
      <details>
        <summary>Function keys</summary>
        <div class="keys" id="fkeys"></div>
      </details>
      <div class="label">Clipboard</div>
      <textarea id="clipbox" placeholder="Type or paste here, then Send to PC. Get from PC fills this box."></textarea>
      <div class="row">
        <button class="btn" id="clipsend">Send to PC</button>
        <button class="btn" id="clipgetb">Get from PC</button>
      </div>
      <div class="label">Screen</div>
      <button class="btn" id="shotbtn">Quick View</button>
    </section>

    <section class="panel" data-panel="media">
      <div class="label">Media</div>
      <div class="grid3">
        <button class="bigbtn" data-k="mediaprev">Prev</button>
        <button class="bigbtn" data-k="mediaplaypause">Play / Pause</button>
        <button class="bigbtn" data-k="medianext">Next</button>
      </div>
      <div class="label">Volume</div>
      <div class="grid3">
        <button class="bigbtn" data-rk="volumedown">Vol &minus;</button>
        <button class="bigbtn" data-k="volumemute">Mute</button>
        <button class="bigbtn" data-rk="volumeup">Vol +</button>
      </div>
      <div class="label">Presentation</div>
      <div class="grid3">
        <button class="bigbtn" data-k="f5">Start</button>
        <button class="bigbtn" data-k="pageup">Prev</button>
        <button class="bigbtn" data-k="pagedown">Next</button>
        <button class="bigbtn" data-k="b">Black</button>
        <button class="bigbtn" data-k="escape">End</button>
      </div>
    </section>

    <section class="panel" data-panel="jp" id="jppanel">
      <div class="jphead hidden" id="jpnav">
        <div class="jpnav">
          <button class="btn" id="jpnavnow">Now playing</button>
          <button class="btn" id="jpnavlib">Library</button>
        </div>
        <div class="row hidden" id="jplibtools">
          <input id="jpq" type="search" placeholder="Search the library" autocomplete="off"
                 autocapitalize="off" autocorrect="off" spellcheck="false" aria-label="Search the library">
          <button class="jpb" id="jpref">Refresh</button>
        </div>
        <div class="hidden" id="jpepnav"><button class="jplink" id="jpepback">&lsaquo; Library</button></div>
      </div>
      <div class="jpcard hidden" id="jpcard">
        <div class="jpspin hidden" id="jpspin"></div>
        <h2 id="jpch"></h2><p id="jpcp"></p>
        <button class="btn go hidden" id="jpget">Get JawnPlay</button>
        <button class="btn go hidden" id="jpopen">Open JawnPlay</button>
      </div>
      <div class="jpv hidden" id="jpnow">
        <div class="jpbox hidden" id="jpprep">
          <div class="jpword">PREPARING</div><div>Preparing stream…</div>
          <button class="jpb" id="jpprepx">Cancel</button>
        </div>
        <div class="jpcard hidden" id="jpidle">
          <h2>Nothing playing</h2><p id="jpidlep"></p>
          <button class="btn go hidden" id="jpcont"></button>
        </div>
        <div class="jpv hidden" id="jpplayer">
          <div><div class="jpword" id="jpword"></div>
            <div class="jph" id="jptitle"></div><div class="jpsub" id="jpep"></div></div>
          <input type="range" class="jprange" id="jpseek" min="0" max="1" step="1000" value="0" aria-label="Position">
          <div class="jptimes"><span id="jppos">0:00</span><span id="jpdur">0:00</span></div>
          <div class="jptr">
            <button class="bigbtn" id="jpprev" aria-label="Previous episode">Prev</button>
            <button class="bigbtn" id="jpback" aria-label="Back 10 seconds">&minus;10&nbsp;s</button>
            <button class="bigbtn" id="jppp">Play</button>
            <button class="bigbtn" id="jpfwd" aria-label="Forward 10 seconds">+10&nbsp;s</button>
            <button class="bigbtn" id="jpnext" aria-label="Next episode">Next</button>
          </div>
          <button class="btn go hidden" id="jpintro">Skip intro</button>
          <div class="jpbox hidden" id="jpup">
            <div class="jpword">UP NEXT</div><div id="jpupl"></div><div class="jpsub" id="jpupt"></div>
            <div class="row"><button class="btn" id="jpupx">Cancel</button>
              <button class="btn go" id="jpupgo">Play now</button></div>
          </div>
          <div class="label">Volume <span id="jpvoll"></span></div>
          <div class="jpvol">
            <input type="range" class="jprange" id="jpvol" min="0" max="150" step="1" value="0" aria-label="JawnPlay volume">
            <button class="jpb" id="jpmute">Mute</button>
          </div>
          <div class="jpbs">
            <button class="jpb" id="jpsubs">Subtitles</button>
            <button class="jpb" id="jpaud">Audio</button>
            <button class="jpb" id="jpfs">Fullscreen</button>
          </div>
        </div>
      </div>
      <div class="jpv hidden" id="jplib">
        <div class="jpsub" id="jpsort"></div>
        <div class="jpbox hidden" id="jplibbar">The PC is busy. Tap Refresh to try again.</div>
        <div class="hint hidden" id="jplibmsg"></div>
        <div id="jplist"></div>
      </div>
      <div class="jpv hidden" id="jpeps">
        <div><div class="jph" id="jpept"></div><div class="jpsub" id="jpeps2"></div></div>
        <button class="btn go hidden" id="jpepplay"></button>
        <button class="btn hidden" id="jpepover"></button>
        <div class="jpbox hidden" id="jpepbar"><div>The PC is busy.</div>
          <button class="jpb" id="jpepretry">Try again</button></div>
        <div id="jpeplist"></div>
      </div>
    </section>

    <section class="panel" data-panel="power">
      <div class="label">Power</div>
      <button class="btn" data-power="lock">Lock</button>
      <button class="btn" data-power="sleep">Sleep</button>
      <button class="btn danger" data-power="restart" data-confirm="Restart the PC?">Restart</button>
      <button class="btn danger" data-power="shutdown" data-confirm="Shut down the PC?">Shut down</button>
      <button class="btn danger" data-power="logoff" data-confirm="Log off the PC?">Log off</button>
    </section>

    <section class="panel" data-panel="apps">
      <div id="appgrid"></div>
      <div class="hint" id="appshint">Loading your apps…</div>
    </section>
  </main>

  <nav id="tabs">
    <button class="tab on" data-tab="touch">Touch</button>
    <button class="tab" data-tab="keys">Keys</button>
    <button class="tab" data-tab="media">Media</button>
    <button class="tab hidden" data-tab="jp" id="jptab">JawnPlay</button>
    <button class="tab" data-tab="power">Power</button>
    <button class="tab" data-tab="apps">Apps</button>
  </nav>

  <div id="shot" class="hidden">
    <div id="shotdisp"></div>
    <div id="shotstage">
      <img id="shotimg" alt="">
      <div id="shotmsg">Capturing…</div>
    </div>
    <div id="shotbar">
      <button class="btn" id="shotout">&minus;</button>
      <button class="btn" id="shotin">+</button>
      <button class="btn" id="shotref">Refresh</button>
      <button class="btn wide" id="shotclose">Close</button>
    </div>
  </div>

<script>
(function(){
  var MOVE=1.5, SCROLL=3;            // sensitivity
  var ws=null, ready=false, pin="", appsLoaded=false;
  var typedPin=false;      // pin came from the Connect button (not QR/saved), not yet accepted
  var webOff=false;        // PC unticked "Allow browser remote"; cleared by the next welcome
  var lastRx=0, shotPending=0;       // liveness: last message time; big shots still on their way
  var OFF_MSG='The browser remote was turned off on the PC.';
  var dot=document.getElementById('dot'), title=document.getElementById('title');
  var login=document.getElementById('login'), msg=document.getElementById('msg');

  function send(o){ if(ws&&ws.readyState===1) ws.send(JSON.stringify(o)); }

  var retryT=null, retryMs=800;
  // Detach + close the current socket so a stale one can never touch shared
  // state (ready, retry) or orphan its replacement.
  function retire(){ if(!ws) return; var o=ws; ws=null;
    o.onopen=o.onmessage=o.onclose=o.onerror=null; try{o.close();}catch(e){} }
  function showOff(){ webOff=true; ready=false; dot.classList.remove('on');
    if(shotOpen) closeShot();
    login.classList.remove('hidden'); msg.textContent=OFF_MSG; }

  function connect(){
    if(retryT){ clearTimeout(retryT); retryT=null; }
    retire(); ready=false; shotPending=0; resetTyper(); forgetLaunches(); jpReset();
    title.textContent="Connecting…"; dot.classList.remove('on');
    if(!login.classList.contains('hidden') && !msg.textContent) msg.textContent='Connecting…';
    var proto = location.protocol==='https:' ? 'wss://' : 'ws://';
    var s;
    try { s = new WebSocket(proto+location.host+'/ws'); }
    catch(e){ retry(); return; }
    ws=s;
    s.onopen=function(){ if(s===ws) send({t:'hello',pin:pin,name:'Browser'}); };
    s.onmessage=function(ev){
      if(s!==ws) return;
      lastRx=Date.now();
      var m; try{ m=JSON.parse(ev.data);}catch(e){return;}
      if(m.t==='welcome'){
        webOff=false;
        if(m.ok){ ready=true; retryMs=800; typedPin=false; login.classList.add('hidden');
          msg.textContent='';
          dot.classList.add('on'); title.textContent=m.server||'Connected';
          try{ localStorage.setItem('jr_pin', pin); }catch(e){}   // remember for reconnect
          send({t:'displays'});
          caps=(m.caps && typeof m.caps==='object') ? m.caps : {};   // jp: the JawnPlay tab
          jpCaps(); jpVisible(); }
        else {
          // Rejected: close this socket and don't auto-retry -- resending a bad
          // PIN in the background only burns the lockout budget.
          var stale=!typedPin;
          retire(); ready=false; pin='';
          if(retryT){ clearTimeout(retryT); retryT=null; }
          if(shotOpen) closeShot();
          dot.classList.remove('on'); login.classList.remove('hidden');
          if(m.err!=='locked'){ try{ localStorage.removeItem('jr_pin'); }catch(e){} }
          msg.textContent = m.err==='locked'
            ? 'Too many tries — wait a minute, then tap Connect.'
            : stale ? 'That PIN no longer works — enter the one shown on the PC.'
            : 'Wrong PIN.'; }
      } else if(m.t==='bye'){
        showOff();          // server closes next (1008); onclose keeps retrying
      } else if(m.t==='clip'){
        var cb=document.getElementById('clipbox'), gb=document.getElementById('clipgetb');
        if(m.s){ cb.value=m.s; flash(gb,'Got it ✓'); }
        else flash(gb,'No text on PC');     // short: a 2-line label would jolt the panel
      } else if(m.t==='apps'){
        renderApps(m.apps||[]);
      } else if(m.t==='launched'){
        onLaunched(m);
      } else if(m.t==='displays'){
        onDisplays(m.list||[]);
      } else if(m.t==='shot'){
        if(shotPending) shotPending--;
        onShot(m);
      } else if(m.t==='jp'){
        jpOnFrame(m);
      }
    };
    s.onclose=function(ev){ if(s!==ws) return; ws=null; ready=false; dot.classList.remove('on');
      if(ev&&ev.code===1008) showOff();
      else if(login.classList.contains('hidden')) title.textContent='Reconnecting…';
      else if(pin) msg.textContent = webOff ? OFF_MSG : 'Can’t reach the PC — retrying…';
      retry(); };
    s.onerror=function(){ try{s.close();}catch(e){} };
  }
  function retry(){ if(retryT)return; retryT=setTimeout(function(){retryT=null;
    if(pin) connect();}, retryMs);
    retryMs=Math.min(Math.round(retryMs*1.6), 8000); }   // back off, don't hammer

  document.getElementById('go').onclick=function(){
    pin=document.getElementById('pin').value.trim(); msg.textContent='';
    typedPin=true;
    if(pin) connect();
  };
  document.getElementById('pin').addEventListener('keydown',function(e){
    if(e.key==='Enter') document.getElementById('go').click(); });

  // Liveness: a PC that sleeps or drops off Wi-Fi never closes the socket, so
  // treat ~12 s of silence (pongs stop) as dead. A Quick View shot can take a
  // while to arrive and holds up the pongs behind it, so give it longer.
  // (Not judged while hidden: background timers are throttled; wake() checks.)
  setInterval(function(){ if(!ready) return;
    if(!document.hidden && Date.now()-lastRx > (shotPending?45000:12000)){
      retryMs=800; connect(); title.textContent='Reconnecting…'; return; }
    send({t:'ping'}); }, 4000);
  // Back from the background / network: check at once instead of waiting out
  // the backoff. Time spent frozen doesn't count as silence.
  function wake(){ lastRx=Date.now();
    if(ready) send({t:'ping'});
    else if(pin && !(ws && ws.readyState<=1)){ retryMs=800; connect(); } }
  document.addEventListener('visibilitychange',function(){ if(!document.hidden) wake(); });
  window.addEventListener('online',wake);

  // ---- tabs ----
  function showTab(name){
    curTab=name;
    Array.prototype.forEach.call(document.querySelectorAll('.tab'),function(b){
      b.classList.toggle('on', b.dataset.tab===name); });
    Array.prototype.forEach.call(document.querySelectorAll('.panel'),function(p){
      p.classList.toggle('on', p.dataset.panel===name); });
    if(name!=='keys'){ var a=document.activeElement; if(a&&a.blur) a.blur(); resetTyper(); }
    if(name==='apps' && !appsLoaded) send({t:'getapps'});
    document.getElementById('jptop').classList.toggle('hidden', name!=='jp');
    jpVisible();                        // JawnPlay polls only while its tab shows
    jpHistSync();                       // its Back entries live only while it shows
  }
  Array.prototype.forEach.call(document.querySelectorAll('.tab'),function(b){
    b.addEventListener('click',function(){ showTab(b.dataset.tab); });
  });

  // ---- modifiers (one-shot, applied to the next key/letter) ----
  var armed=[];
  // Was the type box focused before this tap took focus? Only then refocus it,
  // so a key/mod button doesn't pop the on-screen keyboard up by itself.
  var wasTyping=false;
  function noteTyping(){ wasTyping=(document.activeElement===typer); }
  function refocus(){ if(wasTyping) typer.focus(); wasTyping=false; }
  function clearMods(){ armed=[];
    Array.prototype.forEach.call(document.querySelectorAll('.mod'),function(b){
      b.classList.remove('on'); }); }
  Array.prototype.forEach.call(document.querySelectorAll('.mod'),function(b){
    b.addEventListener('pointerdown',noteTyping);
    b.addEventListener('click',function(){
      var m=b.dataset.mod, i=armed.indexOf(m);
      if(i>=0){ armed.splice(i,1); b.classList.remove('on'); }
      else { armed.push(m); b.classList.add('on'); }
      refocus();
    });
  });
  function sendKey(k){ send({t:'key',k:k,m:armed.slice()}); if(armed.length) clearMods(); }

  // ---- trackpad ----
  var pad=document.getElementById('pad');
  var pts={}, n=0, maxN=0, moved=false, startT=0, sx=0, sy=0, travel=0;
  var ax=0, ay=0, scy=0;       // sub-pixel remainders carried between events
  var lastUp=0, lux=0, luy=0, holding=false;
  function trunc(v){ return v<0?Math.ceil(v):Math.floor(v); }
  function avgMove(e){
    var p=pts[e.pointerId]; if(!p) return {dx:0,dy:0};
    var dx=e.clientX-p.x, dy=e.clientY-p.y; p.x=e.clientX; p.y=e.clientY;
    return {dx:dx,dy:dy};
  }
  pad.addEventListener('pointerdown',function(e){
    pad.setPointerCapture(e.pointerId);
    pts[e.pointerId]={x:e.clientX,y:e.clientY}; n++;
    if(n===1){
      maxN=1; moved=false; startT=Date.now(); sx=e.clientX; sy=e.clientY;
      travel=0; ax=ay=scy=0;
      // double-tap-and-hold: a quick 2nd tap near the 1st holds the left button
      // (the OS reads it as double-click-drag -> select text / move windows)
      if(Date.now()-lastUp<300 && Math.hypot(e.clientX-lux,e.clientY-luy)<30){
        holding=true; send({t:'down',b:'left'});
      }
    } else { maxN=Math.max(maxN,n); }
    // touching the pad leaves the type field so the on-screen keyboard hides
    if(document.activeElement&&document.activeElement.blur) document.activeElement.blur();
    e.preventDefault();
  });
  pad.addEventListener('pointermove',function(e){
    if(!pts[e.pointerId]||!ready) return;
    var d=avgMove(e), dist=Math.hypot(d.dx,d.dy);
    // total travel, not per-event: slow nudges arrive as many tiny deltas
    travel+=dist; if(travel>=12) moved=true;
    if(n>=2){
      scy+=-d.dy*SCROLL; var wy=trunc(scy);
      if(wy){ send({t:'scroll',y:wy}); scy-=wy; }
    } else if(maxN===1){        // not the last finger of a two-finger scroll
      // same acceleration as the app: faster swipes cover more screen
      var acc=Math.min(2.5,1+dist*0.03);
      ax+=d.dx*MOVE*acc; ay+=d.dy*MOVE*acc;
      var ix=trunc(ax), iy=trunc(ay);
      if(ix||iy){ send({t:'m',x:ix,y:iy}); ax-=ix; ay-=iy; }
    }
    e.preventDefault();
  });
  function up(e){
    if(e.type==='pointercancel') moved=true;     // a cancelled touch never clicks
    if(pts[e.pointerId]){ delete pts[e.pointerId]; n=Math.max(0,n-1); }
    if(n===0){
      var quick=Date.now()-startT<300;
      if(holding){ send({t:'up',b:'left'}); holding=false; }
      else if(quick&&!moved){
        if(maxN>=2) send({t:'click',b:'right'});
        else { send({t:'click',b:'left'}); lastUp=Date.now(); lux=sx; luy=sy; }
      }
      maxN=0;
    }
    e.preventDefault();
  }
  pad.addEventListener('pointerup',up);
  pad.addEventListener('pointercancel',up);

  document.getElementById('lclick').onclick=function(){ send({t:'click',b:'left'}); };
  document.getElementById('rclick').onclick=function(){ send({t:'click',b:'right'}); };

  // ---- typing ----
  // The box keeps what was typed (until Enter / 160 chars) and each change is
  // diffed against the last one, like the app's keyboard bar. The keyboard's
  // IME then has its context (auto-space after swiped words, suggestions),
  // and composition, voice typing and paste each arrive once, intact.
  var typer=document.getElementById('typer'), prev='';
  // How many PC Backspaces delete a run of text: one per code point, except
  // that an emoji sequence (flag, skin tone, ZWJ family, keycap, ❤️) goes in
  // one press -- the same rule as the browser's own backward delete. Built
  // with RegExp() in a try so browsers without these features still parse.
  var graphemes=null, emojiRe=null;
  try{
    if(window.Intl && Intl.Segmenter){
      emojiRe=new RegExp('[\\p{Extended_Pictographic}\\u{1F1E6}-\\u{1F1FF}\\u20E3]','u');
      graphemes=new Intl.Segmenter();
    }
  }catch(e){ graphemes=null; }
  function codePoints(str){ return str.replace(/[\uDC00-\uDFFF]/g,'').length; }
  function backspaces(str){
    if(!graphemes) return codePoints(str);
    var n=0, segs=Array.from(graphemes.segment(str));
    for(var k=0;k<segs.length;k++){
      var g=segs[k].segment;
      n+=emojiRe.test(g) ? 1 : codePoints(g);
    }
    return n;
  }
  function resetTyper(){ if(typer){ typer.value=''; prev=''; } }
  typer.addEventListener('input',function(){
    // Offline, nothing reaches the PC: don't keep a mirror of text it never
    // got, or later edits would backspace over text the user never typed.
    if(!ready){ resetTyper(); return; }
    var v=typer.value, a=prev, min=Math.min(v.length,a.length), cp=0;
    while(cp<min && v.charAt(cp)===a.charAt(cp)) cp++;
    if(cp && /[\uD800-\uDBFF]/.test(v.charAt(cp-1))) cp--;          // never split an emoji
    if(graphemes && cp){                      // ...nor an emoji sequence
      var segs=Array.from(graphemes.segment(a));
      for(var k=0;k<segs.length;k++){
        var g=segs[k];
        if(g.index<cp && cp<g.index+g.segment.length){
          if(emojiRe.test(g.segment)) cp=g.index;
          break;
        }
      }
    }
    // The PC's caret sits at the end of what was sent, so undo everything after
    // the first difference and retype the rest. (Keeping a common tail would be
    // wrong there: autocorrect "recieve" -> "receive" would leave "recieei".)
    var removed=backspaces(a.substring(cp)), ins=v.substring(cp);
    if(armed.length && removed===0 && ins.length===1){ sendKey(ins.toLowerCase()); }  // e.g. Ctrl+C
    else if(armed.length && removed===1 && !ins){ sendKey('backspace'); }             // e.g. Ctrl+Backspace
    else {
      for(var i=0;i<removed;i++) send({t:'key',k:'backspace'});
      if(ins) send({t:'text',s:ins});
      if(armed.length && (removed||ins)) clearMods();
    }
    if(v.length>160) resetTyper(); else prev=v;
  });
  typer.addEventListener('keydown',function(e){
    if(e.key==='Enter' && (e.isComposing||e.keyCode===229)) return;  // IME confirm, not Enter
    if(e.key==='Backspace'){    // empty box: nothing to diff, delete on the PC directly
      if(typer.value===''){ sendKey('backspace'); e.preventDefault(); }
      return;
    }
    var map={Enter:'enter',Tab:'tab',Escape:'escape',ArrowUp:'up',ArrowDown:'down',
             ArrowLeft:'left',ArrowRight:'right'};
    if(map[e.key]){ sendKey(map[e.key]); e.preventDefault();
      if(e.key==='Enter') resetTyper(); }
  });

  // ---- key buttons: nav + shortcuts + F-keys ----
  var fk=document.getElementById('fkeys');
  for(var i=1;i<=12;i++){ var fb=document.createElement('button');
    fb.className='key'; fb.setAttribute('data-k','f'+i); fb.textContent='F'+i;
    fk.appendChild(fb); }
  Array.prototype.forEach.call(document.querySelectorAll('.keys .key'),function(b){
    if(b.classList.contains('mod')) return;
    b.addEventListener('pointerdown',noteTyping);
    b.addEventListener('click',function(){
      if(b.dataset.m){ send({t:'key',k:b.dataset.k,m:b.dataset.m.split('+')}); clearMods(); }
      else sendKey(b.dataset.k);
      resetTyper();   // the PC's text/caret moved on; the box no longer mirrors it
      refocus();
    });
  });

  // ---- media / presentation (single) + volume (repeat-on-hold) ----
  Array.prototype.forEach.call(document.querySelectorAll('[data-k]'),function(b){
    if(b.closest('.keys')) return;            // nav/shortcut/F-keys wired above
    b.addEventListener('click',function(){ send({t:'key',k:b.dataset.k}); });
  });
  Array.prototype.forEach.call(document.querySelectorAll('[data-rk]'),function(b){
    var timer=null, k=b.dataset.rk;
    function fire(){ send({t:'key',k:k}); }
    function stop(){ if(timer){ clearInterval(timer); timer=null; } }
    b.addEventListener('pointerdown',function(e){ fire(); timer=setInterval(fire,180); e.preventDefault(); });
    b.addEventListener('pointerup',stop);
    b.addEventListener('pointerleave',stop);
    b.addEventListener('pointercancel',stop);
    b.addEventListener('contextmenu',function(e){ e.preventDefault(); });   // held on purpose
  });

  // ---- power ----
  Array.prototype.forEach.call(document.querySelectorAll('[data-power]'),function(b){
    b.addEventListener('click',function(){
      var c=b.dataset.confirm;
      if(c && !window.confirm(c)) return;
      send({t:'power',action:b.dataset.power});
    });
  });

  // ---- clipboard ----
  // Briefly swap a button's label to confirm an action (ms: how long; 0 keeps
  // it until the next flash/unflash). An app button goes back to "Waiting on
  // PC…" rather than its name while one of its launches still waits there.
  function rest(b){ return b._waits ? WAITING : b.dataset.lbl; }
  function flash(b,t,ms){ if(!b.dataset.lbl) b.dataset.lbl=b.textContent;
    clearTimeout(b._ft); b.textContent=t;
    if(ms!==0) b._ft=setTimeout(function(){ b.textContent=rest(b); },ms||1200); }
  function unflash(b){ clearTimeout(b._ft); if(b.dataset.lbl) b.textContent=rest(b); }
  document.getElementById('clipsend').onclick=function(){
    if(!ready){ flash(this,'Not connected'); return; }
    send({t:'clipset',s:document.getElementById('clipbox').value});
    flash(this,'Sent ✓'); };
  document.getElementById('clipgetb').onclick=function(){
    if(!ready){ flash(this,'Not connected'); return; }
    send({t:'clipget'}); };

  // ---- apps ----
  // Each tap carries an id; the PC answers how it went ("launched"): ok, or
  // waiting (a prompt is up on the PC) until ok/failed, or already/busy.
  var WAITING='Waiting on PC…', launchSeq=0,
      launching=Object.create(null);     // id -> {b: its button, w: waiting}
  var LAUNCH_MSG={failed:'Couldn’t open',already:'Still opening…',busy:'PC busy, try again'};
  function onLaunched(m){
    var l=launching[m.id]; if(!l) return;
    var b=l.b, st=m.state;
    if(st==='waiting'){ if(!l.w){ l.w=true; b._waits=(b._waits||0)+1; } flash(b,WAITING,0); return; }
    if(st!=='ok' && !Object.prototype.hasOwnProperty.call(LAUNCH_MSG,st)) return;  // not a final
    delete launching[m.id];
    if(l.w) b._waits--;
    if(st!=='ok') flash(b,LAUNCH_MSG[st],2500);
    else if(l.w) unflash(b);              // done waiting: the name again
  }
  // A new socket never hears the old one's answers: put waiting buttons back.
  function forgetLaunches(){ var old=launching; launching=Object.create(null);
    for(var id in old){ old[id].b._waits=0; unflash(old[id].b); } }
  function renderApps(apps){
    appsLoaded=true;
    var g=document.getElementById('appgrid'); g.innerHTML='';
    var hint=document.getElementById('appshint');
    if(!apps.length){ hint.style.display=''; hint.textContent='No apps configured yet — add them in the PC app list.'; return; }
    hint.style.display='none';
    apps.forEach(function(a){
      var b=document.createElement('button'); b.className='app'; b.textContent=a.name;
      if(a.color) b.style.borderLeftColor='#'+a.color;
      b.addEventListener('click',function(){
        var id=++launchSeq; if(ready) launching[id]={b:b,w:false};
        send({t:'launch',target:a.target,id:id});
        b.classList.add('sent'); setTimeout(function(){ b.classList.remove('sent'); },600); });
      g.appendChild(b);
    });
  }

  // ---- quick view: a one-off screenshot you can pinch/drag to zoom ----
  // Nothing is saved anywhere -- the PNG arrives over the socket, lives in an
  // <img>, and is dropped the moment you close the viewer.
  var shotEl=document.getElementById('shot'),
      simg=document.getElementById('shotimg'),
      shotmsg=document.getElementById('shotmsg'),
      shotStage=document.getElementById('shotstage'),
      shotDisp=document.getElementById('shotdisp'),
      shotOpen=false, MAXZ=12;
  var sc=1, tx=0, ty=0, fit=1, nW=0, nH=0;
  var shotDisplays=[], curDisplay=null;   // null = whole desktop; int = one monitor
  function sApply(){ simg.style.transform='translate('+tx+'px,'+ty+'px) scale('+sc+')'; }
  function sClamp(){
    var w=shotStage.clientWidth, h=shotStage.clientHeight, iw=nW*sc, ih=nH*sc;
    tx = iw<=w ? (w-iw)/2 : Math.min(0,Math.max(w-iw,tx));
    ty = ih<=h ? (h-ih)/2 : Math.min(0,Math.max(h-ih,ty));
  }
  function sFit(){
    var w=shotStage.clientWidth, h=shotStage.clientHeight;
    if(!nW||!nH||!w||!h) return;
    fit=Math.min(w/nW,h/nH); sc=fit; tx=(w-nW*sc)/2; ty=(h-nH*sc)/2; sApply();
  }
  function sZoom(cx,cy,f){
    var ns=Math.min(fit*MAXZ,Math.max(fit,sc*f));
    if(ns===sc) return;
    tx=cx-(cx-tx)*(ns/sc); ty=cy-(cy-ty)*(ns/sc); sc=ns; sClamp(); sApply();
  }
  function onDisplays(list){
    shotDisplays = list || [];
    if(curDisplay===null && shotDisplays.length){
      var p=0;
      for(var i=0;i<shotDisplays.length;i++){ if(shotDisplays[i].primary){ p=i; break; } }
      var d=shotDisplays[p];
      curDisplay = (typeof d.index==='number') ? d.index : p;
    }
    if(shotOpen) renderDispChips();
  }
  function renderDispChips(){
    shotDisp.innerHTML='';
    if(shotDisplays.length<2) return;   // only offer a picker when there's a choice
    shotDisplays.forEach(function(d,i){
      var idx=(typeof d.index==='number')?d.index:i;
      var b=document.createElement('button');
      b.className='chip'+(idx===curDisplay?' on':'');
      b.textContent='Display '+(i+1)+(d.primary?' ★':'');
      b.addEventListener('click',function(){
        curDisplay=idx; renderDispChips(); captureCurrent(); });
      shotDisp.appendChild(b);
    });
  }
  function captureCurrent(){
    simg.style.visibility='hidden'; shotmsg.style.display='';
    shotmsg.textContent='Capturing…'; if(ready) shotPending++;   // one reply per request sent
    send(curDisplay===null ? {t:'shot'} : {t:'shot',display:curDisplay});
  }
  function openShot(){
    if(!ready) return;
    shotOpen=true; shotEl.classList.remove('hidden');
    if(!shotDisplays.length) send({t:'displays'});
    renderDispChips(); captureCurrent();
  }
  function closeShot(){
    shotOpen=false; shotEl.classList.add('hidden');
    simg.removeAttribute('src'); nW=nH=0;     // drop the bytes; nothing kept
  }
  function onShot(m){
    if(!shotOpen) return;
    if(m.err){ shotmsg.style.display='';
      shotmsg.textContent='Couldn’t capture the screen.'; return; }
    simg.onload=function(){
      nW=simg.naturalWidth; nH=simg.naturalHeight;
      simg.style.width=nW+'px'; simg.style.height=nH+'px';
      sFit(); simg.style.visibility='visible'; shotmsg.style.display='none';
    };
    simg.src='data:image/png;base64,'+m.img;
  }
  document.getElementById('shotbtn').onclick=openShot;
  document.getElementById('shotclose').onclick=closeShot;
  document.getElementById('shotref').onclick=captureCurrent;
  document.getElementById('shotin').onclick=function(){
    sZoom(shotStage.clientWidth/2,shotStage.clientHeight/2,1.6); };
  document.getElementById('shotout').onclick=function(){
    sZoom(shotStage.clientWidth/2,shotStage.clientHeight/2,1/1.6); };

  // pan (1 finger) + pinch (2 fingers) + double-tap to toggle zoom
  var sp={}, sn=0, sDist=0, lastTap=0, sMoved=false;
  function spList(){ return Object.keys(sp).map(function(k){return sp[k];}); }
  function rectXY(e){ var r=shotStage.getBoundingClientRect();
    return {x:e.clientX-r.left,y:e.clientY-r.top}; }
  shotStage.addEventListener('pointerdown',function(e){
    shotStage.setPointerCapture(e.pointerId);
    var p=rectXY(e); sp[e.pointerId]={x:p.x,y:p.y}; sn++; sMoved=false;
    if(sn===2){ var a=spList(); sDist=Math.hypot(a[0].x-a[1].x,a[0].y-a[1].y); }
    e.preventDefault();
  });
  shotStage.addEventListener('pointermove',function(e){
    var p=sp[e.pointerId]; if(!p) return; var q=rectXY(e);
    if(sn>=2){
      p.x=q.x; p.y=q.y;
      var a=spList(), d=Math.hypot(a[0].x-a[1].x,a[0].y-a[1].y),
          mx=(a[0].x+a[1].x)/2, my=(a[0].y+a[1].y)/2;
      if(sDist>0) sZoom(mx,my,d/sDist);
      sDist=d; sMoved=true;
    } else {
      var dx=q.x-p.x, dy=q.y-p.y; p.x=q.x; p.y=q.y;
      if(Math.abs(dx)>2||Math.abs(dy)>2) sMoved=true;
      tx+=dx; ty+=dy; sClamp(); sApply();
    }
    e.preventDefault();
  });
  function sUp(e){
    if(sp[e.pointerId]){ delete sp[e.pointerId]; sn=Math.max(0,sn-1); }
    if(sn<2) sDist=0;
    if(sn===0 && !sMoved){
      var now=Date.now(), p=rectXY(e);
      if(now-lastTap<300){ if(sc>fit*1.5) sFit(); else sZoom(p.x,p.y,4); lastTap=0; }
      else lastTap=now;
    }
    e.preventDefault();
  }
  shotStage.addEventListener('pointerup',sUp);
  shotStage.addEventListener('pointercancel',sUp);
  // a finger held still must not open the browser's image/text long-press menu
  ['pad','shotstage'].forEach(function(id){
    document.getElementById(id).addEventListener('contextmenu',function(e){ e.preventDefault(); }); });
  // iOS only shows :active press states once a touch listener exists
  document.addEventListener('touchstart',function(){},{passive:true});
  window.addEventListener('resize',function(){ if(shotOpen&&nW) sFit(); });
  window.addEventListener('keydown',function(e){
    if(e.key==='Escape'&&shotOpen) closeShot(); });

  // ---- JawnPlay: now playing + library (JAWNPLAY_PROTOCOL.md §7.11) ----
  // The phone's jp frames over this socket. State is polled one request at a
  // time, ~1 s apart, only while this tab is on screen. The library and a
  // show's episodes come on the bulk lane and stay in memory for the page's
  // life, refetched only when the snapshot's lib_rev moves. Starting something
  // brings JawnPlay to the front, full screen, once JawnPlay says it ran.
  var JP_GET='https://jawnston.com/jawnplay/',
      JP_STATUSES=['not_installed','not_running','old','starting','attention','unavailable'],
      JP_GONE='That’s no longer in JawnPlay’s library.',
      JP_NOLIB='Update JawnPlay on the PC to browse its library.',
      JP_BUSY='The PC is busy. Try that again.',
      JP_WORDS={playing:'PLAYING',paused:'PAUSED',ended:'ENDED'};
  var JP_CARD={
    checking:['Connecting to JawnPlay…',''],
    not_installed:['JawnPlay isn’t on this PC','JawnPlay is a free player for your movies '+
      'and shows, and this page works as its remote. The button opens its download page on the PC.'],
    not_running:['JawnPlay isn’t open','Open it on the PC to control it from here.'],
    old:['Update JawnPlay to use phone control','This JawnPlay is too old for the remote: '+
      'update it on the PC. Meanwhile the Media tab’s play/pause and skip buttons still reach it.'],
    starting:['Starting JawnPlay…',''],
    attention:['JawnPlay needs you on the PC','It’s showing a question or a setup window. '+
      'Answer it on the PC, then come back.'],
    unavailable:['Phone control isn’t working in JawnPlay','Restart JawnPlay on the PC.']};
  var JP_NOTHING={next:'There’s no next episode.',prev:'There’s no previous episode.',
    skip_intro:'There’s no intro to skip right now.',play_continue:'Nothing to continue.',
    upnext_play:'Up next has already gone.',upnext_cancel:'Up next has already gone.',
    cancel_stream:'Nothing to cancel.'};
  var caps={}, curTab='touch';
  var J={seq:0,status:'checking',smsg:'',s:null,at:0,busy:0,launchUntil:0,
    pollId:null,pollT:null,tickT:null,lineT:null,view:'now',libTop:0,
    hold:{},posBase:0,posAt:0,posHold:0,upLeft:0,dragging:false,volDrag:false,
    volId:null,volPend:null,volT:null,seekId:null,seekPend:null,seekT:null,
    starts:{},          // request id -> cmd of a start (its present waits on it)
    ops:{},             // queued op -> 1: present once a snapshot says it ran
    mine:{},            // queued ops of ours: a failure is shown
    presents:{},        // present id -> {again}
    noPresent:false,frontAt:0,
    lib:null,libIdx:{},acc:null,libId:null,libT:null,libAt:0,libRetry:0,libBusy:false,
    libNo:false,restarts:0,
    eps:{},epsLru:[],epsK:null,epsId:null,epsReqK:null,epsT:null,epsAt:0,epsSeen:null,
    epsRetry:0,epsBusy:false,epsScroll:false,
    hist:0,             // history entries of ours under the current one (Back)
    arm:null,armT:null};  // the Start over link a first tap armed: {act,id}
  function $(id){ return document.getElementById(id); }
  function jpEl(tag,cls,text){ var e=document.createElement(tag);
    if(cls) e.className=cls; if(text!=null) e.textContent=text; return e; }
  function jpShow(id,on){ $(id).classList.toggle('hidden',!on); }
  function jpFmt(ms){ var t=Math.max(0,Math.floor(ms/1000)), h=Math.floor(t/3600),
      m=Math.floor(t%3600/60), s=t%60;
    return (h ? h+':'+(m<10?'0':'') : '')+m+':'+(s<10?'0':'')+s; }
  function jpAny(o){ for(var k in o) return true; return false; }
  function jpDialog(t){ return t ? 'JawnPlay has a dialog open on the PC: '+t
                                 : 'JawnPlay has a dialog open on the PC.'; }
  function jpErrText(cmd,err,msg){
    if(err==='unknown_cmd') return 'Update JawnPlay on the PC to use that.';
    if(msg) return msg;
    if(err==='nothing') return JP_NOTHING[cmd]||'Nothing to do there.';
    if(err==='not_ready') return 'Nothing is loaded in JawnPlay.';
    if(err==='not_downloaded') return 'That part hasn’t downloaded yet.';
    if(err==='not_found') return JP_GONE;
    if(err==='bad_args') return 'JawnPlay didn’t understand that.';
    return 'JawnPlay couldn’t do that.'; }
  function jpLine(t){ var l=$('jpline'); l.textContent=t; clearTimeout(J.lineT);
    J.lineT=setTimeout(function(){ l.textContent=''; },4000); }
  // Refused for a dialog: the banner says so while the snapshot shows it.
  function jpDialogLine(t){ if(!(J.s && J.s.modal)) jpLine(jpDialog(t)); }

  function jpOn(){ return curTab==='jp' && !document.hidden && ready && !!caps.jp; }
  function jpSend(cmd,args,bulk){
    if(!ready){ jpLine('Not connected to the PC.'); return null; }
    var o={t:'jp',cmd:cmd,id:++J.seq};
    if(bulk) o.lane='bulk';
    for(var a in args){ if(args[a]!==undefined) o[a]=args[a]; }
    send(o); return o.id; }
  // Player commands only while JawnPlay answers (a tap racing a status change).
  function jpCmd(cmd,args){ return J.status==='ready' ? jpSend(cmd,args) : null; }
  // Starts something new: once it has run, JawnPlay comes to the front.
  function jpStart(cmd,args){ var id=jpCmd(cmd,args); if(id!==null) J.starts[id]=cmd; return id; }

  // A new socket hears none of the old one's replies. The library cache stays.
  function jpReset(){
    clearTimeout(J.pollT); clearTimeout(J.volT); clearTimeout(J.seekT);
    clearTimeout(J.libT); clearTimeout(J.epsT); jpTicker(false);
    J.pollT=J.pollId=null; J.status='checking'; J.smsg=''; J.busy=0; J.launchUntil=0;
    J.hold={}; J.posHold=0; J.volId=J.volPend=J.seekId=J.seekPend=null;
    J.starts={}; J.ops={}; J.mine={}; J.presents={};
    J.acc=J.libId=J.epsId=null; J.libRetry=J.epsRetry=0; }
  function jpCaps(){
    $('jptab').classList.toggle('hidden',!caps.jp);
    if(!caps.jp && curTab==='jp') showTab('media'); }
  function jpVisible(){
    if(!jpOn()){ jpStop(); return; }
    jpTicker(true);
    if(J.pollId===null && !J.pollT) jpPoll();
    jpRender(); }
  function jpStop(){
    clearTimeout(J.pollT); J.pollT=J.pollId=null; jpTicker(false);
    // A start still waiting to be seen done: no poll will say now, and
    // JawnPlay runs a present after that command anyway.
    if(jpAny(J.ops)){ J.ops={}; jpPresent(false); } }
  function jpTicker(on){
    if(on && !J.tickT) J.tickT=setInterval(jpDrawPos,250);
    else if(!on && J.tickT){ clearInterval(J.tickT); J.tickT=null; } }
  function jpPoll(){
    clearTimeout(J.pollT); J.pollT=J.pollId=null;
    if(!jpOn()) return;
    J.pollId=jpSend('state');
    J.pollT=setTimeout(function(){         // no answer: count it like "busy"
      J.pollT=J.pollId=null; J.busy++; jpRender(); jpPoll(); },4500); }
  function jpKick(){ if(J.pollId===null) jpPoll(); }

  // ---- replies ----
  function jpOnFrame(m){
    var cmd=String(m.cmd||''), id=m.id, ok=m.ok===true, err=m.err||'', msg=m.msg||'';
    if(cmd==='state'){
      if(id==null || id!==J.pollId) return;          // not the current poll
      clearTimeout(J.pollT); J.pollT=J.pollId=null;
      if(ok) jpApply(m);
      else if(JP_STATUSES.indexOf(err)>=0) jpStatus(err,msg);
      else J.busy++;                                 // busy, expired, closing…
      if(jpOn()) J.pollT=setTimeout(jpPoll,1000);
      jpRender(); return;
    }
    if(cmd==='library'){ jpOnLibrary(m); return; }
    if(cmd==='episodes'){ jpOnEpisodes(m); return; }
    if(cmd==='present'){ jpOnPresent(m); return; }
    // Before the state below: a waiting volume or seek goes out now, so its
    // value stays held while that snapshot is applied.
    if(id!=null && id===J.volId) jpVolDone();
    if(id!=null && id===J.seekId) jpSeekDone();
    var start=J.starts[id]; delete J.starts[id];
    if(ok){
      if(m.state) jpApply(m);
      var op=(m.queued===true && typeof m.op==='number') ? m.op : null;
      if(op!==null) J.mine[op]=1;
      if(start){
        if(J.view!=='now') jpView('now');
        if(op===null) jpPresent(false);              // done already (Watch again)
        else if(jpOn()){ J.ops[op]=1; jpKick(); }    // once a snapshot says it ran
        else jpPresent(false);                       // no polls to wait for
      }
    } else {
      jpDrop(cmd);
      if(m.state) jpApply(m);
      jpError(cmd,err,msg);
    }
    jpRender(); }
  function jpApply(m){
    var s=m.state; if(!s || typeof s!=='object') return;
    var now=Date.now(), prev=J.s, local=jpPos(), h=J.hold;
    J.status='ready'; J.smsg=''; J.launchUntil=0; J.busy=0;
    // Optimistic values last until a snapshot agrees or 1.5 s pass. A volume
    // or seek still on its way keeps its own (any snapshot predates it).
    if(h.st && (s.st===h.st.v || now>h.st.until)) delete h.st;
    if(h.muted && (s.muted===h.muted.v || now>h.muted.until)) delete h.muted;
    if(h.vol && J.volId===null && !J.volPend && (s.vol===h.vol.v || now>h.vol.until)) delete h.vol;
    if(prev && prev.ver!==s.ver) J.libNo=false;      // JawnPlay updated meanwhile
    var moved=prev && (prev.title!==s.title || prev.ep!==s.ep);
    if(J.posHold && (moved || (J.seekId===null && J.seekPend===null &&
        (Math.abs((s.pos||0)-local)<=1500 || now>J.posHold)))) J.posHold=0;
    J.s=s; J.at=now;
    if(!J.posHold){ J.posBase=s.pos||0; J.posAt=now; }
    J.upLeft=(s.upnext && s.upnext.left_ms) || 0;
    var op=s.last_op, n=op && op.op;
    if(typeof n==='number'){
      jpPresentFor(n, op.ok===true);
      if(J.mine[n] && op.ok!==true){
        if(op.err==='dialog') jpDialogLine(op.msg||'');
        else jpLine(jpErrText(op.cmd||'', op.err||'error', op.msg||'')); }
      for(var k in J.mine){ if(+k<=n) delete J.mine[k]; }
    }
    jpLibCheck(); }
  // Deferred op n ran (ok or not). JawnPlay runs them in order, so every one
  // of ours up to it has too: one present for them all, unless n is ours and
  // failed.
  function jpPresentFor(n,ok){
    var go=false;
    for(var p in J.ops){ if(+p>n) continue; if(+p<n || ok) go=true; delete J.ops[p]; }
    if(go) jpPresent(false); }
  function jpPresent(again){
    if(J.noPresent || J.status!=='ready' || !ready) return;
    var id=jpSend('present',{fs:true}); if(id!==null) J.presents[id]={again:again}; }
  function jpOnPresent(m){
    var p=J.presents[m.id]; if(!p) return; delete J.presents[m.id];
    if(m.state) jpApply(m);
    if(m.ok===true){
      var why=m.front_why;
      if(m.front===false && why!=='gone' && why!=='error' && Date.now()-J.frontAt>60000){
        J.frontAt=Date.now();
        jpLine(why==='locked' ? 'The PC is locked. Unlock it to see JawnPlay.'
          : 'Couldn’t bring JawnPlay to the front. Click it on the PC’s taskbar.'); }
    } else if(m.err==='unknown_cmd'){ J.noPresent=true; J.ops={}; }   // for the page's life
    else if((m.err==='expired' || m.err==='busy') && !p.again) jpPresent(true);  // never ran
    else if(JP_STATUSES.indexOf(m.err)>=0) jpStatus(m.err,m.msg||'');
    jpRender(); }
  function jpStatus(code,msg){
    if(code==='not_running' && Date.now()<J.launchUntil) return;   // not up yet
    J.launchUntil=0; J.status=code; J.smsg=msg; J.busy=0;
    J.ops={}; J.mine={};         // a JawnPlay that comes back numbers ops afresh
  }
  function jpDrop(cmd){          // a refused command's optimistic value goes
    if(cmd==='play' || cmd==='pause') delete J.hold.st;
    else if(cmd==='mute') delete J.hold.muted;
    else if(cmd.indexOf('vol_')===0){ if(J.volId===null && !J.volPend) delete J.hold.vol; }
    else if(cmd.indexOf('seek_')===0 && J.seekId===null && J.seekPend===null) J.posHold=0; }
  function jpError(cmd,err,msg){
    if(JP_STATUSES.indexOf(err)>=0){ if(cmd==='launch') J.launchUntil=0; jpStatus(err,msg); return; }
    if(cmd==='launch' && J.launchUntil){ J.launchUntil=0; J.status='not_running'; J.smsg=''; }
    if(err==='superseded') return;
    if(err==='busy' || err==='expired' || err==='closing' || err==='auth'){
      // A newer volume or seek is already on its way: no need to retry.
      if(cmd.indexOf('vol_')===0 && (J.volId!==null || J.volPend)) return;
      if(cmd==='seek_to' && (J.seekId!==null || J.seekPend!==null)) return;
      jpLine(JP_BUSY); return; }
    if(err==='dialog'){ jpDialogLine(msg); return; }
    if(err==='not_found'){ jpLine(JP_GONE); jpLibFetch(true);
      if(J.view==='eps' && J.epsK) jpEpsFetch(J.epsK,false); return; }
    jpLine(jpErrText(cmd,err,msg)); }

  // ---- now playing ----
  function jpSt(){ return J.hold.st ? J.hold.st.v : (J.s ? J.s.st : 'idle'); }
  function jpVolV(){ return J.hold.vol ? J.hold.vol.v : (J.s && J.s.vol) || 0; }
  function jpMutedV(){ return J.hold.muted ? J.hold.muted.v : !!(J.s && J.s.muted); }
  function jpHold(k,v){ J.hold[k]={v:v,until:Date.now()+1500}; }
  // Media time since `from`, while it plays; it stops moving 6 s after the
  // last snapshot if JawnPlay goes quiet.
  function jpRun(from){ var s=J.s;
    if(!s || jpSt()!=='playing' || s.buffering) return 0;
    return Math.max(0, Math.min(Date.now(), J.at+6000)-from) * (s.rate>0 ? s.rate : 1); }
  function jpPos(){ var s=J.s; if(!s) return 0;
    var p=J.posBase+jpRun(J.posAt); return s.dur>0 ? Math.min(p,s.dur) : p; }
  function jpPlayPause(){
    var st=jpSt(), now=Date.now();
    J.posBase=jpPos(); J.posAt=now;              // freeze or restart from here
    if(st==='playing'){ if(jpCmd('pause')!==null) jpHold('st','paused'); }
    else if(st==='ended'){                       // Watch again: a start
      if(jpStart('play')!==null){ jpHold('st','playing'); J.posBase=0; J.posHold=now+1500; } }
    else if(jpCmd('play')!==null) jpHold('st','playing');
    jpRender(); }
  function jpSeekBy(d){ var s=J.s; if(!s || jpCmd('seek_by',{ms:d})===null) return;
    var p=Math.max(0,jpPos()+d); if(s.dur>0) p=Math.min(p,s.dur);
    J.posBase=p; J.posAt=Date.now(); J.posHold=J.posAt+1500; jpDrawPos(); }
  // Latest value wins: one seek_to and one vol_set out at a time.
  function jpSeekTo(ms){ if(J.status!=='ready') return;
    J.posBase=ms; J.posAt=Date.now(); J.posHold=J.posAt+1500;
    if(J.seekId!==null) J.seekPend=ms; else jpSeekGo(ms);
    jpDrawPos(); }
  function jpSeekGo(ms){ clearTimeout(J.seekT); J.seekId=jpSend('seek_to',{ms:ms});
    if(J.seekId!==null) J.seekT=setTimeout(jpSeekDone,4500); }
  function jpSeekDone(){ clearTimeout(J.seekT); J.seekId=null;
    if(J.seekPend!==null){ var ms=J.seekPend; J.seekPend=null; jpSeekGo(ms); } }
  function jpVolSet(v,quiet){ if(J.status!=='ready') return; jpHold('vol',v);
    if(J.volId!==null) J.volPend={v:v,q:quiet}; else jpVolGo(v,quiet);
    jpDrawVol(); }
  function jpVolGo(v,q){ clearTimeout(J.volT); J.volId=jpSend('vol_set',{v:v,quiet:q});
    if(J.volId!==null) J.volT=setTimeout(jpVolDone,4500); }
  function jpVolDone(){ clearTimeout(J.volT); J.volId=null;
    var p=J.volPend; if(p){ J.volPend=null; jpVolGo(p.v,p.q); } }
  function jpMute(){ var on=!jpMutedV(); if(jpCmd('mute',{on:on})!==null) jpHold('muted',on); jpDrawVol(); }

  function jpRender(){
    if(curTab!=='jp') return;                    // drawn when the tab shows
    var s=J.s, up=J.status==='ready' && !!s, bar='';
    if(up && s.modal) bar=jpDialog(s.modal);
    else if(up && J.busy>=3) bar='The PC is busy. Waiting for JawnPlay…';
    $('jpbar').textContent=bar;
    jpShow('jpnav',up); jpShow('jpcard',!up);
    jpShow('jpnow',up && J.view==='now'); jpShow('jplib',up && J.view==='lib');
    jpShow('jpeps',up && J.view==='eps');
    jpShow('jplibtools',up && J.view==='lib' && jpLibOk()); jpShow('jpepnav',up && J.view==='eps');
    if(!up){ jpCard(); return; }
    $('jpnavnow').classList.toggle('on',J.view==='now');
    $('jpnavlib').classList.toggle('on',J.view!=='now');
    if(J.view==='now') jpDrawNow();
    else if(J.view==='lib') jpLibChrome();
    else jpEpsChrome(); }
  function jpCard(){
    var c=JP_CARD[J.status]||JP_CARD.checking, p=c[1];
    if(J.status==='starting' && J.smsg==='waiting_qbit') p='Waiting for qBittorrent…';
    $('jpch').textContent=c[0]; $('jpcp').textContent=p; jpShow('jpcp',!!p);
    jpShow('jpspin',J.status==='checking' || J.status==='starting');
    jpShow('jpget',J.status==='not_installed'); jpShow('jpopen',J.status==='not_running'); }
  function jpDrawNow(){
    var s=J.s, st=jpSt(), idle=st==='idle';
    jpShow('jpprep',!!s.preparing); jpShow('jpidle',idle); jpShow('jpplayer',!idle);
    if(idle){
      $('jpidlep').textContent=s.cont ? 'Pick up where you left off:'
        : 'Start something in JawnPlay on the PC'+(jpLibOk() ? ', or pick it from the Library.' : '.');
      $('jpcont').textContent='▶ '+(s.cont||''); jpShow('jpcont',!!s.cont);
      return; }
    var word=st==='ended' ? 'ENDED' : s.buffering ? 'BUFFERING' : (JP_WORDS[st]||String(st).toUpperCase());
    $('jpword').textContent=word+(s.streaming ? ' · STREAMING' : '');
    $('jptitle').textContent=s.title||'Untitled';
    $('jpep').textContent=s.ep||'';
    // A stream is being prepared while the finished episode is still loaded:
    // replaying or seeking that one would play it unseen under "Preparing".
    var out=!!s.preparing && st==='ended';
    $('jpprev').disabled=!s.prev; $('jpnext').disabled=!s.next;
    $('jpback').disabled=$('jpfwd').disabled=$('jppp').disabled=out;
    $('jppp').textContent=st==='playing' ? 'Pause' : st==='ended' ? 'Watch again' : 'Play';
    $('jpseek').disabled=out || !(s.dur>0);
    jpShow('jpintro',!!s.intro); jpShow('jpup',!!s.upnext);
    if(s.upnext) $('jpupl').textContent=s.upnext.label||'Next episode';
    $('jpfs').textContent=s.fs ? 'Exit fullscreen' : 'Fullscreen';
    jpDrawPos(); jpDrawVol(); }
  function jpDrawPos(){
    var s=J.s; if(!s || curTab!=='jp' || J.view!=='now' || J.status!=='ready') return;
    var seek=$('jpseek'), dur=s.dur>0 ? s.dur : 0, p=jpPos();
    seek.max=dur||1;
    if(!J.dragging) seek.value=Math.min(p,dur);
    $('jppos').textContent=jpFmt(J.dragging ? +seek.value : p);
    $('jpdur').textContent=dur ? jpFmt(dur) : '–:––';
    if(s.upnext) $('jpupt').textContent='Plays in '+
      Math.ceil(Math.max(0,J.upLeft-jpRun(J.at))/1000)+' s'; }
  function jpDrawVol(){
    if(!J.s) return; var v=jpVolV(), muted=jpMutedV();
    if(!J.volDrag) $('jpvol').value=v;
    $('jpvoll').textContent=muted && !J.volDrag ? 'Muted' : v+'%';
    $('jpmute').textContent=muted ? 'Unmute' : 'Mute'; }

  // ---- library ----
  function jpLibOk(){ return !J.libNo && !!J.s && typeof J.s.lib_rev==='string'; }
  // Download state, then ✓, then progress (protocol §7.9).
  function jpMark(it){
    if(it.st && it.st!=='ready'){ var d=(it.dl|0)+'%';
      switch(it.st){
        case 'downloading': return ['↓ '+d,'b'];
        case 'stalled': return ['Stalled '+d,'a'];
        case 'checking': return ['Checking '+d,'b'];
        case 'queued': return ['Queued',''];
        case 'paused': return ['Paused '+d,''];
        case 'error': return ['Error','r'];
        default: return [d,'']; } }
    if(it.eps>0 && it.watched>=it.eps) return ['✓','ok'];
    if(it.prog) return [it.kind==='show' ? (it.watched|0)+'/'+it.eps : '•','b'];
    return ['','']; }
  function jpLibFetch(force){            // force: from scratch, now
    if(!jpLibOk() || !ready || (J.libId!==null && !force)) return;
    J.acc=null; J.libAt=Date.now();
    J.libId=jpSend('library',{since:!force && J.lib ? J.lib.rev : undefined},true);
    jpLibWait(); }
  function jpLibWait(){ clearTimeout(J.libT);
    if(J.libId!==null) J.libT=setTimeout(function(){ J.libId=null; jpLibBusy(); },20000); }
  function jpLibCheck(){                 // on every snapshot
    if(!jpOn() || !jpLibOk()) return;
    var rev=J.s.lib_rev, now=Date.now();
    if(J.view==='lib' && J.libId===null && (!J.lib || J.lib.rev!==rev) && now-J.libAt>=5000)
      jpLibFetch(false);
    if(J.view==='eps' && J.epsK && J.epsId===null && J.epsSeen!==rev && now-J.epsAt>=2000)
      jpEpsFetch(J.epsK,true); }
  function jpOnLibrary(m){
    if(m.id==null || m.id!==J.libId) return;
    clearTimeout(J.libT); J.libId=null;
    var err=m.err||'';
    if(m.ok===true){
      J.libRetry=0; J.libBusy=false;
      if(m.same===true){
        if(J.lib) jpRender(); else jpLibFetch(true);
        return; }
      var items=Array.isArray(m.items) ? m.items : [], off=m.offset|0;
      if(off===0) J.acc={rev:m.rev,sort:m.sort||'',items:items};
      else if(!J.acc || J.acc.rev!==m.rev || J.acc.items.length!==off){ jpLibRestart(); return; }
      else J.acc.items=J.acc.items.concat(items);
      if(typeof m.next_offset==='number' && m.next_offset>off){   // the next page of this rev
        J.libId=jpSend('library',{offset:m.next_offset,rev:J.acc.rev},true);
        jpLibWait(); return; }
      var L=J.acc; J.acc=null; J.restarts=0;  // whole: only now does it replace the list
      L.items=L.items.filter(function(it){ return it && typeof it.k==='string'; });
      J.lib=L; J.libIdx={};
      L.items.forEach(function(it){ J.libIdx[it.k]=it; });
      jpDrawList(); jpRender();
      return; }
    if(err==='not_found'){ jpLibRestart(); return; }  // that rev is gone: from the top
    if(err==='unknown_cmd'){ J.libNo=true; jpRender(); return; }
    if(err==='busy' || err==='expired'){ jpLibBusy(); return; }
    if(JP_STATUSES.indexOf(err)>=0){ jpStatus(err,m.msg||''); jpRender(); return; }
    jpLine(jpErrText('library',err,m.msg||'')); }
  function jpLibRestart(){ J.acc=null;
    if(++J.restarts>3){ J.restarts=0; jpLibBusy(); return; }
    jpLibFetch(true); }
  // Busy: keep showing what we have, try once more in 2 s, then say so.
  function jpLibBusy(){
    if(!J.libRetry){ J.libRetry=1;
      setTimeout(function(){ if(J.libId===null) jpLibFetch(!J.lib); },2000); }
    else { J.libRetry=0; J.libBusy=true; jpRender(); } }
  // Switch views; the list keeps its scroll position, the others open at the top.
  function jpView(v){
    var p=$('jppanel'); if(J.view==='lib') J.libTop=p.scrollTop;
    jpDisarm(); J.view=v; jpRender(); p.scrollTop=v==='lib' ? J.libTop : 0; jpHistSync(); }
  // Back goes up a view. Library and Episodes each sit one history entry
  // deeper than Now playing, so the phone's Back steps up instead of leaving
  // the page (which reloads it and reconnects). Entries are pushed only from
  // taps (Chrome's Back skips entries a page pushes on its own) and only while
  // this tab shows: going up, or to another tab, steps back over them.
  var JP_DEPTH={now:0,lib:1,eps:2};
  function jpHistSync(){
    var want=curTab==='jp' ? JP_DEPTH[J.view]|0 : 0, h=J.hist;
    if(want===h) return;
    try{
      if(want>h){ for(var d=h+1; d<=want; d++) history.pushState({jp:d},''); }
      else history.go(want-h);
    }catch(e){ return; }
    J.hist=want; }
  window.addEventListener('popstate',function(e){
    var d=(e.state && e.state.jp)|0;
    if(d===J.hist) return;                  // our own step back arriving
    J.hist=d;
    if(curTab==='jp'){
      var v=d>=2 && J.epsK ? 'eps' : d>=1 ? 'lib' : 'now';
      if(v!==J.view){ if(v==='lib') jpOpenLib(); else jpView(v); return; } }
    jpHistSync(); });                       // a stray Forward: back where we are
  function jpOpenLib(){
    jpView('lib');
    if(jpLibOk() && J.libId===null && (!J.lib || J.lib.rev!==J.s.lib_rev)) jpLibFetch(false); }
  function jpLibChrome(){
    var ok=jpLibOk(), L=J.lib, msg='';
    if(!ok) msg=JP_NOLIB;                 // no lib_rev: a JawnPlay from before P2
    else if(!L && !J.libBusy) msg='Loading the library…';
    $('jplibmsg').textContent=msg; jpShow('jplibmsg',!!msg);
    jpShow('jplibbar',ok && J.libBusy); jpShow('jplist',ok && !!L);
    $('jpsort').textContent=ok && L && L.sort ? 'Sorted like the PC: '+L.sort : ''; }
  // A refetch mid-tap would swap the row out from under the finger and lose
  // the tap: while one is down on a list, its redraw waits for the lift.
  var jpHeld=0, jpDirty={};             // jpHeld: when the finger went down
  function jpLater(fn){                  // (a lift we never heard of lapses)
    if(jpHeld && Date.now()-jpHeld<5000){ jpDirty[fn.name]=fn; return true; }
    return false; }
  function jpLift(){ if(!jpHeld) return; jpHeld=0;
    var d=jpDirty; jpDirty={}; for(var k in d) d[k](); }
  function jpDrawList(){
    if(jpLater(jpDrawList)) return;
    var box=$('jplist'), L=J.lib; box.textContent='';
    if(!L) return;
    var raw=$('jpq').value.trim(), q=raw.toLowerCase(), n=0, f=document.createDocumentFragment();
    L.items.forEach(function(it){
      if(q && String(it.title||'').toLowerCase().indexOf(q)<0) return;
      n++;
      var r=jpEl('div','jprow'); r.dataset.act='open'; r.dataset.id=it.k;
      r.setAttribute('role','button'); r.tabIndex=0;
      var main=jpEl('div','jpmain');
      main.appendChild(jpEl('div','jpt',(it.now ? '▶ ' : '')+(it.title||'Untitled')));
      if(it.sub) main.appendChild(jpEl('div','jps',it.sub));
      r.appendChild(main);
      var mk=jpMark(it); if(mk[0]) r.appendChild(jpEl('div','jpm '+mk[1],mk[0]));
      if(it.over){ var b=jpOverLink('over',it.k); b.title=it.over; r.appendChild(b); }
      f.appendChild(r); });
    if(!n) f.appendChild(jpEl('div','hint',L.items.length ? 'No matches for "'+raw+'".'
                                                          : 'Nothing in JawnPlay’s library yet.'));
    box.appendChild(f); }
  // Start over drops the PC's resume point for good, and a row's link sits
  // beside the row's own tap, which resumes: a first tap only arms it ("Tap
  // again"), a second within 4 s sends it. Kept in J, so a redraw keeps it.
  function jpArmed(act,id){ var a=J.arm; return !!a && a.act===act && a.id===id; }
  function jpOverLink(act,id){
    var on=jpArmed(act,id), b=jpEl('button','jplink'+(on ? ' arm' : ''),on ? 'Tap again' : 'Start over');
    b.dataset.act=act; b.dataset.id=id; return b; }
  function jpArm(act,id,b){
    jpDisarm(); J.arm={act:act,id:id}; J.armT=setTimeout(jpDisarm,4000);
    b.textContent='Tap again'; b.classList.add('arm');
    jpLine('Tap again to start over from 0:00.'); }
  function jpDisarm(){
    clearTimeout(J.armT); J.armT=null; if(!J.arm) return; J.arm=null;
    Array.prototype.forEach.call(document.querySelectorAll('.jplink.arm'),function(b){
      b.classList.remove('arm'); b.textContent='Start over'; }); }

  // ---- a show's episodes ----
  function jpOpenEps(k){            // shown first, so its row can scroll into view
    J.epsK=k; J.epsScroll=true; J.epsBusy=false; J.epsRetry=0;
    jpView('eps'); jpDrawEps(); jpEpsFetch(k,false); }
  function jpEpsFetch(k,since){
    if(!jpLibOk() || !ready) return;
    var c=J.eps[k]; clearTimeout(J.epsT);
    J.epsAt=Date.now(); J.epsSeen=J.s.lib_rev; J.epsReqK=k;
    J.epsId=jpSend('episodes',{k:k,since:since && c ? c.rev : undefined},true);
    if(J.epsId!==null) J.epsT=setTimeout(function(){ J.epsId=null; jpEpsBusy(); },20000); }
  function jpOnEpisodes(m){
    if(m.id==null || m.id!==J.epsId) return;
    clearTimeout(J.epsT); J.epsId=null;
    var k=J.epsReqK, here=J.view==='eps' && J.epsK===k, err=m.err||'';
    if(m.ok===true){
      J.epsRetry=0; J.epsBusy=false;
      if(m.same===true && !J.eps[k]){ jpEpsFetch(k,false); return; }
      if(m.same!==true){
        J.eps[k]=m; var i=J.epsLru.indexOf(k); if(i>=0) J.epsLru.splice(i,1);
        J.epsLru.push(k); while(J.epsLru.length>20) delete J.eps[J.epsLru.shift()]; }
      if(here){ jpDrawEps(); jpRender(); }
      return; }
    if(err==='not_found'){ delete J.eps[k]; jpLibFetch(true);
      if(here){ jpLine(JP_GONE); jpOpenLib(); } return; }
    if(err==='unknown_cmd'){ J.libNo=true; jpRender(); return; }
    if(err==='busy' || err==='expired'){ jpEpsBusy(); return; }
    if(JP_STATUSES.indexOf(err)>=0){ jpStatus(err,m.msg||''); jpRender(); return; }
    if(here) jpLine(jpErrText('episodes',err,m.msg||'')); }
  function jpEpsBusy(){
    if(!J.epsRetry){ J.epsRetry=1;
      setTimeout(function(){ if(J.epsId===null && J.view==='eps' && J.epsK) jpEpsFetch(J.epsK,true); },2000); }
    else { J.epsRetry=0; J.epsBusy=true; jpRender(); } }
  function jpEpsChrome(){
    var r=J.eps[J.epsK];
    jpShow('jpepbar',J.epsBusy); jpShow('jpeplist',!!r || !J.epsBusy);
    if(!r) jpDrawEps(); }
  function jpEpRight(e){
    if(!e.ready) return e.dl===100 ? ['Missing from disk','r'] : ['Downloading '+(e.dl|0)+'%','b'];
    if(e.watched) return ['✓ Watched','ok'];
    if(e.resume>0) return ['Resume '+jpFmt(e.resume),'b'];
    return ['','']; }
  function jpDrawEps(){
    if(jpLater(jpDrawEps)) return;
    var k=J.epsK, r=J.eps[k], it=J.libIdx[k]||{}, box=$('jpeplist'), pl=r && r.play;
    var sub=(r ? r.sub : it.sub)||'';
    $('jpept').textContent=(r ? r.title : it.title)||'';
    $('jpeps2').textContent=sub;
    $('jpepplay').textContent=pl ? '▶ '+pl.text : ''; jpShow('jpepplay',!!pl);
    $('jpepover').textContent=pl && pl.over || ''; jpShow('jpepover',!!(pl && pl.over));
    box.textContent='';
    if(!r){ if(!J.epsBusy) box.appendChild(jpEl('div','hint','Loading episodes…')); return; }
    var f=document.createDocumentFragment(), hl=null;
    (r.seasons||[]).forEach(function(se){
      var mk=se.st && se.st!=='ready' ? jpMark({st:se.st,dl:se.dl})[0] : '',
          head=[se.label||'',mk].filter(Boolean).join(' · ');
      if(head) f.appendChild(jpEl('div','jpsec',head));
      (se.eps||[]).forEach(function(e){
        if(!e || typeof e.k!=='string') return;
        var row=jpEl('div','jprow'+(!e.ready && !e.stream ? ' dim' : ''));
        row.dataset.act='ep'; row.dataset.id=e.k; row.setAttribute('role','button'); row.tabIndex=0;
        var main=jpEl('div','jpmain'), hint=[];
        main.appendChild(jpEl('div','jpt',e.label||e.ref||''));
        if(e.now) hint.push('▶ Playing');
        if(!e.ready && e.stream) hint.push('Can stream');
        if(hint.length) main.appendChild(jpEl('div','jps',hint.join(' · ')));
        row.appendChild(main);
        var rt=jpEpRight(e); if(rt[0]) row.appendChild(jpEl('div','jpm '+rt[1],rt[0]));
        if(e.resume>0 && !e.watched) row.appendChild(jpOverLink('epover',e.k));
        if(pl && pl.k===e.k){ row.classList.add('hl'); hl=row; }
        f.appendChild(row); }); });
    box.appendChild(f);
    if(J.epsScroll){ J.epsScroll=false; if(hl) jpReveal(hl); } }
  // Centred under the sticky bar, unless it already shows whole: then the
  // header's play buttons stay in sight too.
  function jpReveal(el){
    var r=el.getBoundingClientRect();
    if(r.top<$('jpnav').getBoundingClientRect().bottom || r.bottom>$('jppanel').getBoundingClientRect().bottom)
      el.scrollIntoView({block:'center'}); }

  // ---- wiring ----
  function jpListClick(e){
    var a=e.target.closest('[data-act]'); if(!a || !this.contains(a)) return;
    var id=a.dataset.id, act=a.dataset.act, it=J.libIdx[id];
    if((act==='over' || act==='epover') && !jpArmed(act,id)){ jpArm(act,id,a); return; }
    jpDisarm();
    if(act==='open' && it && it.kind==='show'){ jpOpenEps(id); return; }
    var cmd={open:'play_item',over:'start_over',ep:'play_ep',epover:'start_over'}[act];
    if(!cmd || jpStart(cmd,{k:id})===null) return;
    var row=a.closest('.jprow'); if(row){ row.classList.add('sent');
      setTimeout(function(){ row.classList.remove('sent'); },600); } }
  function jpListKey(e){
    if((e.key==='Enter' || e.key===' ') && e.target.getAttribute('role')==='button'){
      e.preventDefault(); e.target.click(); } }
  ['jplist','jpeplist'].forEach(function(id){
    $(id).addEventListener('click',jpListClick); $(id).addEventListener('keydown',jpListKey);
    $(id).addEventListener('pointerdown',function(){ jpHeld=Date.now(); }); });
  // After the click (it fires on pointerup), so the tap still hits its row.
  ['pointerup','pointercancel'].forEach(function(t){
    document.addEventListener(t,function(){ if(jpHeld) setTimeout(jpLift,0); }); });
  $('jpq').addEventListener('input',jpDrawList);
  $('jpref').onclick=function(){ J.libBusy=false; J.libRetry=0; J.restarts=0;
    jpLibFetch(true); jpRender(); };
  $('jpnavnow').onclick=function(){ jpView('now'); };
  $('jpnavlib').onclick=jpOpenLib;
  $('jpepback').onclick=jpOpenLib;
  $('jpepretry').onclick=function(){ J.epsBusy=false; J.epsRetry=0;
    if(J.epsK) jpEpsFetch(J.epsK,true); jpRender(); };
  $('jpepplay').onclick=function(){ if(J.epsK) jpStart('play_item',{k:J.epsK}); };
  $('jpepover').onclick=function(){ if(J.epsK) jpStart('start_over',{k:J.epsK}); };
  $('jpopen').onclick=function(){
    if(jpSend('launch')===null) return;
    J.status='starting'; J.smsg='launching'; J.launchUntil=Date.now()+10000; jpRender(); };
  $('jpget').onclick=function(){       // the Apps tab's own launch, of the download page
    if(!ready){ jpLine('Not connected to the PC.'); return; }
    var id=++launchSeq; launching[id]={b:this,w:false};
    send({t:'launch',target:JP_GET,id:id});
    jpLine('Opening the JawnPlay download page on the PC…'); };
  $('jpprev').onclick=function(){ jpStart('prev'); };
  $('jpnext').onclick=function(){ jpStart('next'); };
  $('jpback').onclick=function(){ jpSeekBy(-10000); };
  $('jpfwd').onclick=function(){ jpSeekBy(10000); };
  $('jppp').onclick=jpPlayPause;
  $('jpintro').onclick=function(){ jpCmd('skip_intro'); };
  $('jpupgo').onclick=function(){ jpStart('upnext_play'); };
  $('jpupx').onclick=function(){ jpCmd('upnext_cancel'); };
  $('jpprepx').onclick=function(){ jpCmd('cancel_stream'); };
  $('jpcont').onclick=function(){ jpStart('play_continue'); };
  $('jpsubs').onclick=function(){ jpCmd('cycle_sub'); };
  $('jpaud').onclick=function(){ jpCmd('cycle_audio'); };
  $('jpfs').onclick=function(){ jpCmd('fullscreen',{on:!(J.s && J.s.fs)}); };
  $('jpmute').onclick=jpMute;
  // Seek only on release; the bar holds still under a finger.
  var jpSeekEl=$('jpseek'), jpVolEl=$('jpvol');
  jpSeekEl.addEventListener('pointerdown',function(){ J.dragging=true; });
  jpSeekEl.addEventListener('input',function(){ J.dragging=true;
    $('jppos').textContent=jpFmt(+jpSeekEl.value); });
  jpSeekEl.addEventListener('change',function(){ J.dragging=false; jpSeekTo(+jpSeekEl.value); });
  ['pointerup','pointercancel'].forEach(function(t){   // a tap that moved nothing
    jpSeekEl.addEventListener(t,function(){ setTimeout(function(){ J.dragging=false; },400); }); });
  // Volume: quiet while dragging (no toast per step), then once out loud.
  jpVolEl.addEventListener('input',function(){ J.volDrag=true; jpVolSet(+jpVolEl.value,true); });
  jpVolEl.addEventListener('change',function(){ J.volDrag=false; jpVolSet(+jpVolEl.value,false); });
  document.addEventListener('visibilitychange',jpVisible);

  // ---- scan-to-connect: the PIN may arrive in the URL fragment (#1234) ----
  // Fragments are never sent to the server; strip it from history immediately
  // so the PIN doesn't linger in the address bar / browser history.
  var hp = (location.hash || '').replace(/^#/, '').trim();
  if (/^\d{3,12}$/.test(hp)) {
    try { history.replaceState(null, '', location.pathname + location.search); } catch (e) {}
    document.getElementById('pin').value = hp;
    pin = hp;
    connect();
  } else {
    // No PIN in the URL -> reuse the one this device remembered, so a reload or
    // reopened tab reconnects on its own (like the app). Cleared on a wrong PIN.
    // (not "sp": that's the Quick View pointer map above, same function scope)
    var savedPin = '';
    try { savedPin = localStorage.getItem('jr_pin') || ''; } catch (e) {}
    if (savedPin) { document.getElementById('pin').value = savedPin; pin = savedPin; connect(); }
  }
  // Reloaded on a Library/Episodes entry: the page opens on Touch, so this
  // entry is its top level now (the ones behind it belong to the old page).
  if (history.state && history.state.jp) { try { history.replaceState(null, ''); } catch (e) {} }
})();
</script>
</body>
</html>
"""
