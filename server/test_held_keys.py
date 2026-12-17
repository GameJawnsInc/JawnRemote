"""
Tests for modifiers held across clicks (kd / ku) and exact moves ("m" with
p=1). Nothing here reaches the PC's real keyboard or cursor: the server's
input module is faked, and input_win's own tests catch its SendInput batches.

  py -m unittest test_held_keys
"""
import threading
import unittest
from types import SimpleNamespace
from unittest import mock

import input_win as iw
import server as srv


class FakeInp:
    HOLD_KEYS = iw.HOLD_KEYS

    def __init__(self):
        self.calls = []

    def key_down(self, k):
        self.calls.append(("kd", k))

    def key_up(self, k):
        self.calls.append(("ku", k))

    def move(self, x, y):
        self.calls.append(("m", x, y))

    def move_exact(self, x, y):
        self.calls.append(("mx", x, y))

    def mouse_up(self, b):
        self.calls.append(("up", b))


def handler(server):
    h = srv.Handler.__new__(srv.Handler)   # no socket: just the input path
    h.server = server
    return h


class ServerHeldKeysTest(unittest.TestCase):
    def setUp(self):
        self.inp = FakeInp()
        p = mock.patch.object(srv, "inp", self.inp)
        p.start()
        self.addCleanup(p.stop)
        self.server = SimpleNamespace(
            btn_lock=threading.Lock(), btn_holder={}, key_holder={})

    def test_kd_ku_modifiers_only(self):
        h = handler(self.server)
        h.do_input("kd", {"k": "Shift"})
        h.do_input("kd", {"k": "f4"})        # not a modifier: ignored
        h.do_input("kd", {})
        h.do_input("ku", {"k": "shift"})
        h.do_input("ku", {"k": "shift"})     # not held any more: nothing
        self.assertEqual(self.inp.calls, [("kd", "shift"), ("ku", "shift")])
        self.assertEqual(self.server.key_holder, {})

    def test_dropped_link_lets_go_of_its_own_keys_only(self):
        a, b = handler(self.server), handler(self.server)
        a.do_input("kd", {"k": "shift"})
        a.do_input("kd", {"k": "alt"})
        b.do_input("kd", {"k": "ctrl"})
        self.inp.calls.clear()
        a._release_held()
        self.assertCountEqual(self.inp.calls, [("ku", "shift"), ("ku", "alt")])
        self.assertEqual(self.server.key_holder, {"ctrl": b})

    def test_exact_move_only_with_p(self):
        h = handler(self.server)
        h.do_input("m", {"x": 1.25, "y": -2, "p": 1})
        h.do_input("m", {"x": 3, "y": 4})
        self.assertEqual(self.inp.calls, [("mx", 1.25, -2.0), ("m", 3, 4)])

    def test_caps_say_so(self):
        self.assertEqual(srv.CAPS.get("mp"), 1)
        self.assertEqual(srv.CAPS.get("hold"), 1)


class InputWinHeldTest(unittest.TestCase):
    """input_win's key batches, with SendInput itself faked."""

    def setUp(self):
        self.batches = []
        p = mock.patch.object(iw, "_send",
                              lambda *inputs: self.batches.append(inputs))
        p.start()
        self.addCleanup(p.stop)
        self.addCleanup(iw._held.clear)

    def keys(self):
        return [(i.u.ki.wVk, bool(i.u.ki.dwFlags & iw.KEYEVENTF_KEYUP))
                for batch in self.batches for i in batch]

    def test_a_shortcut_leaves_a_held_shift_down(self):
        iw.key_down("shift")
        iw.key("enter", ["shift", "ctrl"])
        # Shift went down once (key_down) and key() neither re-pressed nor
        # released it; Ctrl came and went with the key.
        self.assertEqual(self.keys(), [
            (0x10, False),
            (0x11, False), (0x0D, False), (0x0D, True), (0x11, True),
        ])

    def test_releasing_alt_or_win_is_masked(self):
        iw.key_down("alt")
        iw.key_down("alt")                   # already down: nothing more
        iw.key_up("alt")
        iw.key_up("alt")                     # already up: nothing more
        iw.key_down("shift")
        iw.key_up("shift")                   # Shift needs no mask
        self.assertEqual(self.keys(), [
            (0x12, False), (0xE8, False), (0xE8, True), (0x12, True),
            (0x10, False), (0x10, True),
        ])


if __name__ == "__main__":
    unittest.main()
