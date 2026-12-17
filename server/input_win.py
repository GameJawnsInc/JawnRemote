"""
Win32 input injection via SendInput (ctypes, no external dependencies).

Provides relative and exact mouse movement, buttons, scroll wheel, Unicode
text typing, named special keys with modifier combos (e.g. Ctrl+C), and
modifier keys held down across clicks (Shift+click).

Struct layout is carefully sized for 64-bit Python (ULONG_PTR == c_size_t).
"""
import contextlib
import ctypes
import math
import threading
import time
from ctypes import wintypes

user32 = ctypes.WinDLL("user32", use_last_error=True)
try:
    shcore = ctypes.WinDLL("shcore")
except OSError:                            # before Windows 8.1
    shcore = None

# ---- input type ----
INPUT_MOUSE = 0
INPUT_KEYBOARD = 1

# ---- mouse event flags ----
MOUSEEVENTF_MOVE = 0x0001
MOUSEEVENTF_LEFTDOWN = 0x0002
MOUSEEVENTF_LEFTUP = 0x0004
MOUSEEVENTF_RIGHTDOWN = 0x0008
MOUSEEVENTF_RIGHTUP = 0x0010
MOUSEEVENTF_MIDDLEDOWN = 0x0020
MOUSEEVENTF_MIDDLEUP = 0x0040
MOUSEEVENTF_XDOWN = 0x0080
MOUSEEVENTF_XUP = 0x0100
MOUSEEVENTF_WHEEL = 0x0800
MOUSEEVENTF_HWHEEL = 0x1000
MOUSEEVENTF_VIRTUALDESK = 0x4000
MOUSEEVENTF_ABSOLUTE = 0x8000
WHEEL_DELTA = 120

# ---- keyboard event flags ----
KEYEVENTF_EXTENDEDKEY = 0x0001
KEYEVENTF_KEYUP = 0x0002
KEYEVENTF_UNICODE = 0x0004
KEYEVENTF_SCANCODE = 0x0008

# ULONG_PTR is a pointer-sized *unsigned integer*, not a pointer.
ULONG_PTR = ctypes.c_size_t


class MOUSEINPUT(ctypes.Structure):
    _fields_ = (
        ("dx", wintypes.LONG),
        ("dy", wintypes.LONG),
        ("mouseData", wintypes.DWORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ULONG_PTR),
    )


class KEYBDINPUT(ctypes.Structure):
    _fields_ = (
        ("wVk", wintypes.WORD),
        ("wScan", wintypes.WORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ULONG_PTR),
    )


class HARDWAREINPUT(ctypes.Structure):
    _fields_ = (
        ("uMsg", wintypes.DWORD),
        ("wParamL", wintypes.WORD),
        ("wParamH", wintypes.WORD),
    )


class _INPUT_UNION(ctypes.Union):
    _fields_ = (("mi", MOUSEINPUT), ("ki", KEYBDINPUT), ("hi", HARDWAREINPUT))


class INPUT(ctypes.Structure):
    _fields_ = (("type", wintypes.DWORD), ("u", _INPUT_UNION))


user32.SendInput.argtypes = (wintypes.UINT, ctypes.POINTER(INPUT), ctypes.c_int)
user32.SendInput.restype = wintypes.UINT

user32.VkKeyScanW.argtypes = (wintypes.WCHAR,)
user32.VkKeyScanW.restype = ctypes.c_short

# VK -> scan code; the high byte is the 0xE0 / 0xE1 prefix, if any.
MAPVK_VK_TO_VSC_EX = 4
user32.MapVirtualKeyW.argtypes = (wintypes.UINT, wintypes.UINT)
user32.MapVirtualKeyW.restype = wintypes.UINT


class POINT(ctypes.Structure):
    _fields_ = (("x", wintypes.LONG), ("y", wintypes.LONG))


user32.GetCursorPos.argtypes = (ctypes.POINTER(POINT),)
user32.GetCursorPos.restype = wintypes.BOOL


class RECT(ctypes.Structure):
    _fields_ = (("left", wintypes.LONG), ("top", wintypes.LONG),
                ("right", wintypes.LONG), ("bottom", wintypes.LONG))


class MONITORINFO(ctypes.Structure):
    _fields_ = (("cbSize", wintypes.DWORD), ("rcMonitor", RECT),
                ("rcWork", RECT), ("dwFlags", wintypes.DWORD))


class CURSORINFO(ctypes.Structure):
    _fields_ = (("cbSize", wintypes.DWORD), ("flags", wintypes.DWORD),
                ("hCursor", ctypes.c_void_p), ("ptScreenPos", POINT))


CURSOR_SHOWING = 0x0001
MONITOR_DEFAULTTONEAREST = 2
MDT_EFFECTIVE_DPI = 0
SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN = 76, 77
SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN = 78, 79

user32.GetCursorInfo.argtypes = (ctypes.POINTER(CURSORINFO),)
user32.GetCursorInfo.restype = wintypes.BOOL
user32.GetClipCursor.argtypes = (ctypes.POINTER(RECT),)
user32.GetClipCursor.restype = wintypes.BOOL
user32.MonitorFromPoint.argtypes = (POINT, wintypes.DWORD)
user32.MonitorFromPoint.restype = ctypes.c_void_p
user32.GetMonitorInfoW.argtypes = (ctypes.c_void_p, ctypes.POINTER(MONITORINFO))
user32.GetMonitorInfoW.restype = wintypes.BOOL
user32.GetSystemMetrics.argtypes = (ctypes.c_int,)
user32.GetSystemMetrics.restype = ctypes.c_int
if shcore is not None:
    shcore.GetDpiForMonitor.argtypes = (
        ctypes.c_void_p, ctypes.c_int,
        ctypes.POINTER(wintypes.UINT), ctypes.POINTER(wintypes.UINT))
    shcore.GetDpiForMonitor.restype = ctypes.c_long

try:
    _SetThreadDpiCtx = user32.SetThreadDpiAwarenessContext
    _SetThreadDpiCtx.argtypes = (ctypes.c_void_p,)
    _SetThreadDpiCtx.restype = ctypes.c_void_p
except AttributeError:                     # Windows before 10 1607
    _SetThreadDpiCtx = None


def _send(*inputs):
    n = len(inputs)
    if n == 0:
        return 0
    arr = (INPUT * n)(*inputs)
    sent = user32.SendInput(n, arr, ctypes.sizeof(INPUT))
    if sent != n:
        raise ctypes.WinError(ctypes.get_last_error())
    return sent


def _mouse(dx=0, dy=0, data=0, flags=0):
    inp = INPUT()
    inp.type = INPUT_MOUSE
    inp.u.mi = MOUSEINPUT(
        dx=int(dx), dy=int(dy), mouseData=int(data) & 0xFFFFFFFF,
        dwFlags=flags, time=0, dwExtraInfo=0,
    )
    return inp


def _kbd(vk=0, scan=0, flags=0):
    inp = INPUT()
    inp.type = INPUT_KEYBOARD
    inp.u.ki = KEYBDINPUT(
        wVk=vk, wScan=scan, dwFlags=flags, time=0, dwExtraInfo=0,
    )
    return inp


# =================== Mouse ===================

_BTN = {
    "left": (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP),
    "right": (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP),
    "middle": (MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP),
}


def move(dx, dy):
    """Relative mouse movement. Windows' pointer speed and "Enhance pointer
    precision" acceleration apply, as for a real mouse."""
    if dx or dy:
        _send(_mouse(dx=dx, dy=dy, flags=MOUSEEVENTF_MOVE))


# ---- exact movement ----
# The phone's trackpad does its own acceleration. Relative moves would get
# Windows' acceleration on top, which reshapes every packet by its size
# (measured on a 300% 4K screen: 1.7x for a 1-count packet, over 6x for a
# fast one): short moves come out short, and a stop's small corrections come
# out uneven. So move_exact() places the cursor itself, with absolute input,
# and keeps the sub-pixel remainder between calls.

@contextlib.contextmanager
def _physical_pixels():
    """Per-monitor DPI awareness for the calling thread, so cursor positions,
    monitor rects and screen metrics are physical pixels (the process itself
    is DPI-unaware). Yields False where the switch isn't available."""
    prev = None
    if _SetThreadDpiCtx:
        prev = _SetThreadDpiCtx(ctypes.c_void_p(-4))       # PER_MONITOR_AWARE_V2
        if not prev:
            prev = _SetThreadDpiCtx(ctypes.c_void_p(-3))   # PER_MONITOR_AWARE
    try:
        yield bool(prev)
    finally:
        if prev:
            _SetThreadDpiCtx(ctypes.c_void_p(prev))


class _ExactState:
    def __init__(self):
        self.lock = threading.Lock()
        self.fx = self.fy = 0.0     # where the cursor should be, sub-pixel
        self.px = self.py = None    # the pixel last placed there (None: unsynced)
        self.rx = self.ry = 0.0     # remainder of the relative fallback


_exact = _ExactState()


def _monitor_rect(x, y):
    """The rect of the monitor at (x, y), or the nearest one."""
    hmon = user32.MonitorFromPoint(POINT(x, y), MONITOR_DEFAULTTONEAREST)
    mi = MONITORINFO()
    mi.cbSize = ctypes.sizeof(MONITORINFO)
    if hmon and user32.GetMonitorInfoW(hmon, ctypes.byref(mi)):
        return hmon, mi.rcMonitor
    return hmon, None


def _monitor_scale(hmon, aware):
    """Physical pixels per logical (96-DPI) pixel on that monitor."""
    if not aware or shcore is None or not hmon:
        return 1.0
    dx, dy = wintypes.UINT(), wintypes.UINT()
    if shcore.GetDpiForMonitor(hmon, MDT_EFFECTIVE_DPI,
                               ctypes.byref(dx), ctypes.byref(dy)) != 0:
        return 1.0
    return max(dx.value, 96) / 96.0


def move_exact(dx, dy):
    """Move the cursor (dx, dy) logical pixels (1/96 inch at the monitor's
    scale; fractions add up), with no Windows acceleration. A hidden cursor
    (a game's mouse-look, a browser's pointer lock) gets relative motion
    instead, since those read raw mouse counts."""
    st = _exact
    with st.lock, _physical_pixels() as aware:
        ci = CURSORINFO()
        ci.cbSize = ctypes.sizeof(CURSORINFO)
        shown = (not user32.GetCursorInfo(ctypes.byref(ci))
                 or ci.flags & CURSOR_SHOWING)
        if not shown:
            st.px = st.py = None
            st.rx += dx
            st.ry += dy
            ix, iy = int(st.rx), int(st.ry)
            st.rx -= ix
            st.ry -= iy
            move(ix, iy)
            return
        cur = POINT()
        user32.GetCursorPos(ctypes.byref(cur))
        # Moved by something else (the PC's own mouse, an app, a relative
        # move): carry on from where it is now.
        if (st.px is None or abs(cur.x - st.px) > 1
                or abs(cur.y - st.py) > 1):
            st.fx, st.fy = float(cur.x), float(cur.y)
        hmon, _ = _monitor_rect(cur.x, cur.y)
        k = _monitor_scale(hmon, aware)
        fx = st.fx + dx * k
        fy = st.fy + dy * k
        # Stop at the screen edges like a mouse does, so pushing past one and
        # coming back responds at once (no hidden overshoot to work off).
        _, r = _monitor_rect(math.floor(fx), math.floor(fy))
        if r is not None:
            fx = min(max(fx, r.left), r.right - 1)
            fy = min(max(fy, r.top), r.bottom - 1)
        clip = RECT()
        if user32.GetClipCursor(ctypes.byref(clip)):
            fx = min(max(fx, clip.left), clip.right - 1)
            fy = min(max(fy, clip.top), clip.bottom - 1)
        st.fx, st.fy = fx, fy
        ix, iy = math.floor(fx + 0.5), math.floor(fy + 0.5)
        st.px, st.py = ix, iy
        if (ix, iy) == (cur.x, cur.y):
            return
        vx = user32.GetSystemMetrics(SM_XVIRTUALSCREEN)
        vy = user32.GetSystemMetrics(SM_YVIRTUALSCREEN)
        vw = user32.GetSystemMetrics(SM_CXVIRTUALSCREEN) or 1
        vh = user32.GetSystemMetrics(SM_CYVIRTUALSCREEN) or 1
        # 0..65535 spans the virtual desktop: aim at the pixel's centre.
        nx = ((2 * (ix - vx) + 1) * 65536) // (2 * vw)
        ny = ((2 * (iy - vy) + 1) * 65536) // (2 * vh)
        _send(_mouse(dx=nx, dy=ny, flags=MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE
                     | MOUSEEVENTF_VIRTUALDESK))


def mouse_down(button="left"):
    down, _ = _BTN.get(button, _BTN["left"])
    _send(_mouse(flags=down))


def mouse_up(button="left"):
    _, up = _BTN.get(button, _BTN["left"])
    _send(_mouse(flags=up))


def click(button="left"):
    down, up = _BTN.get(button, _BTN["left"])
    _send(_mouse(flags=down), _mouse(flags=up))


def scroll(dy=0, dx=0):
    """Scroll wheel. dy/dx are in wheel units (WHEEL_DELTA == 120 per notch).
    Positive dy scrolls up, positive dx scrolls right."""
    if dy:
        _send(_mouse(data=dy, flags=MOUSEEVENTF_WHEEL))
    if dx:
        _send(_mouse(data=dx, flags=MOUSEEVENTF_HWHEEL))


def get_cursor_pos():
    p = POINT()
    user32.GetCursorPos(ctypes.byref(p))
    return (p.x, p.y)


# =================== Keyboard ===================

def _utf16_units(ch):
    b = ch.encode("utf-16-le")
    return [b[i] | (b[i + 1] << 8) for i in range(0, len(b), 2)]


def type_text(s):
    """Type an arbitrary unicode string via scancode injection (handles any
    character, independent of keyboard layout). Not for shortcuts."""
    inputs = []
    for ch in s:
        for cu in _utf16_units(ch):
            inputs.append(_kbd(scan=cu, flags=KEYEVENTF_UNICODE))
            inputs.append(_kbd(scan=cu, flags=KEYEVENTF_UNICODE | KEYEVENTF_KEYUP))
    # Send in chunks to stay well under the OS input batch limits.
    for i in range(0, len(inputs), 200):
        _send(*inputs[i:i + 200])


# Virtual-key codes for named keys.
VK = {
    "enter": 0x0D, "return": 0x0D,
    "backspace": 0x08, "tab": 0x09, "escape": 0x1B, "esc": 0x1B,
    "space": 0x20,
    "left": 0x25, "up": 0x26, "right": 0x27, "down": 0x28,
    "delete": 0x2E, "del": 0x2E, "insert": 0x2D,
    "home": 0x24, "end": 0x23, "pageup": 0x21, "pagedown": 0x22,
    "capslock": 0x14, "numlock": 0x90, "scrolllock": 0x91, "pause": 0x13,
    "printscreen": 0x2C, "prtsc": 0x2C, "apps": 0x5D, "menu_key": 0x5D,
    "ctrl": 0x11, "control": 0x11, "lctrl": 0xA2, "rctrl": 0xA3,
    "alt": 0x12, "lalt": 0xA4, "ralt": 0xA5,
    "shift": 0x10, "lshift": 0xA0, "rshift": 0xA1,
    "win": 0x5B, "lwin": 0x5B, "rwin": 0x5C, "meta": 0x5B,
    "f1": 0x70, "f2": 0x71, "f3": 0x72, "f4": 0x73, "f5": 0x74, "f6": 0x75,
    "f7": 0x76, "f8": 0x77, "f9": 0x78, "f10": 0x79, "f11": 0x7A, "f12": 0x7B,
    "volumeup": 0xAF, "volumedown": 0xAE, "volumemute": 0xAD, "mute": 0xAD,
    "medianext": 0xB0, "mediaprev": 0xB1, "mediastop": 0xB2,
    "mediaplaypause": 0xB3, "playpause": 0xB3,
    "browserback": 0xA6, "browserforward": 0xA7,
    # Aliases people type into macros (the keyboard bar shows PgUp/PgDn/Ins).
    "pgup": 0x21, "pgdn": 0x22, "pgdown": 0x22, "ins": 0x2D,
    "bksp": 0x08, "caps": 0x14, "printscr": 0x2C, "prtscn": 0x2C,
}
VK.update({f"f{i}": 0x6F + i for i in range(13, 25)})  # f13..f24 = 0x7C..0x87

# Keys that require the extended-key flag for correct behaviour.
_EXTENDED = {
    0x25, 0x26, 0x27, 0x28,  # arrows
    0x2E, 0x2D, 0x24, 0x23, 0x21, 0x22,  # nav cluster
    0x5B, 0x5C, 0x5D,  # win / apps
    0xA3, 0xA5,  # right ctrl / right alt
    0x2C, 0x90,  # printscreen / numlock
    0xAD, 0xAE, 0xAF, 0xB0, 0xB1, 0xB2, 0xB3,  # media
    0xA6, 0xA7,
}

_MODIFIER_NAMES = {"ctrl", "control", "alt", "shift", "win", "meta", "cmd"}


def _ext(vk):
    return KEYEVENTF_EXTENDEDKEY if vk in _EXTENDED else 0


def _vk_input(vk, up=False):
    """A virtual-key event that also carries the key's hardware scan code, so
    apps that read scan codes (games, RDP/VM windows, browsers' KeyboardEvent
    .code) see a real key rather than scan code 0. wVk stays authoritative."""
    flags = _ext(vk) | (KEYEVENTF_KEYUP if up else 0)
    sc = user32.MapVirtualKeyW(vk, MAPVK_VK_TO_VSC_EX)
    pre = (sc >> 8) & 0xFF
    if pre == 0xE1:        # Pause: a multi-byte sequence; leave it unset
        sc = 0
    elif pre == 0xE0:
        flags |= KEYEVENTF_EXTENDEDKEY
    return _kbd(vk=vk, scan=sc & 0xFF, flags=flags)


def _vk_for_char(ch):
    """Returns (vk, shift_state) for a single character, or None. shift_state
    is VkKeyScanW's high byte: 1 = Shift, 2 = Ctrl, 4 = Alt (6 = AltGr)."""
    try:
        res = user32.VkKeyScanW(ch)
    except ctypes.ArgumentError:   # beyond one UTF-16 unit (emoji): no key
        return None
    if res == -1:
        return None
    vk = res & 0xFF
    shift_state = (res >> 8) & 0xFF
    return vk, shift_state


def key(name, modifiers=()):
    """Press a named key (or single character) with optional modifiers held.
    Used for special keys and shortcuts like Ctrl+C. Raises ValueError, before
    pressing anything, for a key it can't resolve -- so a typo never taps a
    bare Win (opens Start) or Alt (focuses the menu bar)."""
    name = str(name)
    name_l = name.lower()
    mod_vks = []
    for m in modifiers or ():
        m = str(m).lower()
        if m in ("cmd", "meta"):
            m = "win"
        mv = VK.get(m)
        if mv and mv not in mod_vks and mv not in _held:
            mod_vks.append(mv)

    # Resolve the main key first.
    vk = VK.get(name_l)
    if vk is None and len(name) > 1:
        # "page down" / "page_down" / "page-down" -> "pagedown"
        vk = VK.get(name_l.replace(" ", "").replace("_", "").replace("-", ""))
    main = []
    if vk is not None:
        main.append(_vk_input(vk))
        main.append(_vk_input(vk, up=True))
    elif len(name) == 1:
        info = _vk_for_char(name)
        if info is None or info[0] == 0xFF or (info[1] & 6 and not mod_vks):
            # Not on this layout's keys, or needs AltGr/Ctrl+Alt (e.g. '@' on
            # a German layout): type the character itself instead. With
            # modifiers held there's no key to combine them with.
            if mod_vks:
                raise ValueError(f"unknown key {name!r}")
            type_text(name)
            return
        vk, shift_state = info
        add_shift = (bool(shift_state & 1) and 0x10 not in mod_vks
                     and 0x10 not in _held)
        if add_shift:
            main.append(_vk_input(0x10))
        main.append(_vk_input(vk))
        main.append(_vk_input(vk, up=True))
        if add_shift:
            main.append(_vk_input(0x10, up=True))
    else:
        raise ValueError(f"unknown key {name!r}")

    seq = [_vk_input(mv) for mv in mod_vks]
    seq += main
    seq += [_vk_input(mv, up=True) for mv in reversed(mod_vks)]
    _send(*seq)


# ---- modifiers held across clicks (Shift+click, Ctrl+click, Ctrl+scroll) ----
HOLD_KEYS = {"ctrl": 0x11, "shift": 0x10, "alt": 0x12, "win": 0x5B}
# Released on their own, Alt focuses a window's menu bar and Win opens Start.
# An unassigned key tapped first tells Windows they were used in a combo.
_MENU_MASK_VK = 0xE8
_held = set()            # VKs down through key_down(); key() leaves them be
_held_lock = threading.Lock()


def key_down(name):
    """Press and keep holding a modifier (one of HOLD_KEYS)."""
    vk = HOLD_KEYS[name]
    with _held_lock:
        if vk in _held:
            return
        _send(_vk_input(vk))
        _held.add(vk)


def key_up(name):
    """Release a modifier held by key_down()."""
    vk = HOLD_KEYS[name]
    with _held_lock:
        if vk not in _held:
            return
        seq = []
        if vk in (0x12, 0x5B):
            seq += [_kbd(vk=_MENU_MASK_VK),
                    _kbd(vk=_MENU_MASK_VK, flags=KEYEVENTF_KEYUP)]
        seq.append(_vk_input(vk, up=True))
        _send(*seq)
        _held.discard(vk)


if __name__ == "__main__":
    # Tiny self-test: nudge the cursor and put it back.
    import time
    x0, y0 = get_cursor_pos()
    print("cursor at", (x0, y0))
    move(40, 0)
    time.sleep(0.05)
    x1, y1 = get_cursor_pos()
    print("after move:", (x1, y1), "delta", (x1 - x0, y1 - y0))
    move(-40, 0)
    print("INPUT struct size:", ctypes.sizeof(INPUT), "(expect 40 on x64)")
