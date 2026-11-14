"""
Tests for winfocus.py (bring JawnPlay's window to the front, P1.5).

  py -m unittest -v test_winfocus

Every OS call winfocus makes (winfocus.OS_HOOKS) is replaced by FakeDesktop, a
small model of Windows' foreground rules, so no test raises, restores or
activates a real window or injects any input. The one exception,
RealBindingsTest, checks the ctypes prototypes with read-only calls on a hidden
window it creates itself, plus the null handle.
"""
import ctypes
import os
import threading
import time
import unittest
from ctypes import wintypes
from unittest import mock

import winfocus as wf

# What changes the desktop (everything else only looks).
ACTIONS = ("restore", "set_foreground", "to_top", "nudge_input", "alt_tap",
           "ensure_queue", "attach_input")


class FakeClock:
    """clock() and sleep() for winfocus: sleeping advances the clock."""

    def __init__(self):
        self.t = 500.0

    def clock(self):
        return self.t

    def sleep(self, s):
        self.t += s


class FakeDesktop:
    """Windows' window manager, as far as winfocus can tell.

    `wins` is the set of ways a SetForegroundWindow succeeds: "input" (right
    after our own SendInput), "sfw" (plain), "attach" (while attached to the
    foreground thread), "alt" (right after an Alt tap). The default is the
    measured locked case: only "input". A lock that is open is all four.
    `block` maps a hook name to an Event that hook waits on (a busy app)."""

    OWN_TID = 99        # winfocus's own thread

    def __init__(self):
        self.calls = []
        self.windows = {}
        self.fg = 0
        self.wins = {"input"}
        self.restore_activates = False
        self.restore_works = True
        self.hung = set()           # IsHungAppWindow says so
        self.mute = set()           # doesn't answer a WM_NULL in time
        self.sent = 1               # what SendInput reports
        self.attach_ok = True
        self.sfw_raises = None
        self.locked = False         # lock screen / UAC secure desktop up
        self.restore_lag = 0        # is_iconic calls before a posted restore lands
        self.block = {}
        self._mode = "sfw"
        self._attached = set()
        self._restoring = {}

    def add(self, hwnd, pid, tid=None, iconic=False, visible=True, owner=None):
        self.windows[hwnd] = {"tid": tid or hwnd + 1, "pid": pid, "iconic": iconic,
                              "visible": visible, "owner": owner}
        return hwnd

    def hooks(self):
        def wrap(name):
            def hook(*args):
                self.calls.append((name, args))
                ev = self.block.get(name)
                if ev is not None:
                    ev.wait(5)
                return getattr(self, "_" + name)(*args)
            return hook
        return {name: wrap(name) for name in wf.OS_HOOKS}

    def actions(self):
        return [(n, a) for n, a in self.calls if n in ACTIONS]

    def names(self, which=ACTIONS):
        return [n for n, _ in self.calls if n in which]

    # The hooks.
    def _window_thread_pid(self, h):
        w = self.windows.get(h)
        return (w["tid"], w["pid"]) if w else (0, 0)

    def _is_iconic(self, h):
        if h in self._restoring:            # JawnPlay's thread gets to it
            self._restoring[h] -= 1
            if self._restoring[h] <= 0:
                del self._restoring[h]
                self._restored(h)
        return self.windows[h]["iconic"]

    def _is_visible(self, h):
        return self.windows[h]["visible"]

    def _restore(self, h):
        # Posted (ShowWindowAsync): it lands once the window's thread pumps.
        if self.restore_lag:
            self._restoring[h] = self.restore_lag
        else:
            self._restored(h)

    def _restored(self, h):
        if self.restore_works:
            self.windows[h]["iconic"] = False
            if self.restore_activates:
                self.fg = h

    def _foreground(self):
        return self.fg

    def _root_owner(self, h):
        w = self.windows.get(h)
        return (w["owner"] or h) if w else 0

    def _set_foreground(self, h):
        mode = "attach" if self._attached else self._mode
        self._mode = "sfw"
        if self.sfw_raises is not None:
            raise self.sfw_raises
        if mode in self.wins:
            self.fg = h
        return True                 # whatever happened, as Windows often does

    def _to_top(self, h):
        return True

    def _nudge_input(self):
        if self.sent:
            self._mode = "input"
        return self.sent

    def _alt_tap(self):
        self._mode = "alt"
        return 4

    def _current_thread(self):
        return self.OWN_TID

    def _ensure_queue(self):
        pass

    def _attach_input(self, tid, to_tid, on):
        if not on:
            self._attached.discard(to_tid)
            return True
        if self.attach_ok:
            self._attached.add(to_tid)
        return self.attach_ok

    def _is_hung(self, h):
        return h in self.hung

    def _responds(self, h, ms):
        return h not in self.mute

    def _screen_locked(self):
        return self.locked


class WinfocusCase(unittest.TestCase):
    JP_PID = 4242
    JP = 0x1A2B             # JawnPlay's main window
    DIALOG = 0x1A2D         # its modal dialog (owned by JP)
    USER_PID = 900
    USER = 0x3C4D           # the user's browser, in front

    def setUp(self):
        self.desk = FakeDesktop()
        self.time = FakeClock()
        fakes = self.desk.hooks()
        # A hook added to winfocus without a fake here would touch the real PC.
        self.assertEqual(set(fakes), set(wf.OS_HOOKS))
        fakes.update(clock=self.time.clock, sleep=self.time.sleep)
        for name, fake in fakes.items():
            p = mock.patch.object(wf, name, fake)
            p.start()
            self.addCleanup(p.stop)
        self.desk.add(self.JP, self.JP_PID)
        self.desk.add(self.DIALOG, self.JP_PID, owner=self.JP)
        self.desk.add(self.USER, self.USER_PID, tid=555)
        self.desk.fg = self.USER

    def front(self, hwnd=None, **kw):
        return wf.bring_to_front(self.JP if hwnd is None else hwnd, self.JP_PID, **kw)


class LadderTest(WinfocusCase):
    def test_already_in_front_does_nothing(self):
        self.desk.fg = self.JP
        res = self.front()
        self.assertEqual((res.ok, res.how), (True, "already"))
        self.assertEqual(self.desk.actions(), [])
        # Its own dialog in front counts as JawnPlay in front.
        self.desk.fg = self.DIALOG
        self.assertEqual(self.front().how, "already")
        self.assertEqual(self.desk.actions(), [])

    def test_the_dialog_itself_can_be_brought_forward(self):
        # With a modal open, JawnPlay names the dialog's window.
        res = self.front(self.DIALOG)
        self.assertEqual((res.ok, res.how), (True, "input"))
        self.assertEqual(self.desk.fg, self.DIALOG)

    def test_restores_only_a_minimized_window_and_first(self):
        self.desk.windows[self.JP]["iconic"] = True
        res = self.front()
        self.assertEqual((res.ok, res.how), (True, "input"))
        self.assertEqual(self.desk.names(), ["restore", "nudge_input", "set_foreground",
                                             "to_top"])
        self.assertEqual(res.steps, ("restore", "input"))
        # Not minimized (say maximized): SW_RESTORE would shrink it.
        self.desk.calls.clear()
        self.desk.fg = self.USER
        self.front()
        self.assertNotIn("restore", self.desk.names())

    def test_a_restore_that_activates_is_enough(self):
        self.desk.windows[self.JP]["iconic"] = True
        self.desk.restore_activates = True
        res = self.front()
        self.assertEqual((res.ok, res.how), (True, "already"))
        self.assertEqual(self.desk.names(), ["restore"])

    def test_a_posted_restore_is_given_time_to_land(self):
        # ShowWindowAsync: JawnPlay's thread restores (and, with the lock
        # open, activates) its window a few ms later. No input for that.
        self.desk.windows[self.JP]["iconic"] = True
        self.desk.restore_activates = True
        self.desk.restore_lag = 3
        res = self.front()
        self.assertEqual((res.ok, res.how), (True, "already"))
        self.assertEqual(self.desk.names(), ["restore"])
        # A busy JawnPlay restores only later: the rungs go on, and their
        # check waits for the window to be restored, not just activated.
        self.desk.calls.clear()
        self.desk.fg = self.USER
        self.desk.windows[self.JP]["iconic"] = True
        self.desk.restore_activates = False
        self.desk.restore_lag = 40      # well past the restore's own settle
        res = self.front()
        self.assertEqual((res.ok, res.how), (True, "input"))
        self.assertFalse(self.desk.windows[self.JP]["iconic"])

    def test_in_front_but_still_minimized_is_not_in_front(self):
        self.desk.windows[self.JP]["iconic"] = True
        self.desk.restore_works = False
        self.desk.fg = self.JP
        self.desk.wins = set("input sfw attach".split())
        res = self.front()
        self.assertEqual((res.ok, res.how), (False, "failed"))

    def test_input_rung_comes_first_and_ends_the_ladder(self):
        res = self.front()
        self.assertEqual((res.ok, res.how), (True, "input"))
        self.assertEqual(self.desk.actions(), [("nudge_input", ()),
                                               ("set_foreground", (self.JP,)),
                                               ("to_top", (self.JP,))])
        self.assertEqual(self.desk.fg, self.JP)

    def test_plain_sfw_when_input_is_dropped(self):
        # An elevated app in front: our input is dropped without a word.
        self.desk.wins = {"sfw"}
        res = self.front()
        self.assertEqual((res.ok, res.how), (True, "sfw"))
        self.assertEqual(self.desk.names(), ["nudge_input", "set_foreground",
                                             "set_foreground"])
        self.assertEqual(res.steps, ("input", "sfw"))
        # SendInput refused outright: no point asking twice.
        self.desk.calls.clear()
        self.desk.fg, self.desk.sent = self.USER, 0
        res = self.front()
        self.assertEqual((res.ok, res.how), (True, "sfw"))
        self.assertEqual(self.desk.names(), ["nudge_input", "set_foreground"])
        self.assertEqual(res.steps, ("input:not_sent", "sfw"))

    def test_attach_is_the_last_automatic_rung(self):
        self.desk.wins = {"attach"}
        res = self.front()
        self.assertEqual((res.ok, res.how), (True, "attach"))
        self.assertEqual(self.desk.actions(), [
            ("nudge_input", ()), ("set_foreground", (self.JP,)),
            ("set_foreground", (self.JP,)),
            ("ensure_queue", ()), ("attach_input", (FakeDesktop.OWN_TID, 555, True)),
            ("set_foreground", (self.JP,)),
            ("attach_input", (FakeDesktop.OWN_TID, 555, False)),
            ("to_top", (self.JP,))])
        self.assertEqual(res.steps, ("input", "sfw", "attach"))
        # The probe came before the attach, with its short timeout.
        self.assertIn(("responds", (self.USER, wf.HUNG_PROBE_MS)), self.desk.calls)

    def test_attached_for_set_foreground_alone(self):
        # While attached, our thread shares the user's app's input state, so
        # nothing else runs then: not even a raise, which (were it to wait on
        # a busy JawnPlay) would keep us attached for as long.
        self.desk.wins = {"attach"}
        self.front()
        names = self.desk.names(wf.OS_HOOKS)
        on = names.index("attach_input")
        off = len(names) - 1 - names[::-1].index("attach_input")
        self.assertEqual(names[on + 1:off], ["set_foreground"])
        # A failed attach raises nothing at all.
        self.desk.calls.clear()
        self.desk.fg = self.USER
        self.desk.wins = set()
        self.front()
        self.assertNotIn("to_top", self.desk.names())

    def test_attach_skipped_when_the_foreground_app_is_hung_or_busy(self):
        self.desk.wins = {"attach"}
        self.desk.hung = {self.USER}
        res = self.front()
        self.assertEqual((res.ok, res.how), (False, "failed"))
        self.assertNotIn("attach_input", self.desk.names())
        self.assertNotIn("responds", self.desk.names(wf.OS_HOOKS))  # hung: no probe
        self.assertEqual(res.steps[-1], "attach:hung")
        # Not hung by Windows' 5 s rule, but busy right now.
        self.desk.calls.clear()
        self.desk.hung, self.desk.mute = set(), {self.USER}
        res = self.front()
        self.assertEqual((res.ok, res.how), (False, "failed"))
        self.assertNotIn("attach_input", self.desk.names())
        self.assertEqual(res.steps[-1], "attach:hung")

    def test_no_attach_without_a_foreground_window(self):
        self.desk.fg = 0
        self.desk.wins = {"attach"}
        res = self.front()
        self.assertEqual(res.how, "failed")
        self.assertNotIn("attach_input", self.desk.names())
        self.assertEqual(res.steps[-1], "attach:no_foreground")

    def test_a_refused_attach_tries_nothing_more(self):
        self.desk.attach_ok = False
        self.desk.wins = {"attach"}
        res = self.front()
        self.assertEqual(res.how, "failed")
        self.assertEqual(self.desk.names()[-1], "attach_input")
        self.assertEqual(self.desk.names().count("set_foreground"), 2)
        self.assertEqual(res.steps[-1], "attach:refused")

    def test_detached_even_when_activation_blows_up(self):
        self.desk.wins = set()
        n = len(self.desk.calls)

        def sfw_raises_once_attached(h):
            if self.desk._attached:
                raise OSError("boom")
            return FakeDesktop._set_foreground(self.desk, h)
        with mock.patch.object(self.desk, "_set_foreground", sfw_raises_once_attached):
            with self.assertRaises(OSError):
                self.front()
        attach = [a for nm, a in self.desk.calls[n:] if nm == "attach_input"]
        self.assertEqual(attach, [(FakeDesktop.OWN_TID, 555, True),
                                  (FakeDesktop.OWN_TID, 555, False)])
        self.assertEqual(self.desk._attached, set())

    def test_the_return_value_of_set_foreground_is_never_trusted(self):
        self.desk.wins = set()          # every call says TRUE, nothing changes
        res = self.front()
        self.assertEqual((res.ok, res.how), (False, "failed"))
        self.assertEqual(self.desk.names().count("set_foreground"), 3)
        self.assertEqual(self.desk.fg, self.USER)

    def test_a_full_refusal_stays_well_inside_the_callers_wait(self):
        self.desk.wins = set()
        res = self.front()
        self.assertEqual(res.how, "failed")
        self.assertLess(res.ms, wf.FRONT_TIMEOUT * 1000 * 0.6)

    def test_alt_tap_is_off_unless_asked_for(self):
        self.desk.wins = {"alt"}
        res = self.front()
        self.assertEqual((res.ok, res.how), (False, "failed"))
        self.assertNotIn("alt_tap", self.desk.names())
        self.desk.calls.clear()
        res = self.front(allow_alt=True)
        self.assertEqual((res.ok, res.how), (True, "alt"))
        self.assertEqual(self.desk.names()[-2:], ["alt_tap", "set_foreground"])

    def test_a_window_of_another_process_is_never_touched(self):
        res = wf.bring_to_front(self.USER, self.JP_PID)
        self.assertEqual((res.ok, res.how), (False, "not_owner"))
        self.assertEqual(self.desk.calls, [("window_thread_pid", (self.USER,))])
        self.assertEqual(res.steps, (f"owner:{self.USER_PID}",))

    def test_a_window_that_is_gone(self):
        res = wf.bring_to_front(0x7777, self.JP_PID)
        self.assertEqual((res.ok, res.how), (False, "gone"))
        self.assertEqual(self.desk.calls, [("window_thread_pid", (0x7777,))])
        for bad in (0, -1, True, "123", 1.0, None, 1 << 64):
            self.assertEqual(wf.bring_to_front(bad, self.JP_PID).how, "gone", bad)
        self.assertEqual(len(self.desk.calls), 1)

    def test_a_locked_pc_says_so(self):
        # The lock screen (or a UAC prompt) has the input: SendInput is
        # refused, nothing is in front, nothing works, and there's no taskbar
        # button to click either.
        self.desk.locked = True
        self.desk.fg, self.desk.sent, self.desk.wins = 0, 0, set()
        res = self.front()
        self.assertEqual((res.ok, res.how), (False, "locked"))
        self.assertEqual(res.steps, ("input:not_sent", "sfw", "attach:no_foreground"))
        # Asked only once everything failed, so it can never stand in the way.
        self.desk.calls.clear()
        self.desk.fg, self.desk.sent, self.desk.wins = self.USER, 1, {"input"}
        self.assertEqual(self.front().how, "input")
        self.assertNotIn("screen_locked", self.desk.names(wf.OS_HOOKS))
        # Unlocked, a refusal is a refusal.
        self.desk.fg, self.desk.locked, self.desk.wins = self.USER, False, set()
        self.assertEqual(self.front().how, "failed")

    def test_a_hidden_window_is_left_alone(self):
        self.desk.windows[self.JP]["visible"] = False
        res = self.front()
        self.assertEqual((res.ok, res.how), (False, "hidden"))
        self.assertEqual(self.desk.actions(), [])

    def test_no_new_rung_starts_after_the_deadline(self):
        self.desk.wins = {"attach"}
        res = self.front(deadline=self.time.t + wf.SETTLE * 1.5)
        self.assertEqual((res.ok, res.how), (False, "late"))
        self.assertEqual(self.desk.names(), ["nudge_input", "set_foreground",
                                             "set_foreground"])
        self.desk.calls.clear()
        res = self.front(deadline=self.time.t)
        self.assertEqual(res.how, "late")
        self.assertEqual(self.desk.actions(), [])


class AsyncTest(WinfocusCase):
    def setUp(self):
        super().setUp()
        self.release = threading.Event()
        self.addCleanup(lambda: self.assertTrue(self.slot_free(), "winfocus slot stuck"))
        self.addCleanup(self.release.set)

    def slot_free(self, timeout=3.0):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if wf._inflight.acquire(blocking=False):
                wf._inflight.release()
                return True
            time.sleep(0.01)
        return False

    def test_returns_the_ladders_result(self):
        res = wf.bring_to_front_async(self.JP, self.JP_PID)
        self.assertEqual((res.ok, res.how), (True, "input"))
        res = wf.bring_to_front_async(self.USER, self.JP_PID)
        self.assertEqual((res.ok, res.how), (False, "not_owner"))

    def test_never_waits_longer_than_its_timeout_and_never_stacks(self):
        # The foreground app is busy, and something in the ladder waits on it.
        self.desk.block["nudge_input"] = self.release
        t0 = time.monotonic()
        res = wf.bring_to_front_async(self.JP, self.JP_PID, timeout=0.2)
        elapsed = time.monotonic() - t0
        self.assertEqual((res.ok, res.how), (False, "timeout"))
        self.assertLess(elapsed, 0.6)
        # Still stuck: a second call doesn't start a second thread.
        res = wf.bring_to_front_async(self.JP, self.JP_PID, timeout=0.2)
        self.assertEqual((res.ok, res.how), (False, "busy"))
        self.assertEqual(self.desk.names(("nudge_input",)), ["nudge_input"])
        # The app recovers: the slot frees up, and the next call works.
        self.release.set()
        self.assertTrue(self.slot_free())
        del self.desk.block["nudge_input"]
        self.desk.fg = self.USER
        res = wf.bring_to_front_async(self.JP, self.JP_PID)
        self.assertTrue(res.ok)

    def test_a_crash_is_an_error_and_frees_the_slot(self):
        self.desk.sfw_raises = OSError("boom")
        res = wf.bring_to_front_async(self.JP, self.JP_PID)
        self.assertEqual((res.ok, res.how, res.steps), (False, "error", ("OSError",)))
        self.assertTrue(self.slot_free(0.5))


class InputShapeTest(unittest.TestCase):
    """What nudge_input and alt_tap would inject, captured before SendInput."""

    def capture(self, fn, fail=False):
        got = []

        def send(*inputs):
            got.extend(inputs)
            if fail:
                raise OSError("SendInput failed")
            return len(inputs)
        with mock.patch.object(wf.inp, "_send", send):
            return fn(), got

    def test_nudge_is_one_zero_length_relative_move(self):
        n, got = self.capture(wf.nudge_input)
        self.assertEqual(n, 1)
        (i,) = got
        self.assertEqual(i.type, wf.inp.INPUT_MOUSE)
        self.assertEqual((i.u.mi.dx, i.u.mi.dy, i.u.mi.mouseData), (0, 0, 0))
        self.assertEqual(i.u.mi.dwFlags, wf.inp.MOUSEEVENTF_MOVE)   # relative, no button
        self.assertEqual(self.capture(wf.nudge_input, fail=True)[0], 0)

    def test_alt_tap_is_one_atomic_alt_f24_sequence(self):
        n, got = self.capture(wf.alt_tap)
        self.assertEqual(n, 4)
        up = wf.inp.KEYEVENTF_KEYUP
        self.assertEqual([(i.type, i.u.ki.wVk, i.u.ki.dwFlags) for i in got],
                         [(wf.inp.INPUT_KEYBOARD, wf.VK_MENU, 0),
                          (wf.inp.INPUT_KEYBOARD, wf.VK_F24, 0),
                          (wf.inp.INPUT_KEYBOARD, wf.VK_F24, up),
                          (wf.inp.INPUT_KEYBOARD, wf.VK_MENU, up)])
        self.assertEqual(self.capture(wf.alt_tap, fail=True)[0], 0)


class PostedCallsTest(unittest.TestCase):
    """restore() and to_top() act on JawnPlay's window, which JawnPlay's own
    GUI thread owns. Sent, they'd wait until that thread pumps messages (seconds
    while a stream prepares); posted, they can't hold up the ladder."""

    def record(self, name):
        calls = []
        p = mock.patch.object(wf, name, lambda *a: calls.append(a) or 1)
        p.start()
        self.addCleanup(p.stop)
        return calls

    def test_restore_is_show_window_async(self):
        calls = self.record("_ShowWindowAsync")
        wf.restore(0x1A2B)
        self.assertEqual(calls, [(0x1A2B, 9)])              # SW_RESTORE

    def test_to_top_is_posted_and_never_activates(self):
        calls = self.record("_SetWindowPos")
        self.assertTrue(wf.to_top(0x1A2B))
        (args,) = calls
        self.assertEqual(args[:6], (0x1A2B, 0, 0, 0, 0, 0))  # HWND_TOP, no move
        flags = args[6]
        # SWP_ASYNCWINDOWPOS, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE.
        self.assertEqual(flags & 0x4013, 0x4013, hex(flags))


class _BusyOwner(threading.Thread):
    """A hidden window (never shown, so never activated) on a thread of its
    own, which can be made busy (not pumping messages) on request: JawnPlay's
    GUI thread in a blocking qBittorrent call."""

    BUSY = 0.6

    def __init__(self, u32):
        super().__init__(name="busy-owner", daemon=True)
        self.u32 = u32
        self.hwnd = None
        self.ready = threading.Event()
        self.go_busy = threading.Event()
        self.busy = threading.Event()
        self.stop = threading.Event()

    def run(self):
        u32 = self.u32
        self.hwnd = u32.CreateWindowExW(0, "STATIC", "jr-winfocus-busy", 0, 0, 0, 0, 0,
                                        None, None, None, None)
        self.ready.set()
        msg = wf._MSG()
        try:
            while not self.stop.is_set():
                if self.go_busy.is_set():
                    self.go_busy.clear()
                    self.busy.set()
                    time.sleep(self.BUSY)               # no message pumped
                    self.busy.clear()
                while wf._PeekMessageW(ctypes.byref(msg), None, 0, 0, 1):  # PM_REMOVE
                    u32.DispatchMessageW(ctypes.byref(msg))
                time.sleep(0.002)
        finally:
            if self.hwnd:
                u32.DestroyWindow(self.hwnd)

    def timed(self, fn):
        """How long `fn` takes while this thread is busy."""
        self.go_busy.set()
        assert self.busy.wait(2)
        t0 = time.monotonic()
        fn()
        took = time.monotonic() - t0
        while self.busy.is_set():                       # let it pump again
            time.sleep(0.01)
        return took

    def finish(self):
        self.stop.set()
        self.join(3)


class RealBindingsTest(unittest.TestCase):
    """The ctypes prototypes, on the real user32, read-only: a hidden window
    this test makes itself (never shown, so never activated), and the null
    handle. Nothing that restores, activates or injects input is called; the
    one thing that changes anything is a no-activate z-order request for such
    a hidden window of the test's own."""

    def setUp(self):
        u32 = ctypes.WinDLL("user32", use_last_error=True)
        create = u32.CreateWindowExW
        create.restype = wintypes.HWND
        create.argtypes = (wintypes.DWORD, wintypes.LPCWSTR, wintypes.LPCWSTR,
                           wintypes.DWORD, ctypes.c_int, ctypes.c_int, ctypes.c_int,
                           ctypes.c_int, wintypes.HWND, wintypes.HMENU,
                           wintypes.HINSTANCE, wintypes.LPVOID)
        destroy = u32.DestroyWindow
        destroy.restype, destroy.argtypes = wintypes.BOOL, (wintypes.HWND,)
        u32.DispatchMessageW.argtypes = (ctypes.POINTER(wf._MSG),)
        self.u32 = u32
        # No WS_VISIBLE: it never appears and never takes the foreground.
        hwnd = create(0, "STATIC", "jr-winfocus-test", 0, 0, 0, 0, 0,
                      None, None, None, None)
        self.assertTrue(hwnd)
        self.hwnd = int(hwnd)
        self.addCleanup(destroy, self.hwnd)
        # Check for messages once, as a GUI thread does: one that hasn't for 5 s
        # (earlier test modules made this thread a GUI thread) is "hung" to
        # IsHungAppWindow, and so would be this window.
        wf.ensure_queue()

    def test_lookups(self):
        self.assertEqual(wf.window_thread_pid(self.hwnd),
                         (wf.current_thread(), os.getpid()))
        self.assertEqual(wf.window_thread_pid(0), (0, 0))
        self.assertFalse(wf.is_visible(self.hwnd))
        self.assertFalse(wf.is_iconic(self.hwnd))
        self.assertFalse(wf.is_hung(self.hwnd))
        self.assertTrue(wf.responds(self.hwnd, 50))
        self.assertEqual(wf.root_owner(self.hwnd), self.hwnd)
        self.assertIsInstance(wf.foreground(), int)

    def test_the_ladder_stops_before_doing_anything(self):
        res = wf.bring_to_front(self.hwnd, os.getpid())
        self.assertEqual((res.ok, res.how), (False, "hidden"))
        res = wf.bring_to_front(self.hwnd, os.getpid() + 4)
        self.assertEqual((res.ok, res.how), (False, "not_owner"))
        self.assertEqual(wf.bring_to_front(0).how, "gone")

    def test_raising_never_waits_on_a_busy_window_thread(self):
        owner = _BusyOwner(self.u32)
        owner.start()
        self.addCleanup(owner.finish)
        self.assertTrue(owner.ready.wait(2))
        h = int(owner.hwnd)
        # The premise: a plain cross-thread SetWindowPos (no-activate, so
        # harmless) waits for as long as the owner doesn't pump.
        plain = 0x13                    # SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE
        self.assertGreater(owner.timed(lambda: wf._SetWindowPos(h, 0, 0, 0, 0, 0, plain)),
                           _BusyOwner.BUSY / 2)
        # to_top doesn't, and its window wasn't shown by it either.
        self.assertLess(owner.timed(lambda: wf.to_top(h)), 0.15)
        self.assertFalse(wf.is_visible(h))

    def test_screen_lock_lookups(self):
        # Read-only, and whatever the PC shows right now (it may be locked
        # while the tests run): only the shapes are checked.
        self.assertIn(wf._session_locked(), (True, False, None))
        name = wf._input_desktop_name()
        self.assertTrue(name is None or isinstance(name, str), name)
        self.assertIsInstance(wf.screen_locked(), bool)


if __name__ == "__main__":
    unittest.main()
