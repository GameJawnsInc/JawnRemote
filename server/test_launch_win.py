"""
Tests for the quick-launch path (launch_win + the server's "launch" frame).

Nothing here opens anything on the PC. LaunchTest fakes os.startfile and
shutil.which. StartTest and ServerLaunchTest fake launch() itself, and also
fence off os.startfile and shutil.which: a launch thread that outlived its fake
fails the test instead of reaching the real shell. The server runs on 127.0.0.1
with an OS-picked port.

  py -m unittest test_launch_win
"""
import base64
import json
import os
import socket
import threading
import time
import unittest
from unittest import mock

import launch_win as lch
import server as srv
from test_jawnplay_bridge import wait_for, ws_frame, ws_read


def win_error(code):
    e = OSError(22, "fake shell error")
    e.winerror = code
    return e


def fence_off_the_shell(test):
    """For tests that fake launch(): stubs in place of os.startfile and
    shutil.which, and a check at the end that nothing reached them. Call it
    first in setUp, so its cleanups run last (after every launch thread is
    done and the launch() fake is gone)."""
    reached = []

    def startfile(*a, **k):
        reached.append(("startfile", a))
        raise OSError("the real os.startfile was reached in a test")

    def which(*a, **k):
        reached.append(("which", a))
        return None
    for name, fake, kw in (("startfile", startfile, {"create": True}),
                           ("which", which, {})):
        p = mock.patch.object(lch.os if name == "startfile" else lch.shutil,
                              name, fake, **kw)
        p.start()
        test.addCleanup(p.stop)
    test.addCleanup(lambda: test.assertEqual(reached, []))


def drain(test):
    """Cleanup: every launch thread has finished (none can still look up
    launch() after its fake is removed)."""
    test.addCleanup(lambda: test.assertTrue(
        wait_for(lambda: not lch._pending), "a launch thread never finished"))


class LaunchTest(unittest.TestCase):
    """launch(): the shell open and its PATH fallback."""

    def setUp(self):
        self.opened = []
        self.raises = {}          # target -> OSError os.startfile raises for it
        self.which = {}         # name -> what shutil.which returns

        def startfile(target):
            self.opened.append(target)
            if target in self.raises:
                raise self.raises[target]
        p = mock.patch.object(lch.os, "startfile", startfile, create=True)
        p.start()
        self.addCleanup(p.stop)
        p = mock.patch.object(lch.shutil, "which", lambda name: self.which.get(name))
        p.start()
        self.addCleanup(p.stop)

    def test_opens_once_and_strips_quotes(self):
        self.assertTrue(lch.launch('  "C:\\Apps\\VLC\\vlc.exe"  '))
        self.assertEqual(self.opened, ["C:\\Apps\\VLC\\vlc.exe"])

    def test_empty_opens_nothing(self):
        self.assertFalse(lch.launch('  ""  '))
        self.assertEqual(self.opened, [])

    def test_a_cancelled_prompt_is_not_shown_again(self):
        exe = "C:\\Downloads\\Tool\\tool.exe"
        self.raises[exe] = win_error(lch.ERROR_CANCELLED)
        self.which[exe] = "C:\\Elsewhere\\tool.exe"
        # Only the error rule may stop the retry here, not the same-path guard.
        with mock.patch.object(lch, "_same_path", lambda a, b: False):
            self.assertFalse(lch.launch(exe))
        self.assertEqual(self.opened, [exe])

    def test_a_cancelled_prompt_for_a_name_is_not_retried_by_path(self):
        self.raises["tool"] = win_error(lch.ERROR_CANCELLED)
        self.which["tool"] = "C:\\Tools\\tool.exe"
        self.assertFalse(lch.launch("tool"))
        self.assertEqual(self.opened, ["tool"])

    def test_a_name_the_shell_found_but_refused_is_not_retried_by_path(self):
        # The shell resolved "tool" to the PATH exe and that exe was refused:
        # opening it again by its full path would only be refused (and
        # possibly prompt or toast) a second time.
        for code in (5,      # ERROR_ACCESS_DENIED
                     1157,   # ERROR_DLL_NOT_FOUND
                     1260,   # ERROR_ACCESS_DISABLED_BY_POLICY (SRP / AppLocker)
                     4551):  # Application Control (Smart App Control) block
            with self.subTest(code=code):
                self.opened.clear()
                self.raises["tool"] = win_error(code)
                self.which["tool"] = "C:\\Tools\\tool.exe"
                self.assertFalse(lch.launch("tool"))
                self.assertEqual(self.opened, ["tool"])

    def test_a_path_the_shell_could_not_open_is_not_opened_as_itself(self):
        exe = "C:\\Apps\\broken.exe"
        self.raises[exe] = win_error(2)    # e.g. its handler is gone
        self.which[exe] = exe.lower()     # same file, different case
        self.assertFalse(lch.launch(exe))
        self.assertEqual(self.opened, [exe])

    def test_a_name_the_shell_missed_is_found_on_path(self):
        for code in (2, 3, 1155):  # file / path not found, no association
            with self.subTest(code=code):
                self.opened.clear()
                self.raises["mytool"] = win_error(code)
                self.which["mytool"] = "C:\\Tools\\mytool.exe"
                self.assertTrue(lch.launch("mytool"))
                self.assertEqual(self.opened, ["mytool", "C:\\Tools\\mytool.exe"])

    def test_not_found_anywhere(self):
        self.raises["nope"] = win_error(2)
        self.assertFalse(lch.launch("nope"))
        self.assertEqual(self.opened, ["nope"])


class GatedLaunch:
    """Fake launch_win.launch: blocks until released, like ShellExecute
    waiting on a security prompt at the PC. Targets in `quick` return at once;
    `results` overrides `result` for one target."""

    def __init__(self):
        self.calls = []
        self.gate = threading.Event()
        self.result = True
        self.results = {}
        self.quick = set()

    def __call__(self, target):
        self.calls.append(target)
        if target not in self.quick:
            self.gate.wait(5)
        result = self.results.get(target, self.result)
        if isinstance(result, Exception):
            raise result
        return result


class StartTest(unittest.TestCase):
    """start(): launch() on its own thread."""

    def setUp(self):
        fence_off_the_shell(self)
        self.fake = GatedLaunch()
        p = mock.patch.object(lch, "launch", self.fake)
        p.start()
        self.addCleanup(p.stop)
        drain(self)
        self.addCleanup(self.fake.gate.set)
        self.done = []
        self.now = 1000.0
        p = mock.patch.object(lch, "_clock", lambda: self.now)
        p.start()
        self.addCleanup(p.stop)

    def on_done(self, target, ok):
        self.done.append((target, ok))

    def test_returns_at_once_and_reports_when_done(self):
        t0 = time.monotonic()
        self.assertEqual(lch.start(' "C:\\A\\a.exe" ', self.on_done), "started")
        self.assertLess(time.monotonic() - t0, 0.5)
        self.assertTrue(wait_for(lambda: self.fake.calls == ["C:\\A\\a.exe"]))
        self.assertEqual(self.done, [])
        self.fake.gate.set()
        self.assertTrue(wait_for(lambda: self.done == [("C:\\A\\a.exe", True)]))
        self.assertTrue(wait_for(lambda: not lch._pending))

    def test_a_target_still_starting_is_not_started_again(self):
        self.assertEqual(lch.start("C:\\A\\a.exe", self.on_done), "started")
        self.assertEqual(lch.start("c:\\a\\A.EXE", self.on_done), "already")
        self.assertTrue(wait_for(lambda: len(self.fake.calls) == 1))
        self.fake.gate.set()
        self.assertTrue(wait_for(lambda: len(self.done) == 1))
        self.assertTrue(wait_for(lambda: not lch._pending))
        # Once it has returned, the same target can start again.
        self.assertEqual(lch.start("C:\\A\\a.exe", self.on_done), "started")
        self.assertTrue(wait_for(lambda: len(self.done) == 2))

    def test_at_most_max_pending_at_once(self):
        targets = [f"app{i}" for i in range(lch.MAX_PENDING)]
        for t in targets:
            self.assertEqual(lch.start(t, self.on_done), "started")
        self.assertEqual(lch.start("one-more", self.on_done), "busy")
        self.assertTrue(wait_for(lambda: len(self.fake.calls) == lch.MAX_PENDING))
        self.assertNotIn("one-more", self.fake.calls)
        self.fake.gate.set()
        self.assertTrue(wait_for(lambda: len(self.done) == lch.MAX_PENDING))
        self.assertTrue(wait_for(lambda: not lch._pending))
        self.assertEqual(lch.start("one-more", self.on_done), "started")
        self.assertTrue(wait_for(lambda: ("one-more", True) in self.done))

    def test_a_start_stuck_at_the_pc_stops_counting_toward_the_cap(self):
        # MAX_PENDING starts wait on prompts nobody answers.
        for i in range(lch.MAX_PENDING):
            self.assertEqual(lch.start(f"app{i}", self.on_done), "started")
        self.assertEqual(lch.start("netflix:", self.on_done), "busy")
        self.now += lch.PENDING_COUNTS_FOR + 1
        # They no longer refuse every other launch...
        self.assertEqual(lch.start("netflix:", self.on_done), "started")
        # ...but tapping one of them again still doesn't stack a second prompt.
        self.assertEqual(lch.start("app0", self.on_done), "already")
        self.assertTrue(wait_for(lambda: "netflix:" in self.fake.calls))

    def test_urls_that_differ_only_in_case_are_different_targets(self):
        for a, b in (("https://youtu.be/AbCd", "https://youtu.be/abcd"),
                     ("spotify:track:AbCd", "spotify:track:abcd")):
            with self.subTest(a=a):
                self.assertEqual(lch.start(a, self.on_done), "started")
                self.assertEqual(lch.start(b, self.on_done), "started")
                self.assertEqual(lch.start(a, self.on_done), "already")
        self.assertTrue(wait_for(lambda: len(self.fake.calls) == 4))

    def test_empty_starts_nothing(self):
        self.assertEqual(lch.start('  "" ', self.on_done), "empty")
        self.assertEqual(self.fake.calls, [])

    def test_a_launch_that_raises_reports_failure_and_clears(self):
        self.fake.result = RuntimeError("bug")
        self.fake.gate.set()
        self.assertEqual(lch.start("x", self.on_done), "started")
        self.assertTrue(wait_for(lambda: self.done == [("x", False)]))
        self.assertTrue(wait_for(lambda: not lch._pending))

    def test_a_done_callback_that_raises_is_contained(self):
        self.fake.gate.set()

        def bad(target, ok):
            raise RuntimeError("bug")
        self.assertEqual(lch.start("x", bad), "started")
        self.assertTrue(wait_for(lambda: self.fake.calls == ["x"]))
        self.assertTrue(wait_for(lambda: not lch._pending))

    def test_no_thread_starts_nothing_and_leaves_no_trace(self):
        with mock.patch.object(lch.threading.Thread, "start",
                               side_effect=RuntimeError("can't start new thread")):
            self.assertEqual(lch.start("x", self.on_done), "busy")
        self.assertFalse(lch._pending)


class ServerLaunchTest(unittest.TestCase):
    """The server's read loop goes on while a quick-launch waits on the PC."""

    PIN = "1357"

    def setUp(self):
        fence_off_the_shell(self)
        self.fake = GatedLaunch()
        self.logged = []
        self.moves = []
        self.typed = []                 # key / text frames, in the order run
        for target, name, fake in (
                (lch, "launch", self.fake),
                (srv, "log", lambda *a: self.logged.append(" ".join(map(str, a)))),
                (srv, "get_lan_ips", lambda: ["127.0.0.1"]),
                (srv.netinfo, "get_primary_mac", lambda *a: ""),
                (srv.netinfo, "mac_for_ip", lambda *a: ""),
                (srv.inp, "move", lambda *a, **k: self.moves.append(a)),
                (srv.inp, "key", lambda k, m=(): self.typed.append(("key", k))),
                (srv.inp, "type_text", lambda s: self.typed.append(("text", s))),
                # Short, as most launches here stay stuck; tests that need the
                # hold itself set their own.
                (srv, "LAUNCH_HOLD", 0.3),
        ):
            p = mock.patch.object(target, name, fake)
            p.start()
            self.addCleanup(p.stop)
        drain(self)
        self.addCleanup(self.fake.gate.set)
        self.server = srv.build_server(port=0, host="127.0.0.1", pin=self.PIN)
        threading.Thread(target=self.server.serve_forever,
                         kwargs={"poll_interval": 0.05}, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.port = self.server.server_address[1]

    def connect(self):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=3)
        f = s.makefile("rb")
        self.addCleanup(s.close)
        self.addCleanup(f.close)
        return s, f

    def app(self):
        """An authenticated app connection: (send(**frame), its reader)."""
        s, f = self.connect()

        def send(**obj):
            s.sendall((json.dumps(obj) + "\n").encode("utf-8"))
        send(t="hello", pin=self.PIN, name="test")
        self.welcome = json.loads(f.readline())
        self.assertTrue(self.welcome["ok"])
        return send, f

    def browser(self):
        """An authenticated browser WebSocket: (send(frame), read())."""
        s, f = self.connect()
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        s.sendall(("GET /ws HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                   "Upgrade: websocket\r\nConnection: Upgrade\r\n"
                   f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n")
                  .encode("latin-1"))
        self.assertIn(b" 101 ", f.readline())
        while f.readline() not in (b"\r\n", b""):
            pass
        s.sendall(ws_frame({"t": "hello", "pin": self.PIN}))
        self.welcome = ws_read(f)
        self.assertTrue(self.welcome["ok"])
        return (lambda obj: s.sendall(ws_frame(obj))), (lambda: ws_read(f))

    @staticmethod
    def recv(f):
        return json.loads(f.readline())

    @staticmethod
    def launched(rid, state):
        return {"t": "launched", "id": rid, "state": state}

    def logged_line(self, text):
        return any(line.strip() == text for line in self.logged)

    def test_frames_after_a_launch_wait_until_it_has_returned(self):
        # As when ShellExecute ran inline: a macro's [launch, text, key] types
        # into what it opened, and two launches open in the order sent.
        p = mock.patch.object(srv, "LAUNCH_HOLD", 5.0)
        p.start()
        self.addCleanup(p.stop)
        send, f = self.app()
        send(t="launch", target="C:\\Tools\\a.exe")
        send(t="text", s="hello")
        send(t="key", k="enter")
        send(t="launch", target="C:\\Tools\\b.exe")
        self.assertTrue(wait_for(lambda: self.fake.calls == ["C:\\Tools\\a.exe"]))
        time.sleep(0.3)                  # a.exe's ShellExecute is still running
        self.assertEqual(self.typed, [])
        self.assertEqual(self.fake.calls, ["C:\\Tools\\a.exe"])
        self.fake.gate.set()             # ...and now it has returned
        self.assertTrue(wait_for(
            lambda: self.typed == [("text", "hello"), ("key", "enter")]))
        self.assertTrue(wait_for(
            lambda: self.fake.calls == ["C:\\Tools\\a.exe", "C:\\Tools\\b.exe"]))
        self.assertTrue(wait_for(lambda: self.logged_line("launch: C:\\Tools\\a.exe")))

    def test_a_repeat_sent_right_after_runs_once_the_first_has_returned(self):
        # A double tap, or a macro's [launch notepad, launch notepad]: the
        # second is not dropped as "already" just because it came quickly.
        p = mock.patch.object(srv, "LAUNCH_HOLD", 5.0)
        p.start()
        self.addCleanup(p.stop)
        send, f = self.app()
        send(t="launch", target="notepad")
        send(t="launch", target="notepad")
        self.assertTrue(wait_for(lambda: self.fake.calls == ["notepad"]))
        self.fake.gate.set()
        self.assertTrue(wait_for(lambda: self.fake.calls == ["notepad", "notepad"]))
        self.assertFalse(any("still starting" in line for line in self.logged))

    def test_a_launch_stuck_at_the_pc_holds_the_connection_only_briefly(self):
        p = mock.patch.object(srv, "LAUNCH_HOLD", 1.5)
        p.start()
        self.addCleanup(p.stop)
        send, f = self.app()
        t0 = time.monotonic()
        send(t="launch", target="C:\\Downloads\\tool.exe")   # stuck on a prompt
        send(t="ping")
        self.assertEqual(json.loads(f.readline()), {"t": "pong"})
        self.assertLess(time.monotonic() - t0, 1.5 + 1.0)
        # While it waits, a further launch doesn't hold again: holds must not
        # add up to the ~9 s of silence after which the phone drops the link.
        t0 = time.monotonic()
        send(t="launch", target="C:\\Tools\\other.exe")
        send(t="ping")
        self.assertEqual(json.loads(f.readline()), {"t": "pong"})
        self.assertLess(time.monotonic() - t0, 0.75)
        self.assertTrue(wait_for(lambda: "C:\\Tools\\other.exe" in self.fake.calls))

    def test_a_launch_past_the_cap_is_skipped(self):
        for i in range(lch.MAX_PENDING):     # stuck, from other connections
            self.assertEqual(lch.start(f"C:\\Stuck\\app{i}.exe"), "started")
        send, f = self.app()
        send(t="launch", target="https://example.com/")
        send(t="ping")
        self.assertEqual(json.loads(f.readline()), {"t": "pong"})
        self.assertTrue(self.logged_line(
            "launch skipped (too many still starting): https://example.com/"))
        self.assertTrue(wait_for(lambda: len(self.fake.calls) == lch.MAX_PENDING))
        self.assertNotIn("https://example.com/", self.fake.calls)

    def test_app_connection_keeps_reading_while_a_launch_waits(self):
        send, f = self.app()
        send(t="launch", target="C:\\Downloads\\tool.exe")
        self.assertTrue(wait_for(lambda: self.fake.calls == ["C:\\Downloads\\tool.exe"]))
        # The launch is stuck on a prompt; after a short hold, input and pings
        # go through.
        t0 = time.monotonic()
        send(t="m", x=5, y=-3)
        send(t="ping")
        self.assertEqual(json.loads(f.readline()), {"t": "pong"})
        self.assertLess(time.monotonic() - t0, 1.0)
        self.assertTrue(wait_for(lambda: self.moves == [(5, -3)]))
        # A second tap while it waits doesn't stack a second prompt.
        send(t="launch", target="C:\\Downloads\\tool.exe")
        send(t="ping")
        self.assertEqual(json.loads(f.readline()), {"t": "pong"})
        self.assertEqual(len(self.fake.calls), 1)
        self.assertTrue(any("still starting" in line for line in self.logged))
        self.fake.result = False
        self.fake.gate.set()
        self.assertTrue(wait_for(lambda: any(
            "launch failed" in line and "tool.exe" in line for line in self.logged)))

    def test_browser_keeps_reading_while_a_launch_waits(self):
        s, f = self.connect()
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        s.sendall(("GET /ws HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                   "Upgrade: websocket\r\nConnection: Upgrade\r\n"
                   f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n")
                  .encode("latin-1"))
        self.assertIn(b" 101 ", f.readline())
        while f.readline() not in (b"\r\n", b""):
            pass
        s.sendall(ws_frame({"t": "hello", "pin": self.PIN}))
        self.assertTrue(ws_read(f)["ok"])
        s.sendall(ws_frame({"t": "launch", "target": "https://example.com/"}))
        self.assertTrue(wait_for(lambda: self.fake.calls == ["https://example.com/"]))
        t0 = time.monotonic()
        s.sendall(ws_frame({"t": "ping"}))
        self.assertEqual(ws_read(f), {"t": "pong"})
        self.assertLess(time.monotonic() - t0, 1.0)
        self.fake.gate.set()
        self.assertTrue(wait_for(lambda: any(
            line.strip() == "launch: https://example.com/" for line in self.logged)))

    # ---- "launched" replies (caps.launch) ----

    def test_both_welcomes_advertise_launch_replies_and_jawnplay(self):
        self.app()
        self.assertEqual(self.welcome["caps"].get("launch"), 1)
        self.assertEqual(self.welcome["caps"].get("jp"), 1)
        self.browser()
        self.assertEqual(self.welcome["caps"].get("launch"), 1)
        self.assertEqual(self.welcome["caps"].get("jp"), 1)

    def test_a_launch_with_an_id_is_answered_with_that_id_as_sent(self):
        self.fake.gate.set()
        send, f = self.app()
        send(t="launch", target="notepad", id=7)
        self.assertEqual(self.recv(f), self.launched(7, "ok"))
        send(t="launch", target="C:\\Tools\\a.exe", id="tap-8")
        self.assertEqual(self.recv(f), self.launched("tap-8", "ok"))
        send(t="ping")                   # one answer each, nothing more
        self.assertEqual(self.recv(f), {"t": "pong"})
        self.assertEqual(self.fake.calls, ["notepad", "C:\\Tools\\a.exe"])

    def test_a_launch_without_an_id_is_not_answered(self):
        # Apps from before "launched" replies see exactly the old traffic.
        self.fake.gate.set()
        self.fake.results["C:\\Nope\\nope.exe"] = False
        send, f = self.app()
        send(t="launch", target="notepad")
        send(t="launch", target="C:\\Nope\\nope.exe")
        send(t="launch", target="  ")
        send(t="launch", target="notepad", id=None)
        self.assertTrue(wait_for(lambda: self.fake.calls == [
            "notepad", "C:\\Nope\\nope.exe", "notepad"]))
        self.assertTrue(wait_for(lambda: [
            line.strip() for line in self.logged if "launch" in line] == [
            "launch: notepad",
            "launch failed (not found or cancelled?): C:\\Nope\\nope.exe",
            "launch: notepad"]))
        # The first answer on the line is the one for the first launch that
        # asked for one.
        send(t="launch", target="notepad", id=5)
        self.assertEqual(self.recv(f), self.launched(5, "ok"))
        send(t="ping")
        self.assertEqual(self.recv(f), {"t": "pong"})

    def test_a_launch_that_fails_is_answered_failed(self):
        self.fake.gate.set()
        self.fake.results["C:\\Nope\\nope.exe"] = False
        self.fake.results["C:\\Bug\\bug.exe"] = RuntimeError("bug")
        send, f = self.app()
        send(t="launch", target="C:\\Nope\\nope.exe", id=1)
        self.assertEqual(self.recv(f), self.launched(1, "failed"))
        send(t="launch", target="C:\\Bug\\bug.exe", id=2)
        self.assertEqual(self.recv(f), self.launched(2, "failed"))
        send(t="launch", target=' "" ', id=3)        # nothing to open
        self.assertEqual(self.recv(f), self.launched(3, "failed"))
        self.assertEqual(self.fake.calls, ["C:\\Nope\\nope.exe", "C:\\Bug\\bug.exe"])

    def test_a_launch_past_the_cap_is_answered_busy(self):
        for i in range(lch.MAX_PENDING):     # stuck, from other connections
            self.assertEqual(lch.start(f"C:\\Stuck\\app{i}.exe"), "started")
        send, f = self.app()
        send(t="launch", target="https://example.com/", id=5)
        self.assertEqual(self.recv(f), self.launched(5, "busy"))
        send(t="ping")
        self.assertEqual(self.recv(f), {"t": "pong"})
        self.assertTrue(wait_for(lambda: len(self.fake.calls) == lch.MAX_PENDING))
        self.assertNotIn("https://example.com/", self.fake.calls)

    def test_a_launch_held_past_the_hold_is_answered_waiting_then_its_final(self):
        send, f = self.app()
        t0 = time.monotonic()
        send(t="launch", target="C:\\Downloads\\tool.exe", id=3)   # stuck on a prompt
        self.assertEqual(self.recv(f), self.launched(3, "waiting"))
        self.assertGreaterEqual(time.monotonic() - t0, srv.LAUNCH_HOLD - 0.05)
        send(t="m", x=1, y=1)            # the link goes on meanwhile
        send(t="ping")
        self.assertEqual(self.recv(f), {"t": "pong"})
        self.fake.gate.set()             # someone answered the prompt at the PC
        self.assertEqual(self.recv(f), self.launched(3, "ok"))
        send(t="ping")                   # one "waiting", one final
        self.assertEqual(self.recv(f), {"t": "pong"})

    def test_a_target_still_starting_is_answered_already(self):
        send, f = self.app()
        send(t="launch", target="C:\\Downloads\\tool.exe", id=1)   # stuck on a prompt
        self.assertEqual(self.recv(f), self.launched(1, "waiting"))
        send(t="launch", target="c:\\downloads\\TOOL.exe", id=2)   # tapped again
        self.assertEqual(self.recv(f), self.launched(2, "already"))
        self.fake.result = False         # the prompt was cancelled at the PC
        self.fake.gate.set()
        self.assertEqual(self.recv(f), self.launched(1, "failed"))
        send(t="ping")
        self.assertEqual(self.recv(f), {"t": "pong"})
        self.assertEqual(len(self.fake.calls), 1)

    def test_a_launch_that_is_not_held_is_still_answered_waiting(self):
        # While tool.exe waits on a prompt, later launches don't hold the
        # connection; one that waits too is still reported after LAUNCH_HOLD.
        self.fake.quick.add("notepad")
        send, f = self.app()
        send(t="launch", target="C:\\Downloads\\tool.exe", id=1)
        self.assertEqual(self.recv(f), self.launched(1, "waiting"))
        send(t="launch", target="notepad", id=2)                # opens at once
        self.assertEqual(self.recv(f), self.launched(2, "ok"))
        send(t="launch", target="C:\\Downloads\\other.exe", id=3)  # waits too
        send(t="ping")
        self.assertEqual(self.recv(f), {"t": "pong"})            # not held
        self.assertEqual(self.recv(f), self.launched(3, "waiting"))
        time.sleep(srv.LAUNCH_HOLD + 0.2)   # notepad, already open, never "waits"
        self.fake.gate.set()
        self.assertCountEqual([self.recv(f), self.recv(f)],
                              [self.launched(1, "ok"), self.launched(3, "ok")])
        send(t="ping")
        self.assertEqual(self.recv(f), {"t": "pong"})

    def test_waiting_never_follows_the_final_at_the_end_of_the_hold(self):
        # Force the race at the 2 s boundary: the hold has run out and is
        # about to say "waiting" just as the launch returns and answers.
        real_final = srv._LaunchReplies.final
        real_waiting = srv._LaunchReplies.waiting
        answered = threading.Event()
        raced = []

        def final(replies, state):
            real_final(replies, state)
            answered.set()

        def waiting(replies):
            raced.append(True)
            self.fake.gate.set()         # the launch returns right now...
            answered.wait(3)             # ...and its final gets out first
            real_waiting(replies)
        for name, fake in (("final", final), ("waiting", waiting)):
            p = mock.patch.object(srv._LaunchReplies, name, fake)
            p.start()
            self.addCleanup(p.stop)
        send, f = self.app()
        send(t="launch", target="C:\\Downloads\\tool.exe", id=4)
        self.assertEqual(self.recv(f), self.launched(4, "ok"))
        send(t="ping")
        self.assertEqual(self.recv(f), {"t": "pong"})
        self.assertEqual(raced, [True])

    def test_a_log_line_that_cannot_be_written_does_not_cost_the_answer(self):
        # Output redirected to a file whose code page can't spell the target
        # (py server.py > server.log): the log line is lost, never the answer.
        def log(*a):
            line = " ".join(map(str, a))
            if line.strip().startswith("launch"):
                raise UnicodeEncodeError("charmap", line, 0, 1, "can't encode")
            self.logged.append(line)
        p = mock.patch.object(srv, "log", log)
        p.start()
        self.addCleanup(p.stop)
        opens = "C:\\Videos\\\u6771\u4eac.mp4"
        missing = "C:\\Videos\\\u4eac\u90fd.mp4"
        stuck = "C:\\Downloads\\\u30c4\u30fc\u30eb.exe"
        self.fake.quick.update((opens, missing))
        self.fake.results[missing] = False
        send, f = self.app()
        send(t="launch", target=opens, id=1)
        self.assertEqual(self.recv(f), self.launched(1, "ok"))
        send(t="launch", target=missing, id=2)
        self.assertEqual(self.recv(f), self.launched(2, "failed"))
        send(t="launch", target=stuck, id=3)            # waits on a prompt
        self.assertEqual(self.recv(f), self.launched(3, "waiting"))
        send(t="launch", target=stuck, id=4)            # tapped again
        self.assertEqual(self.recv(f), self.launched(4, "already"))
        for i in range(lch.MAX_PENDING - 1):            # stuck elsewhere
            self.assertEqual(lch.start(f"C:\\Stuck\\app{i}.exe"), "started")
        send(t="launch", target=opens, id=5)
        self.assertEqual(self.recv(f), self.launched(5, "busy"))
        self.fake.gate.set()
        self.assertEqual(self.recv(f), self.launched(3, "ok"))
        send(t="ping")
        self.assertEqual(self.recv(f), {"t": "pong"})

    def test_browser_launches_are_answered_over_the_websocket(self):
        send, read = self.browser()
        send({"t": "launch", "target": "https://example.com/", "id": 1})
        self.assertEqual(read(), self.launched(1, "waiting"))
        send({"t": "launch", "target": "https://example.com/", "id": "b2"})
        self.assertEqual(read(), self.launched("b2", "already"))
        self.fake.gate.set()
        self.assertEqual(read(), self.launched(1, "ok"))   # from the launch thread
        send({"t": "launch", "target": "notepad"})         # no id: no answer
        send({"t": "launch", "target": "notepad", "id": 3})
        self.assertEqual(read(), self.launched(3, "ok"))
        send({"t": "ping"})
        self.assertEqual(read(), {"t": "pong"})


class LaunchRepliesTest(unittest.TestCase):
    """server._LaunchReplies: one final, at most one "waiting", before it."""

    def setUp(self):
        self.sent = []
        self.r = srv._LaunchReplies(self.sent.append, 9)

    def states(self):
        return [m["state"] for m in self.sent]

    def test_one_final_only(self):
        self.r.final("ok")
        self.r.final("failed")
        self.r.waiting()
        self.assertEqual(self.sent, [{"t": "launched", "id": 9, "state": "ok"}])

    def test_one_waiting_before_the_final(self):
        self.r.waiting()
        self.r.waiting()
        self.r.final("failed")
        self.assertEqual(self.states(), ["waiting", "failed"])

    def test_a_waiting_that_won_the_race_is_out_before_the_final(self):
        # The launch returns while "waiting" is still being written (a slow
        # socket): its final waits for that write, never overtakes it.
        written = []
        in_write = threading.Event()
        let_go = threading.Event()

        def reply(m):
            if m["state"] == "waiting":
                in_write.set()
                let_go.wait(3)
            written.append(m["state"])
        r = srv._LaunchReplies(reply, 9)
        hold = threading.Thread(target=r.waiting, daemon=True)
        hold.start()
        self.assertTrue(in_write.wait(3))
        launch = threading.Thread(target=r.final, args=("ok",), daemon=True)
        launch.start()
        launch.join(0.2)
        self.assertTrue(launch.is_alive(), "the final didn't wait for 'waiting'")
        self.assertEqual(written, [])
        let_go.set()
        hold.join(3)
        launch.join(3)
        self.assertEqual(written, ["waiting", "ok"])

    def test_a_timed_waiting_comes_unless_the_final_beat_it(self):
        self.r.waiting_after(0.05)
        self.assertTrue(wait_for(lambda: self.states() == ["waiting"]))
        self.r.final("ok")
        self.assertEqual(self.states(), ["waiting", "ok"])
        sent, r = [], srv._LaunchReplies(lambda m: sent.append(m["state"]), 1)
        r.waiting_after(0.05)
        r.final("ok")
        time.sleep(0.2)
        self.assertEqual(sent, ["ok"])
        r.waiting_after(0.01)            # armed after the final: never fires
        time.sleep(0.1)
        self.assertEqual(sent, ["ok"])


class LogTest(unittest.TestCase):
    """server.log() never raises, whatever the output can't take."""

    def test_unencodable_and_broken_output_is_dropped(self):
        import io
        cp1252 = io.TextIOWrapper(io.BytesIO(), encoding="cp1252", errors="strict")
        with mock.patch("sys.stdout", cp1252):
            srv.log("    hello from Sam’s 📱")         # not in cp1252
        closed = io.StringIO()
        closed.close()
        with mock.patch("sys.stdout", closed):
            srv.log("    launch: notepad")             # ValueError: closed file
        with mock.patch("sys.stdout", None):
            srv.log("    windowed build: no stdout")   # print() is a no-op
        ok = io.StringIO()
        with mock.patch("sys.stdout", ok):
            srv.log("    still logs", 1)
        self.assertEqual(ok.getvalue(), "    still logs 1\n")


if __name__ == "__main__":
    unittest.main()
