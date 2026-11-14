"""
Bring another program's window to the front: JawnPlay's, when the phone starts
playback ("Show it on the TV", JawnPlay P1.5).

JawnPlay's `present` command un-minimizes its own window and replies with its
hwnd. It can't reliably take the foreground itself: whenever Windows' foreground
lock is on, its activateWindow() only flashes its taskbar button. JawnRemote's
server can, because it may inject input, and the process that sent the last
input event is allowed to set the foreground window.

The ladder, as measured by the P1.5 spike on Windows 11 (118 trials; the lock
was emulated with LockSetForegroundWindow, the stricter mechanism):

  1. SW_RESTORE, only if the window is minimized. A minimized full-screen Qt
     window comes back full screen. On a maximized window that isn't minimized
     it would shrink the window instead (Win32 rule), so never then.
  2. Already in front (or its owned popup is, e.g. a dialog)? Done.
  3. One zero-length relative mouse move through SendInput, then
     SetForegroundWindow: 11/11 under the lock, 5-13 ms, no cursor motion, no
     key event, no flash, and no wait on a busy foreground app.
  4. Plain SetForegroundWindow: works while the lock is open (Windows' idle
     timeout reached, or ForegroundLockTimeout 0). Covers input that Windows
     dropped (an elevated app in front swallows our SendInput silently).
  5. AttachThreadInput to the foreground app's thread + SetForegroundWindow,
     detached in a finally block. Skipped when that app is hung or doesn't
     answer a WM_NULL within HUNG_PROBE_MS: while its GUI thread is busy, this
     step blocks us for as long (1.87 s measured).
  6. Alt tap (Alt down, F24 tap, Alt up): opt-in and off. The same mechanism
     as rung 3, which it never beat, but it hands a real key to the user's
     foreground app.

Otherwise it fails ("failed": Windows has then flashed JawnPlay's taskbar
button), or "locked" when the PC shows its lock screen or another secure
desktop, where no window of ours can be seen and the taskbar can't be reached.

SetForegroundWindow's return value is never trusted (it said TRUE without any
change in the spike): success means GetForegroundWindow() is the window, or its
owned popup, and the window isn't minimized.

Nothing here waits on JawnPlay's own GUI thread, which is often busy right
after a phone `present` (a stream's prepare poll makes blocking qBittorrent
calls on it). A plain ShowWindow / SetWindowPos / BringWindowToTop on another
thread's window is sent to that thread and waits until it pumps messages (600
ms of a busy owner thread = a 606 ms call, measured), so the restore and the
raise are posted instead (ShowWindowAsync, SWP_ASYNCWINDOWPOS), the raise only
after a verified success, and never while attached to the user's thread.
SetForegroundWindow itself only posts the activation to JawnPlay's thread.

Stdlib + ctypes only. Every OS call is a module-level function named in
OS_HOOKS (and the clock in TIME_HOOKS), which the tests replace wholesale.
"""
import ctypes
import threading
import time
from collections import namedtuple
from ctypes import wintypes

import input_win as inp

# How long each SetForegroundWindow gets to show its effect.
SETTLE = 0.15
POLL = 0.005
# A foreground app that doesn't answer a WM_NULL this fast is busy: attaching
# to its input queue would block us for as long as it stays busy.
HUNG_PROBE_MS = 100
# bring_to_front_async's default bound on the caller's wait.
FRONT_TIMEOUT = 1.0

# Everything that looks at or changes the desktop (patched by the tests).
OS_HOOKS = ("window_thread_pid", "is_iconic", "is_visible", "restore",
            "foreground", "root_owner", "set_foreground", "to_top",
            "nudge_input", "alt_tap", "current_thread", "ensure_queue",
            "attach_input", "is_hung", "responds", "screen_locked")
TIME_HOOKS = ("clock", "sleep")

# ok: True, how: already | input | sfw | attach | alt.
# ok: False, how: gone | not_owner | hidden | failed | locked (the lock screen
# or another secure desktop has the input) | late (out of time before the next
# rung) | error, and from bring_to_front_async also timeout | busy, which say
# nothing about where the window ended up.
# ms: wall time. steps: what was tried, for the log (no secrets).
Result = namedtuple("Result", "ok how ms steps")
UNKNOWN = ("timeout", "busy")

SW_RESTORE = 9
GA_ROOTOWNER = 3
PM_NOREMOVE = 0
WM_NULL = 0
SMTO_BLOCK, SMTO_ABORTIFHUNG = 0x1, 0x2
VK_MENU, VK_F24 = 0x12, 0x87
HWND_TOP = 0
SWP_NOSIZE, SWP_NOMOVE, SWP_NOACTIVATE, SWP_ASYNCWINDOWPOS = 0x1, 0x2, 0x10, 0x4000
WTS_CURRENT_SESSION = 0xFFFFFFFF
WTS_SESSION_INFO_EX = 25            # WTS_INFO_CLASS.WTSSessionInfoEx
WTS_SESSIONSTATE_LOCK = 0
UOI_NAME = 2


class _POINT(ctypes.Structure):
    _fields_ = (("x", wintypes.LONG), ("y", wintypes.LONG))


class _MSG(ctypes.Structure):
    _fields_ = (("hwnd", wintypes.HWND), ("message", wintypes.UINT),
                ("wParam", wintypes.WPARAM), ("lParam", wintypes.LPARAM),
                ("time", wintypes.DWORD), ("pt", _POINT), ("lPrivate", wintypes.DWORD))


class _WTSINFOEX_LEVEL1(ctypes.Structure):
    _fields_ = (("SessionId", wintypes.ULONG), ("SessionState", ctypes.c_int),
                ("SessionFlags", wintypes.LONG), ("WinStationName", wintypes.WCHAR * 33),
                ("UserName", wintypes.WCHAR * 21), ("DomainName", wintypes.WCHAR * 18),
                ("LogonTime", ctypes.c_longlong), ("ConnectTime", ctypes.c_longlong),
                ("DisconnectTime", ctypes.c_longlong), ("LastInputTime", ctypes.c_longlong),
                ("CurrentTime", ctypes.c_longlong)) + tuple(
                    (n, wintypes.DWORD) for n in (
                        "IncomingBytes", "OutgoingBytes", "IncomingFrames",
                        "OutgoingFrames", "IncomingCompressedBytes",
                        "OutgoingCompressedBytes"))


class _WTSINFOEX(ctypes.Structure):
    # Data is a union whose only member is level 1.
    _fields_ = (("Level", wintypes.DWORD), ("Data", _WTSINFOEX_LEVEL1))


def _proto(fn, restype, *argtypes):
    fn.restype = restype
    fn.argtypes = argtypes
    return fn


# Own library handles, so these prototypes can't clash with other modules'.
user32 = ctypes.WinDLL("user32", use_last_error=True)
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
wtsapi32 = ctypes.WinDLL("wtsapi32", use_last_error=True)
HWND, DWORD, BOOL, UINT = wintypes.HWND, wintypes.DWORD, wintypes.BOOL, wintypes.UINT
_GetWindowThreadProcessId = _proto(user32.GetWindowThreadProcessId, DWORD,
                                   HWND, ctypes.POINTER(DWORD))
_IsIconic = _proto(user32.IsIconic, BOOL, HWND)
_IsWindowVisible = _proto(user32.IsWindowVisible, BOOL, HWND)
_ShowWindowAsync = _proto(user32.ShowWindowAsync, BOOL, HWND, ctypes.c_int)
_GetForegroundWindow = _proto(user32.GetForegroundWindow, HWND)
_GetAncestor = _proto(user32.GetAncestor, HWND, HWND, UINT)
_SetForegroundWindow = _proto(user32.SetForegroundWindow, BOOL, HWND)
_SetWindowPos = _proto(user32.SetWindowPos, BOOL, HWND, HWND, ctypes.c_int,
                       ctypes.c_int, ctypes.c_int, ctypes.c_int, UINT)
_PeekMessageW = _proto(user32.PeekMessageW, BOOL, ctypes.POINTER(_MSG), HWND,
                       UINT, UINT, UINT)
_AttachThreadInput = _proto(user32.AttachThreadInput, BOOL, DWORD, DWORD, BOOL)
_IsHungAppWindow = _proto(user32.IsHungAppWindow, BOOL, HWND)
_SendMessageTimeoutW = _proto(user32.SendMessageTimeoutW, wintypes.LPARAM, HWND, UINT,
                              wintypes.WPARAM, wintypes.LPARAM, UINT, UINT,
                              ctypes.POINTER(ctypes.c_size_t))
_OpenInputDesktop = _proto(user32.OpenInputDesktop, wintypes.HANDLE, DWORD, BOOL, DWORD)
_GetUserObjectInformationW = _proto(user32.GetUserObjectInformationW, BOOL,
                                    wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p,
                                    DWORD, ctypes.POINTER(DWORD))
_CloseDesktop = _proto(user32.CloseDesktop, BOOL, wintypes.HANDLE)
_WTSQuerySessionInformationW = _proto(wtsapi32.WTSQuerySessionInformationW, BOOL,
                                      wintypes.HANDLE, DWORD, ctypes.c_int,
                                      ctypes.POINTER(ctypes.c_void_p),
                                      ctypes.POINTER(DWORD))
_WTSFreeMemory = _proto(wtsapi32.WTSFreeMemory, None, ctypes.c_void_p)
_GetCurrentThreadId = _proto(kernel32.GetCurrentThreadId, DWORD)


# --------------------------------------------------------------------------- #
#  OS calls (OS_HOOKS / TIME_HOOKS -- patched wholesale by the tests)
# --------------------------------------------------------------------------- #
def window_thread_pid(hwnd):
    """(thread id, process id) owning `hwnd`; (0, 0) if it isn't a window."""
    pid = DWORD(0)
    tid = _GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
    return (int(tid), int(pid.value)) if tid else (0, 0)


def is_iconic(hwnd):
    return bool(_IsIconic(hwnd))


def is_visible(hwnd):
    return bool(_IsWindowVisible(hwnd))


def restore(hwnd):
    """Un-minimize, back to the window's state before it was minimized
    (normal, maximized or full screen). Posted to the window's own thread,
    which carries it out when it next pumps messages: a plain ShowWindow on
    another program's window would wait for that (see the module docstring)."""
    _ShowWindowAsync(hwnd, SW_RESTORE)


def foreground():
    return int(_GetForegroundWindow() or 0)


def root_owner(hwnd):
    return int(_GetAncestor(hwnd, GA_ROOTOWNER) or 0)


def set_foreground(hwnd):
    return bool(_SetForegroundWindow(hwnd))


def to_top(hwnd):
    """Top of the z-order, without activating it and without waiting: posted
    to the window's own thread, where BringWindowToTop would wait until that
    thread pumps messages (see the module docstring)."""
    return bool(_SetWindowPos(hwnd, HWND_TOP, 0, 0, 0, 0,
                              SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE
                              | SWP_ASYNCWINDOWPOS))


def nudge_input():
    """One zero-length relative mouse move: the cursor doesn't move and no
    window gets a key, but this process becomes the last input provider, which
    Windows lets set the foreground. Returns how many events went in."""
    try:
        return inp._send(inp._mouse(flags=inp.MOUSEEVENTF_MOVE))
    except OSError:
        return 0


def alt_tap():
    """Alt down, F24 tap, Alt up, in one SendInput call. The F24 in between
    keeps the Alt release from opening a menu bar."""
    try:
        return inp._send(inp._kbd(vk=VK_MENU), inp._kbd(vk=VK_F24),
                         inp._kbd(vk=VK_F24, flags=inp.KEYEVENTF_KEYUP),
                         inp._kbd(vk=VK_MENU, flags=inp.KEYEVENTF_KEYUP))
    except OSError:
        return 0


def current_thread():
    return int(_GetCurrentThreadId())


def ensure_queue():
    """AttachThreadInput fails unless the calling thread has a message queue."""
    msg = _MSG()
    _PeekMessageW(ctypes.byref(msg), None, 0, 0, PM_NOREMOVE)


def attach_input(tid, to_tid, on):
    return bool(_AttachThreadInput(tid, to_tid, bool(on)))


def is_hung(hwnd):
    """Windows' own verdict: no message pumped for 5 s."""
    return bool(_IsHungAppWindow(hwnd))


def responds(hwnd, ms):
    """True if `hwnd`'s thread answers a WM_NULL (a no-op) within `ms`."""
    result = ctypes.c_size_t(0)
    return bool(_SendMessageTimeoutW(hwnd, WM_NULL, 0, 0, SMTO_BLOCK | SMTO_ABORTIFHUNG,
                                     ms, ctypes.byref(result)))


def _session_locked():
    """The session's lock flag (WTSSessionInfoEx); None if it can't be read."""
    buf, size = ctypes.c_void_p(), DWORD(0)
    if not _WTSQuerySessionInformationW(None, WTS_CURRENT_SESSION, WTS_SESSION_INFO_EX,
                                        ctypes.byref(buf), ctypes.byref(size)):
        return None
    try:
        if not buf.value or size.value < ctypes.sizeof(_WTSINFOEX):
            return None
        info = _WTSINFOEX.from_address(buf.value)
        if info.Level != 1:
            return None
        flags = info.Data.SessionFlags
        return None if flags not in (0, 1) else flags == WTS_SESSIONSTATE_LOCK
    finally:
        _WTSFreeMemory(buf)


def _input_desktop_name():
    """Name of the desktop that has the input ("Default" normally); None when
    this process may not open it, as with Winlogon's (lock screen, UAC)."""
    desk = _OpenInputDesktop(0, False, 0)
    if not desk:
        return None
    try:
        name = ctypes.create_unicode_buffer(64)
        need = DWORD(0)
        if not _GetUserObjectInformationW(desk, UOI_NAME, name, ctypes.sizeof(name),
                                          ctypes.byref(need)):
            return ""
        return name.value
    finally:
        _CloseDesktop(desk)


def screen_locked():
    """True while the PC shows its lock screen, or while another secure
    desktop (a UAC prompt, a screen saver) has the input: then nothing on the
    user's desktop can be seen, let alone clicked. Only ever asked once the
    ladder has failed, to say why, so a wrong answer can't stop a window from
    coming forward."""
    try:
        if _session_locked():
            return True
        return _input_desktop_name() != "Default"
    except Exception:                   # only the reason is at stake: "failed"
        return False


def clock():
    return time.monotonic()


def sleep(seconds):
    time.sleep(seconds)


# --------------------------------------------------------------------------- #
#  The ladder
# --------------------------------------------------------------------------- #
def valid_hwnd(hwnd):
    return isinstance(hwnd, int) and not isinstance(hwnd, bool) and 0 < hwnd < 1 << 64


def _is_front(hwnd):
    fg = foreground()
    if not fg or is_iconic(hwnd):
        return False
    # Its owned popup (a dialog) being in front counts as the window in front.
    return fg == hwnd or root_owner(fg) == hwnd


def _wait(cond, settle):
    end = clock() + settle
    while True:
        if cond():
            return True
        if clock() >= end:
            return False
        sleep(POLL)


def _wait_front(hwnd, settle):
    return _wait(lambda: _is_front(hwnd), settle)


def _sfw(hwnd, settle):
    set_foreground(hwnd)                # its return value proves nothing
    return _wait_front(hwnd, settle)


def _attach(hwnd, settle, steps):
    fg = foreground()
    fg_tid = window_thread_pid(fg)[0] if fg else 0
    me = current_thread()
    if not fg_tid or fg_tid == me:
        steps.append("attach:no_foreground")
        return False
    if is_hung(fg) or not responds(fg, HUNG_PROBE_MS):
        steps.append("attach:hung")
        return False
    ensure_queue()
    if not attach_input(me, fg_tid, True):
        steps.append("attach:refused")
        return False
    # Attached for SetForegroundWindow alone, which doesn't wait on JawnPlay's
    # thread: our thread shares the user's app's input state meanwhile.
    try:
        set_foreground(hwnd)
    finally:
        attach_input(me, fg_tid, False)
    steps.append("attach")
    if not _wait_front(hwnd, settle):
        return False
    to_top(hwnd)
    return True


def bring_to_front(hwnd, pid=None, *, deadline=None, allow_alt=False, settle=None):
    """Bring top-level window `hwnd` to the foreground; a Result.

    `pid`: the window must belong to this process, else nothing is done
    ("not_owner"). `deadline` (a clock() value): no further rung starts after
    it. Call it on a short-lived thread (bring_to_front_async): the attach rung
    can block while the foreground app is busy."""
    settle = SETTLE if settle is None else settle
    t0 = clock()
    steps = []

    def done(ok, how):
        return Result(ok, how, round((clock() - t0) * 1000, 1), tuple(steps))

    def late():
        return deadline is not None and clock() >= deadline

    if not valid_hwnd(hwnd):
        return done(False, "gone")
    tid, owner = window_thread_pid(hwnd)
    if not tid:
        return done(False, "gone")
    if pid is not None and owner != pid:
        steps.append(f"owner:{owner}")
        return done(False, "not_owner")
    if not is_visible(hwnd):
        return done(False, "hidden")    # hidden or closing: not ours to show

    # 1. Un-minimize; only when minimized (a maximized window would shrink).
    # Posted, so give JawnPlay's thread a moment to carry it out; a busy one
    # restores later, and the rungs below wait for that too.
    if is_iconic(hwnd):
        restore(hwnd)
        steps.append("restore")
        _wait(lambda: not is_iconic(hwnd), settle)
    # 2. Already in front, or SW_RESTORE activated it.
    if _is_front(hwnd):
        return done(True, "already")
    # 3. Become the last input provider, then ask.
    if late():
        return done(False, "late")
    if nudge_input():
        steps.append("input")
        if _sfw(hwnd, settle):
            to_top(hwnd)
            return done(True, "input")
    else:
        steps.append("input:not_sent")
    # 4. Plain: the lock may be open.
    if late():
        return done(False, "late")
    steps.append("sfw")
    if _sfw(hwnd, settle):
        return done(True, "sfw")
    # 5. Share the foreground app's input state, unless it's busy.
    if late():
        return done(False, "late")
    if _attach(hwnd, settle, steps):
        return done(True, "attach")
    # 6. Opt-in only: a real key reaches the user's foreground app.
    if allow_alt and not late():
        if alt_tap():
            steps.append("alt")
            if _sfw(hwnd, settle):
                return done(True, "alt")
        else:
            steps.append("alt:not_sent")
    # The lock screen (or UAC's secure desktop) has the input: nothing could
    # have worked, and JawnPlay's taskbar button can't be reached either.
    return done(False, "locked" if screen_locked() else "failed")


_inflight = threading.Lock()


def bring_to_front_async(hwnd, pid=None, timeout=FRONT_TIMEOUT, **kw):
    """bring_to_front on its own daemon thread; the caller waits `timeout` at
    most and then gets "timeout". That thread may still finish later (a busy
    foreground app recovering), but starts no new rung after `timeout`. One at
    a time across all connections: a call while one is still running gets
    "busy" instead of stacking threads."""
    t0 = clock()
    if not _inflight.acquire(blocking=False):
        return Result(False, "busy", 0.0, ())
    box = []

    def run():
        try:
            box.append(bring_to_front(hwnd, pid, deadline=t0 + timeout, **kw))
        except Exception as e:          # a ctypes surprise must not go unanswered
            box.append(Result(False, "error", round((clock() - t0) * 1000, 1),
                              (type(e).__name__,)))
        finally:
            _inflight.release()

    th = threading.Thread(target=run, name="winfocus", daemon=True)
    try:
        th.start()
    except RuntimeError:                # can't start a thread
        _inflight.release()
        return Result(False, "error", 0.0, ("no_thread",))
    th.join(timeout)
    if box:
        return box[0]
    return Result(False, "timeout", round((clock() - t0) * 1000, 1), ())
