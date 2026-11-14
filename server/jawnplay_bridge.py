"""
JawnPlay bridge -- lets the phone drive JawnPlay (the media player app) on this
PC through the existing PIN-gated connection.

JawnPlay listens on 127.0.0.1 only, on a random port, and publishes the port and
a per-launch token in a small sidecar file. This module reads that file, checks
that the process behind it is really alive, and forwards the phone's
{"t":"jp",...} frames, one request per loopback connection. Payloads are
forwarded unread: JawnPlay owns the command schema, so new JawnPlay features
need no server release. Only the envelope, presence, launch and timeouts live
here. The wire contract is JAWNPLAY_PROTOCOL.md at the repo root.

Requests never run on a connection's read loop: each connection gets a JpWorker
whose own threads talk to JawnPlay, so a busy JawnPlay can't stall the mouse.

One command gets a follow-up here: `present` (P1.5, "Show it on the TV").
JawnPlay un-minimizes its window and replies with its hwnd, and this server
brings that window to the front (winfocus), which JawnPlay can't reliably do
from the background.

Zero external dependencies (stdlib + ctypes). Every function that looks at the
PC (OS_HOOKS) is a module-level name the tests patch.
"""
import collections
import ctypes
import hashlib
import json
import os
import socket
import subprocess
import threading
import time
from ctypes import wintypes

import winfocus

try:
    import winreg
except ImportError:             # not Windows: nothing is ever "installed"
    winreg = None

CAPS = {"jp": 1}                # advertised in both welcome messages

LOOPBACK = "127.0.0.1"
EXE_NAME = "JawnPlay.exe"
PIPE_PREFIX = "JawnPlay.Desktop-"
UNINSTALL_KEY = (r"Software\Microsoft\Windows\CurrentVersion\Uninstall"
                 r"\{A4E2C3E1-7B6A-4F9E-9D34-1B3F5E8A2C70}_is1")

SIDECAR_MAX = 64 * 1024         # the real file is ~300 bytes
REQUEST_MAX = 64 * 1024         # JawnPlay's own line cap; bigger is refused there
# A state snapshot is ~1 KB, a w342 poster tens of KB of base64. A reply goes
# out under the connection's write lock, which the read loop also takes for its
# own replies (pong, busy...), so a huge one would stall the mouse while it
# crawls over Wi-Fi. Anything bigger needs a non-blocking writer first.
REPLY_MAX = 1024 * 1024

# Socket timeout (connect + read) and the request's own expiry. JawnPlay drops a
# request past `exp`, so one we've given up on can't run later and double-fire
# when the user taps again.
CONTROL_TIMEOUT = 1.5
CONTROL_TTL = 1.0
BULK_TIMEOUT = 5.0
BULK_TTL = 4.0
# The connect's own share of that. A loopback connect to a listening JawnPlay
# completes in under 1 ms, even while its GUI thread is frozen (the kernel
# completes it into the listen backlog). One to a closed port (JawnPlay just
# stopped or was killed) or a full backlog is refused only after Windows' ~2 s
# of SYN retries. A connect that fails never delivered the request, so giving
# up early is safe.
CONNECT_TIMEOUT = 0.5

# Per-connection lanes: (max queued, max seconds an item may wait).
CONTROL_QUEUE, CONTROL_MAX_AGE = 8, 2.5
BULK_QUEUE, BULK_MAX_AGE = 32, 10.0

# Latest value wins: a newer one of these replaces a queued, unstarted one.
COALESCE = ("vol_set", "seek_to")

# Startup that hasn't progressed this long probably sits on a hidden dialog.
STARTING_STALE = 75

# A JawnPlay.exe from before 0.5.0 has no sidecar, no pipe and no single-
# instance guard. A current one looks the same until it writes its sidecar
# (Python + Qt start-up, slow right after an update while every DLL is scanned),
# so one younger than this counts as starting, not old.
PRE_API_GRACE = 30

# How long `launch` waits to hear how starting the exe went. The start runs
# on its own thread because ShellExecute can wait on the PC itself: an exe
# that came from the internet (a portable zip extracted with Explorer) gets
# Windows' "Open File - Security Warning" or SmartScreen prompt, and the call
# returns only once someone answers it. Past this the reply is ok (it's on its
# way), so the phone's lane goes on answering polls meanwhile.
LAUNCH_WAIT = 1.0

# `present`: how long the lane waits for JawnPlay's window to come forward
# (typically 5-15 ms; a refusal runs the whole ladder, ~0.5 s). Past this the
# reply goes out without "front".
PRESENT = "present"
FRONT_WAIT = 1.0
# With "front": false, "front_why" says why, so the phone can say what helps:
# refused (Windows said no and flashed JawnPlay's taskbar button: click it),
# locked (the lock screen or a UAC prompt is up: nothing to click until it's
# gone), gone (no JawnPlay window to show: closing, or not its own), error.
FRONT_WHY = {"failed": "refused", "late": "refused", "locked": "locked",
             "gone": "gone", "hidden": "gone", "not_owner": "gone"}

STATUS_TEXT = {
    "unavailable": "Phone control isn't working in JawnPlay. Restart JawnPlay on the PC.",
    "old": "This JawnPlay is too old for phone control",
    "not_running": "JawnPlay isn't running",
    "not_installed": "JawnPlay isn't installed on this PC",
}

# A "stopped" sidecar phase: JawnPlay runs on, but its phone control couldn't
# start (no loopback port, or the "ready" record couldn't be written).
PHASE_UNAVAILABLE = "unavailable"

# Everything that looks at the PC rather than at data handed to it.
OS_HOOKS = ("local_appdata", "list_pipes", "uninstall_locations", "pid_alive",
            "process_exists", "process_image", "jawnplay_processes", "is_admin",
            "open_unelevated", "shell_open")

_ROUTING = ("t", "id", "lane")  # phone -> server keys JawnPlay never sees
_READ = object()                # status(): "read the sidecar yourself"

_starting_lock = threading.Lock()
_starting = None                # Event of a start still in progress, else None

PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
SYNCHRONIZE = 0x00100000
STILL_ACTIVE = 259
WAIT_TIMEOUT = 0x102
TH32CS_SNAPPROCESS = 0x2
INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value
FILETIME_EPOCH = 11644473600    # seconds from 1601-01-01 to 1970-01-01


class PROCESSENTRY32W(ctypes.Structure):
    _fields_ = (("dwSize", wintypes.DWORD), ("cntUsage", wintypes.DWORD),
                ("th32ProcessID", wintypes.DWORD), ("th32DefaultHeapID", ctypes.c_size_t),
                ("th32ModuleID", wintypes.DWORD), ("cntThreads", wintypes.DWORD),
                ("th32ParentProcessID", wintypes.DWORD), ("pcPriClassBase", wintypes.LONG),
                ("dwFlags", wintypes.DWORD), ("szExeFile", wintypes.WCHAR * 260))


kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
kernel32.OpenProcess.argtypes = (wintypes.DWORD, wintypes.BOOL, wintypes.DWORD)
kernel32.OpenProcess.restype = wintypes.HANDLE
kernel32.GetExitCodeProcess.argtypes = (wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD))
kernel32.GetExitCodeProcess.restype = wintypes.BOOL
kernel32.QueryFullProcessImageNameW.argtypes = (
    wintypes.HANDLE, wintypes.DWORD, wintypes.LPWSTR, ctypes.POINTER(wintypes.DWORD))
kernel32.QueryFullProcessImageNameW.restype = wintypes.BOOL
kernel32.CloseHandle.argtypes = (wintypes.HANDLE,)
kernel32.CloseHandle.restype = wintypes.BOOL
kernel32.WaitForSingleObject.argtypes = (wintypes.HANDLE, wintypes.DWORD)
kernel32.WaitForSingleObject.restype = wintypes.DWORD
kernel32.CreateToolhelp32Snapshot.argtypes = (wintypes.DWORD, wintypes.DWORD)
kernel32.CreateToolhelp32Snapshot.restype = wintypes.HANDLE
kernel32.Process32FirstW.argtypes = (wintypes.HANDLE, ctypes.POINTER(PROCESSENTRY32W))
kernel32.Process32FirstW.restype = wintypes.BOOL
kernel32.Process32NextW.argtypes = (wintypes.HANDLE, ctypes.POINTER(PROCESSENTRY32W))
kernel32.Process32NextW.restype = wintypes.BOOL
kernel32.ProcessIdToSessionId.argtypes = (wintypes.DWORD, ctypes.POINTER(wintypes.DWORD))
kernel32.ProcessIdToSessionId.restype = wintypes.BOOL
kernel32.GetProcessTimes.argtypes = (wintypes.HANDLE,) + (ctypes.POINTER(wintypes.FILETIME),) * 4
kernel32.GetProcessTimes.restype = wintypes.BOOL


# --------------------------------------------------------------------------- #
#  OS lookups (OS_HOOKS -- patched wholesale by the tests)
# --------------------------------------------------------------------------- #
def local_appdata():
    return os.environ.get("LOCALAPPDATA", "")


def list_pipes():
    """Names in the named-pipe namespace. Listing never connects: any
    connection to JawnPlay's pipe would pop its window to the front."""
    return os.listdir("\\\\.\\pipe\\")


def uninstall_locations():
    """InstallLocation from JawnPlay's Inno Setup uninstall key: a per-user
    install (HKCU) first, then an all-users one (HKLM, both registry views)."""
    if winreg is None:
        return []
    out = []
    for hive, view in ((winreg.HKEY_CURRENT_USER, 0),
                       (winreg.HKEY_LOCAL_MACHINE, winreg.KEY_WOW64_64KEY),
                       (winreg.HKEY_LOCAL_MACHINE, winreg.KEY_WOW64_32KEY)):
        try:
            with winreg.OpenKey(hive, UNINSTALL_KEY, 0, winreg.KEY_READ | view) as k:
                val, typ = winreg.QueryValueEx(k, "InstallLocation")
        except OSError:
            continue
        if typ not in (winreg.REG_SZ, winreg.REG_EXPAND_SZ) or not isinstance(val, str):
            continue
        if typ == winreg.REG_EXPAND_SZ:
            val = os.path.expandvars(val)
        if val.strip():
            out.append(val.strip())
    return out


def _open_process(pid, access=PROCESS_QUERY_LIMITED_INFORMATION):
    if not _valid_pid(pid):
        return None
    return kernel32.OpenProcess(access, False, pid) or None


def pid_alive(pid):
    """True if `pid` is a running process. Checked before every connect: a
    refused loopback connect takes ~2 s on Windows, so without this a crashed
    JawnPlay would look "busy" instead of "not running"."""
    h = _open_process(pid)
    if not h:
        return False
    try:
        code = wintypes.DWORD()
        return bool(kernel32.GetExitCodeProcess(h, ctypes.byref(code))) and \
            code.value == STILL_ACTIVE
    finally:
        kernel32.CloseHandle(h)


def process_exists(pid):
    """True until `pid` has completely exited -- unlike pid_alive, also while a
    killed process is still being torn down: its exit code is set first, and
    its handles (JawnPlay's pipe among them) close a few ms later."""
    h = _open_process(pid, PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE)
    if not h:
        return False
    try:
        return kernel32.WaitForSingleObject(h, 0) == WAIT_TIMEOUT
    finally:
        kernel32.CloseHandle(h)


def process_image(pid):
    """Full path of the exe running as `pid`, or None."""
    h = _open_process(pid)
    if not h:
        return None
    try:
        size = wintypes.DWORD(32768)
        buf = ctypes.create_unicode_buffer(size.value)
        if not kernel32.QueryFullProcessImageNameW(h, 0, buf, ctypes.byref(size)):
            return None
        return buf.value
    finally:
        kernel32.CloseHandle(h)


def _session_id(pid):
    sid = wintypes.DWORD()
    if not kernel32.ProcessIdToSessionId(pid, ctypes.byref(sid)):
        return None
    return sid.value


def _process_started(pid):
    """When `pid` started, as a time.time() value, or None."""
    h = _open_process(pid)
    if not h:
        return None
    try:
        times = [wintypes.FILETIME() for _ in range(4)]
        if not kernel32.GetProcessTimes(h, *(ctypes.byref(t) for t in times)):
            return None
        ticks = (times[0].dwHighDateTime << 32) | times[0].dwLowDateTime
        return ticks / 1e7 - FILETIME_EPOCH
    finally:
        kernel32.CloseHandle(h)


def jawnplay_processes():
    """(pid, image, started) for each live JawnPlay.exe in our logon session;
    `started` is a time.time() value. [] if the process list can't be read.
    Only names and process info: nothing here touches JawnPlay itself."""
    snap = kernel32.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
    if not snap or snap == INVALID_HANDLE_VALUE:
        return []
    pids = []
    try:
        entry = PROCESSENTRY32W()
        entry.dwSize = ctypes.sizeof(entry)
        more = kernel32.Process32FirstW(snap, ctypes.byref(entry))
        while more:
            if entry.szExeFile.lower() == EXE_NAME.lower():
                pids.append(int(entry.th32ProcessID))
            more = kernel32.Process32NextW(snap, ctypes.byref(entry))
    finally:
        kernel32.CloseHandle(snap)
    mine = _session_id(os.getpid())
    out = []
    for pid in pids:
        if mine is None or _session_id(pid) != mine or not pid_alive(pid):
            continue
        image, started = process_image(pid), _process_started(pid)
        if image and started is not None:
            out.append((pid, image, started))
    return out


def is_admin():
    try:
        return bool(ctypes.windll.shell32.IsUserAnAdmin())
    except (AttributeError, OSError):
        return False


def open_unelevated(exe):
    """Start `exe` through Explorer, which runs it at the desktop's normal
    (non-admin) level even when we are elevated."""
    windir = os.environ.get("SystemRoot") or r"C:\Windows"
    explorer = os.path.join(windir, "explorer.exe")
    try:
        subprocess.Popen(f'"{explorer}" "{exe}"')
        return True
    except (OSError, ValueError):
        return False


def shell_open(exe):
    """Open `exe` as a double-click does (ShellExecute, Windows' prompts
    included). Asks once: `exe` is already a checked absolute path, so
    launch_win.launch's PATH fallback has nothing to add."""
    try:
        os.startfile(exe)  # noqa: S606 - intentional shell open (Windows only)
        return True
    except (OSError, ValueError):
        return False


def now():
    return time.time()


# --------------------------------------------------------------------------- #
#  Presence: sidecar, pipe, exe
# --------------------------------------------------------------------------- #
def data_dir():
    """JawnPlay's per-user data dir (where config.toml and the sidecar live)."""
    base = local_appdata()
    return os.path.join(base, "jawnplay", "jawnplay") if base else ""


def sidecar_path():
    d = data_dir()
    return os.path.join(d, "remote.json") if d else ""


def read_sidecar():
    """JawnPlay's discovery file as a dict, or None if missing / unreadable.
    It holds the API token: never log it."""
    path = sidecar_path()
    if not path:
        return None
    try:
        with open(path, "rb") as f:
            raw = f.read(SIDECAR_MAX + 1)
    except OSError:
        return None
    if len(raw) > SIDECAR_MAX:
        return None
    try:
        data = json.loads(raw.decode("utf-8-sig"))
    except (ValueError, UnicodeDecodeError):
        return None
    return data if isinstance(data, dict) else None


def pipe_name():
    """JawnPlay's single-instance pipe name (torrentdeck.single_instance's
    server_name_for): derived from its lock-file path, so per user."""
    d = data_dir()
    if not d:
        return ""
    lock_path = os.path.normpath(os.path.join(d, "jawnplay.lock"))
    digest = hashlib.sha1(lock_path.lower().encode("utf-8")).hexdigest()[:16]
    return PIPE_PREFIX + digest


def pipe_exists():
    """True if a JawnPlay (of any version) is running as this user: its exact
    pipe exists. Only that exact name counts, never just the prefix."""
    name = pipe_name().lower()
    if not name:
        return False
    try:
        return any(p.lower() == name for p in list_pipes())
    except OSError:
        return False


def _exe_candidates(sidecar):
    if sidecar:
        yield sidecar.get("exe")
    for loc in uninstall_locations():
        yield os.path.join(loc, EXE_NAME)
    base = local_appdata()
    if base:
        yield os.path.join(base, "Programs", "JawnPlay", EXE_NAME)


def _usable_exe(path):
    return (isinstance(path, str) and os.path.isabs(path)
            and os.path.basename(path).lower() == EXE_NAME.lower()
            and os.path.isfile(path))


def resolve_exe(sidecar=None):
    """Path of a JawnPlay.exe to launch, or None. First hit wins: the sidecar's
    `exe`, the uninstall key (HKCU, then HKLM), the default per-user dir."""
    for path in _exe_candidates(sidecar):
        if _usable_exe(path):
            return path
    return None


def _valid_pid(pid):
    return isinstance(pid, int) and not isinstance(pid, bool) and 0 < pid <= 0xFFFFFFFF


def _valid_port(port):
    return isinstance(port, int) and not isinstance(port, bool) and 0 < port < 65536


def _norm(path):
    try:
        path = os.path.realpath(path)
    except (OSError, ValueError):
        pass
    return os.path.normcase(path)


def _same_process(sc):
    """The sidecar's pid is alive and really is JawnPlay (not a recycled pid)."""
    pid = sc.get("pid")
    if not _valid_pid(pid) or not pid_alive(pid):
        return False
    want = sc.get("image")
    if want == "":
        return True             # JawnPlay couldn't tell its own image: skip
    if not isinstance(want, str):
        return False
    got = process_image(pid)
    return bool(got) and _norm(got) == _norm(want)


def _leaving(sc):
    """The sidecar's own JawnPlay still exists but is on its way out: closing
    (it marks the sidecar stopped first and lets go of its pipe last) or just
    killed (see process_exists). The pipe is still its own then, not a pre-API
    JawnPlay's."""
    pid = sc.get("pid") if sc else None
    if not _valid_pid(pid) or not process_exists(pid):
        return False
    want = sc.get("image")
    if not isinstance(want, str):
        return False
    if not want:
        return True
    got = process_image(pid)
    # Unreadable mid-exit is fine: a pid isn't reused while its process exists.
    return got is None or _norm(got) == _norm(want)


def _stray_age(sc):
    """Seconds the oldest running JawnPlay.exe that the sidecar doesn't account
    for has been up, or None. Only an exe `launch` could start counts. Asked
    only when there's no live API and no pipe: that's how a JawnPlay from before
    0.5.0 (or a current one still starting up) shows."""
    exes = {_norm(p) for p in _exe_candidates(sc) if _usable_exe(p)}
    if not exes:
        return None
    own = sc.get("pid") if sc else None
    ages = [now() - started for pid, image, started in jawnplay_processes()
            if pid != own and isinstance(image, str) and _norm(image) in exes]
    return max(ages) if ages else None


def status(sc=_READ):
    """(code, msg) for JawnPlay's state, per JAWNPLAY_PROTOCOL.md section 3:
    ready | starting | attention | unavailable | old | not_running |
    not_installed."""
    if sc is _READ:
        return current()[1:]
    state = sc.get("state") if sc else None
    if (state == "stopped" and sc.get("phase") == PHASE_UNAVAILABLE
            and _same_process(sc)):
        # Running without phone control. Its pipe and its process are its
        # own, not a pre-API JawnPlay's, and a launch would only bring it to
        # the front. Once it has exited, the record is a plain stopped one.
        return "unavailable", STATUS_TEXT["unavailable"]
    if state in ("starting", "ready") and _same_process(sc):
        if state == "starting":
            phase = sc.get("phase")
            phase = phase if isinstance(phase, str) else ""
            updated = sc.get("updated")
            fresh = (isinstance(updated, (int, float)) and not isinstance(updated, bool)
                     and now() - updated <= STARTING_STALE)
            if phase == "needs_user" or not fresh:
                return "attention", phase
            return "starting", phase
        token = sc.get("token")
        if _valid_port(sc.get("port")) and isinstance(token, str) and token:
            return "ready", ""
    # No live API. A malformed "ready" sidecar lands here too. While the
    # sidecar's own JawnPlay is on its way out, the pipe is its own, and a
    # JawnPlay.exe without one is its successor waiting in the hand-off.
    code = None
    if not _leaving(sc):
        if pipe_exists():
            code = "old"        # a JawnPlay from before the API is running
        else:
            age = _stray_age(sc)
            if age is not None and age < PRE_API_GRACE:
                return "starting", "launching"
            if age is not None:
                code = "old"    # from before the pipe too (before 0.5.0)
    if code is None:
        code = "not_running" if resolve_exe(sc) else "not_installed"
    return code, STATUS_TEXT[code]


def current():
    """(sidecar, code, msg): the sidecar and its status(), read so that a
    JawnPlay starting at that very moment can't look old. The sidecar is read
    before the pipes are listed, and JawnPlay writes its sidecar before making
    its pipe, so a second read after finding the pipe settles it."""
    sc = read_sidecar()
    code, msg = status(sc)
    if code == "old":
        fresh = read_sidecar()
        if fresh != sc:
            sc = fresh
            code, msg = status(sc)
    return sc, code, msg


def _ver(sc):
    ver = sc.get("ver") if sc else None
    return ver if isinstance(ver, str) else ""


# --------------------------------------------------------------------------- #
#  One request
# --------------------------------------------------------------------------- #
class ReplyTooLarge(Exception):
    pass


def exchange(port, data, timeout):
    """Send one request line to JawnPlay's loopback API and read its one reply
    line. `timeout` bounds connect + send + read together, and the connect gets
    at most CONNECT_TIMEOUT of it. Returns the line without its newline (b"" if
    JawnPlay hung up without answering); raises OSError (incl. TimeoutError) on
    connect / read failure."""
    deadline = time.monotonic() + timeout
    with socket.create_connection((LOOPBACK, port),
                                  timeout=min(CONNECT_TIMEOUT, timeout)) as s:
        s.settimeout(max(0.01, deadline - time.monotonic()))
        s.sendall(data)
        buf = bytearray()
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError("JawnPlay didn't answer in time")
            s.settimeout(left)
            chunk = s.recv(65536)
            if not chunk:
                return bytes(buf)
            start = len(buf)
            buf += chunk
            nl = buf.find(b"\n", start)
            if nl > REPLY_MAX or (nl < 0 and len(buf) > REPLY_MAX):
                raise ReplyTooLarge()   # exact: not "up to one chunk over"
            if nl >= 0:
                return bytes(buf[:nl])


def _forward(sc, req, timeout, ttl):
    body = dict(req)
    body["token"] = sc["token"]         # ours always win over the phone's
    body["exp"] = now() + ttl
    line = (json.dumps(body, separators=(",", ":")) + "\n").encode("utf-8")
    if len(line) > REQUEST_MAX:
        return {"ok": False, "err": "bad_args", "msg": "Request too large"}
    try:
        raw = exchange(sc["port"], line, timeout)
    except ReplyTooLarge:
        return {"ok": False, "err": "error", "msg": "JawnPlay's reply was too large"}
    except OSError:
        return {"ok": False, "err": "busy", "msg": "JawnPlay didn't answer in time"}
    try:
        reply = json.loads(raw.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        reply = None
    if not isinstance(reply, dict):     # hung up / garbage: it's going away
        return {"ok": False, "err": "not_running", "msg": STATUS_TEXT["not_running"]}
    return reply


def launch():
    """Start JawnPlay (a running one just comes to the front). Not while one is
    already starting or is too old for phone control: one from before 0.5.0
    has no single-instance guard, so each launch would open another copy. Nor
    while one runs without phone control: it would only come to the front, and
    the phone would wait for a startup that never comes."""
    sc, code, msg = current()
    if code == "starting":
        return {"ok": True}
    if code in ("old", "unavailable"):
        return {"ok": False, "err": code, "msg": msg}
    exe = resolve_exe(sc)
    if not exe:
        return {"ok": False, "err": "not_installed",
                "msg": STATUS_TEXT["not_installed"]}
    if _start(exe):
        return {"ok": True}
    return {"ok": False, "err": "error", "msg": "Couldn't start JawnPlay"}


def _start(exe):
    """Start `exe` on its own thread and wait up to LAUNCH_WAIT for how it
    went: False if it failed, else True (started, or still waiting on the PC).
    One at a time across connections: while a start still waits, another one
    starts nothing, as it would only stack a second prompt."""
    global _starting
    # The exe sits in a user-writable dir. An elevated JawnRemote must not give
    # it admin rights, so it goes through Explorer instead.
    opener = open_unelevated if is_admin() else shell_open
    with _starting_lock:
        if _starting is not None:
            return True
        done = _starting = threading.Event()
    result = []

    def run():
        global _starting
        try:
            result.append(bool(opener(exe)))
        except Exception:               # a bug must not leave _starting set
            result.append(False)
        finally:
            with _starting_lock:
                _starting = None
            done.set()

    threading.Thread(target=run, name="jp-launch", daemon=True).start()
    if not done.wait(LAUNCH_WAIT):
        return True
    return result[0]


def _present(sc, reply, log=None):
    """`present` went through: bring the window JawnPlay names to the front
    from here (see winfocus) and add "front": true/false to the phone's reply,
    with "front_why" (FRONT_WHY) when false. Only a window of the sidecar's own
    JawnPlay process, whatever the reply's own "pid" says: never another
    program's. No "front" at all when that didn't settle within FRONT_WAIT, or
    while another one is still running. A refusal (`dialog`, `bad_args`, ...),
    a JawnPlay too old to know `present` (`unknown_cmd`) and a reply without
    an hwnd pass through untouched."""
    if reply.get("ok") is not True:
        return reply
    hwnd = reply.get("hwnd")
    if not winfocus.valid_hwnd(hwnd):
        return reply
    res = winfocus.bring_to_front_async(hwnd, pid=sc.get("pid"), timeout=FRONT_WAIT)
    if log:
        tried = " ".join(res.steps)
        log(f"    jp present: {'in front' if res.ok else 'not in front'}"
            f" ({res.how}, {res.ms:.0f} ms{'; ' + tried if tried else ''})")
    if res.how in winfocus.UNKNOWN:
        return reply
    if res.ok:
        return {**reply, "front": True}
    return {**reply, "front": False, "front_why": FRONT_WHY.get(res.how, "error")}


def call(frame, bulk=False, log=None):
    """Run one phone jp frame: answer `status` / `launch` here, forward anything
    else to JawnPlay (`present` with a follow-up here, see _present). Returns
    the reply without routing keys; never raises for a JawnPlay or network
    problem."""
    cmd = frame.get("cmd")
    if not isinstance(cmd, str) or not cmd:
        return {"ok": False, "err": "bad_args", "msg": "Missing cmd"}
    if cmd == "status":
        sc, code, msg = current()
        return {"ok": True, "status": code, "msg": msg, "ver": _ver(sc)}
    if cmd == "launch":
        return launch()
    req = {k: v for k, v in frame.items() if k not in _ROUTING}
    timeout, ttl = (BULK_TIMEOUT, BULK_TTL) if bulk else (CONTROL_TIMEOUT, CONTROL_TTL)
    sc, code, msg = current()
    for attempt in range(2):
        if code != "ready":
            return {"ok": False, "err": code, "msg": msg}
        reply = _forward(sc, req, timeout, ttl)
        if reply.get("ok") is False and reply.get("err") == "busy":
            # No answer: really busy, or it closed or died since the sidecar
            # was read (a closing JawnPlay marks it stopped, then hangs up).
            code, msg = status()
            return reply if code == "ready" else {"ok": False, "err": code, "msg": msg}
        if not (reply.get("ok") is False and reply.get("err") == "auth"):
            return _present(sc, reply, log) if cmd == PRESENT else reply
        sc, code, msg = current()       # relaunched since we read it: new token
    return {"ok": False, "err": "not_running", "msg": STATUS_TEXT["not_running"]}


def envelope(frame, reply):
    """The reply as the phone sees it. The routing keys go on last, so nothing
    in JawnPlay's reply can re-route it."""
    out = {**reply, "t": "jp", "cmd": frame.get("cmd")}
    if "id" in frame:
        out["id"] = frame["id"]
    else:
        out.pop("id", None)
    return out


# --------------------------------------------------------------------------- #
#  Per-connection worker
# --------------------------------------------------------------------------- #
class _Lane:
    def __init__(self, name, maxsize, max_age, bulk):
        self.name = name
        self.maxsize = maxsize
        self.max_age = max_age
        self.bulk = bulk
        self.items = collections.deque()  # (queued_at, frame), oldest first
        self.cv = threading.Condition()
        self.thread = None


class JpWorker:
    """Runs one connection's jp frames off its read loop, in order, on two
    lanes: control (transport, polls) and bulk (big payloads, P3). Each lane
    has one daemon thread, started on first use.

    `send(obj)` writes a frame to the phone and must be thread-safe (both
    Handler.send and the WebSocket writer lock). `closed()` says the socket is
    gone. A reply that races the socket closing is dropped, never raised."""

    def __init__(self, send, closed=None, call=None, clock=time.monotonic, log=None):
        self._send = send
        self._closed = closed or (lambda: False)
        self._call = call               # None: this module's call(), looked up late
        self._clock = clock
        self._log = log or (lambda *a: None)
        self._stopped = False
        self._control = _Lane("control", CONTROL_QUEUE, CONTROL_MAX_AGE, bulk=False)
        self._bulk = _Lane("bulk", BULK_QUEUE, BULK_MAX_AGE, bulk=True)

    def submit(self, frame):
        """Queue one jp frame. Called on the read loop, so it never waits on
        JawnPlay: a full lane gets `busy` and a replaced frame `superseded`
        right here."""
        if self._stopped:
            return
        lane = self._bulk if frame.get("lane") == "bulk" else self._control
        cmd = frame.get("cmd")
        replaced = None
        with lane.cv:
            if self._stopped:
                return
            if not lane.bulk and cmd in COALESCE:
                for i, (_, queued) in enumerate(lane.items):
                    if queued.get("cmd") == cmd:
                        replaced = queued
                        del lane.items[i]
                        break
            # The newer frame goes to the back (not into the old one's slot),
            # so it still runs after everything the phone sent before it.
            full = len(lane.items) >= lane.maxsize
            if not full:
                lane.items.append((self._clock(), frame))
                if lane.thread is None:
                    lane.thread = threading.Thread(target=self._run, args=(lane,),
                                                   name=f"jp-{lane.name}", daemon=True)
                    lane.thread.start()
                lane.cv.notify()
        if replaced is not None:
            self._emit(replaced, {"ok": False, "err": "superseded"})
        if full:
            self._emit(frame, {"ok": False, "err": "busy",
                               "msg": "Too many JawnPlay requests queued"})

    def stop(self):
        """The connection closed: drop everything still queued, unanswered, and
        let the lane threads exit. A request already in flight finishes on its
        own (a few seconds at most) and its reply is discarded."""
        self._stopped = True
        for lane in (self._control, self._bulk):
            with lane.cv:
                lane.items.clear()
                lane.cv.notify_all()

    def _run(self, lane):
        while True:
            with lane.cv:
                while not lane.items and not self._stopped:
                    lane.cv.wait()
                if self._stopped:
                    return
                queued_at, frame = lane.items.popleft()
            if self._clock() - queued_at > lane.max_age:
                # Waited behind a slow JawnPlay: too stale to act on now.
                reply = {"ok": False, "err": "expired",
                         "msg": "Request waited too long"}
            else:
                try:
                    if self._call is not None:
                        reply = self._call(frame, bulk=lane.bulk)
                    else:
                        reply = call(frame, bulk=lane.bulk, log=self._log)
                except Exception as e:  # never let one frame kill the lane
                    self._log(f"    jp error on {frame.get('cmd')!r}: {e!r}")
                    reply = {"ok": False, "err": "error",
                             "msg": "JawnRemote server error"}
                if frame.get("cmd") == "launch":
                    result = "ok" if reply.get("ok") else reply.get("err")
                    self._log(f"    jp launch: {result}")
            self._emit(frame, reply)

    def _emit(self, frame, reply):
        if self._stopped:
            return
        try:
            if self._closed():
                return
            self._send(envelope(frame, reply))
        except (OSError, ValueError):   # socket closed under us
            pass
