"""
Tests for the JawnPlay bridge (jawnplay_bridge.py) and its jp plumbing in
server.py and web_remote.py.

  py -m unittest -v test_jawnplay_bridge

Every OS lookup the bridge makes (jp.OS_HOOKS) is patched: the dev PC may
really run JawnPlay, so an unpatched pipe listing would report "old" and an
unpatched launch could start it. So is every window call `present` makes
(winfocus.OS_HOOKS, faked by test_winfocus.FakeDesktop): no test raises a real
window or injects input. JawnPlay itself is a fake listener on 127.0.0.1:0,
LOCALAPPDATA is a temp dir, and the server binds 127.0.0.1:0.
"""
import base64
import hashlib
import html.parser
import io
import json
import os
import re
import shutil
import socket
import struct
import subprocess
import tempfile
import threading
import time
import unittest
from unittest import mock

import jawnplay_bridge as jp
import server as srv
import web_remote
import winfocus
from test_winfocus import FakeDesktop

REAL_SHELL_OPEN = jp.shell_open     # before any test patches it


def wait_for(cond, timeout=3.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if cond():
            return True
        time.sleep(0.01)
    return cond()


def free_port():
    """A loopback port nothing listens on (bound, then released)."""
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class FakeJawnPlay:
    """Stand-in for JawnPlay's API: one JSON line in, one reply line out, then
    close. `reply(req)` returns a dict, raw bytes, or None to hang up without
    answering. Requests are recorded as parsed."""

    def __init__(self, reply=None, delay=0.0):
        self.requests = []
        self.reply = reply or (lambda req: {"ok": True, "state": {"st": "idle"}})
        self.delay = delay
        self._stop = threading.Event()
        self._sock = socket.socket()
        self._sock.bind(("127.0.0.1", 0))
        self._sock.listen(16)
        self._sock.settimeout(0.1)
        self.port = self._sock.getsockname()[1]
        threading.Thread(target=self._serve, daemon=True).start()

    def close(self):
        self._stop.set()
        self._sock.close()

    def _serve(self):
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            threading.Thread(target=self._one, args=(conn,), daemon=True).start()

    def _one(self, conn):
        with conn:
            try:
                conn.settimeout(10)
                buf = b""
                while b"\n" not in buf:
                    chunk = conn.recv(65536)
                    if not chunk:
                        return
                    buf += chunk
                self.requests.append(json.loads(buf.split(b"\n", 1)[0]))
                if self.delay:
                    time.sleep(self.delay)
                out = self.reply(self.requests[-1])
                if out is None:
                    return
                if not isinstance(out, bytes):
                    out = (json.dumps(out) + "\n").encode("utf-8")
                conn.sendall(out)
            except (OSError, ValueError):
                pass


class FakeClock:
    def __init__(self):
        self.t = 1000.0

    def __call__(self):
        return self.t


class GatedCall:
    """Fake jp.call() for JpWorker: records (frame, bulk); the first call
    blocks until `gate` is set, so tests can pile frames up behind it."""

    def __init__(self, block_first=True):
        self.calls = []
        self.entered = threading.Event()
        self.gate = threading.Event()
        if not block_first:
            self.gate.set()

    def __call__(self, frame, bulk=False):
        self.calls.append((frame, bulk))
        if len(self.calls) == 1:
            self.entered.set()
            self.gate.wait(5)
        return {"ok": True}

    def ids(self):
        return [f.get("id") for f, _ in self.calls]


class BridgeCase(unittest.TestCase):
    """Temp LOCALAPPDATA, every OS hook faked, and a JawnPlay.exe on disk."""

    PID = 4242

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="jr-jp-test-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.exe = self.make_exe("JawnPlay")
        self.alive = {}         # pid -> image path of a "running" process
        self.started = {}       # pid -> time.time() it started (default: long ago)
        self.exiting = set()    # pids killed but not yet torn down
        self.pipes = []         # the named-pipe namespace
        self.registry = []      # uninstall-key InstallLocations
        self.admin = False
        self.opened = []        # (how, exe) for every launch

        def opener(how):
            return lambda exe: self.opened.append((how, exe)) or True
        fakes = {
            "local_appdata": lambda: self.tmp,
            "list_pipes": lambda: list(self.pipes),
            "uninstall_locations": lambda: list(self.registry),
            "pid_alive": lambda pid: pid in self.alive,
            "process_exists": lambda pid: pid in self.alive or pid in self.exiting,
            "process_image": lambda pid: self.alive.get(pid),
            "jawnplay_processes": lambda: [
                (pid, image, self.started.get(pid, 0.0))
                for pid, image in self.alive.items()
                if os.path.basename(image).lower() == jp.EXE_NAME.lower()],
            "is_admin": lambda: self.admin,
            "open_unelevated": opener("explorer"),
            "shell_open": opener("shell"),
        }
        # A hook added to the bridge without a fake here would touch the real PC.
        self.assertEqual(set(fakes), set(jp.OS_HOOKS))
        for name, fake in fakes.items():
            self._patch(jp, name, fake)
        # The desktop `present` would act on: no windows unless a test adds one.
        self.desk = FakeDesktop()
        fakes = self.desk.hooks()
        self.assertEqual(set(fakes), set(winfocus.OS_HOOKS))
        for name, fake in fakes.items():
            self._patch(winfocus, name, fake)
        p = mock.patch.dict(os.environ, {"LOCALAPPDATA": self.tmp})
        p.start()
        self.addCleanup(p.stop)

    def _patch(self, target, name, fake):
        p = mock.patch.object(target, name, fake)
        p.start()
        self.addCleanup(p.stop)

    def make_exe(self, folder, name=jp.EXE_NAME):
        d = os.path.join(self.tmp, folder)
        os.makedirs(d, exist_ok=True)
        path = os.path.join(d, name)
        with open(path, "wb"):
            pass
        return path

    def write_sidecar(self, **fields):
        sc = {"api": 1, "state": "ready", "phase": "", "port": 0, "token": "tok-1",
              "pid": self.PID, "image": self.exe, "exe": self.exe, "ver": "0.6.0",
              "updated": time.time()}
        sc.update(fields)
        d = os.path.join(self.tmp, "jawnplay", "jawnplay")
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "remote.json"), "w", encoding="utf-8") as f:
            json.dump(sc, f)
        return sc

    def run_jawnplay(self, **kw):
        """A live fake JawnPlay plus a ready sidecar pointing at it."""
        fake = FakeJawnPlay(**kw)
        self.addCleanup(fake.close)
        self.alive[self.PID] = self.exe
        self.write_sidecar(port=fake.port)
        return fake


# --------------------------------------------------------------------------- #
#  call(): forwarding and status synthesis
# --------------------------------------------------------------------------- #
class ForwardTest(BridgeCase):
    def test_forwards_with_token_and_exp_without_routing_keys(self):
        fake = self.run_jawnplay()
        before = time.time()
        reply = jp.call({"t": "jp", "id": 9, "lane": "control", "cmd": "seek_to",
                         "ms": 754000, "token": "from-phone", "exp": 1})
        after = time.time()
        self.assertEqual(reply, {"ok": True, "state": {"st": "idle"}})
        self.assertEqual(len(fake.requests), 1)
        req = dict(fake.requests[0])
        exp = req.pop("exp")
        self.assertEqual(req, {"cmd": "seek_to", "ms": 754000, "token": "tok-1"})
        self.assertGreaterEqual(exp, before + jp.CONTROL_TTL)
        self.assertLessEqual(exp, after + jp.CONTROL_TTL)

    def test_bulk_requests_get_the_longer_expiry(self):
        fake = self.run_jawnplay()
        before = time.time()
        jp.call({"cmd": "poster", "k": "c_1"}, bulk=True)
        self.assertGreaterEqual(fake.requests[0]["exp"], before + jp.BULK_TTL)

    def test_api_errors_pass_through(self):
        fake = self.run_jawnplay()
        fake.reply = lambda req: {"ok": False, "err": "dialog", "msg": "Add torrent"}
        self.assertEqual(jp.call({"cmd": "next"}),
                         {"ok": False, "err": "dialog", "msg": "Add torrent"})

    def test_envelope_routing_keys_win_over_reply_fields(self):
        reply = {"ok": True, "t": "evil", "cmd": "evil", "id": 99, "state": {}}
        self.assertEqual(jp.envelope({"t": "jp", "cmd": "state", "id": 7}, reply),
                         {"ok": True, "t": "jp", "cmd": "state", "id": 7, "state": {}})
        # No id from the phone: JawnPlay's can't sneak one in either.
        self.assertNotIn("id", jp.envelope({"t": "jp", "cmd": "state"}, reply))

    def test_dead_pid_is_not_running_without_connecting(self):
        # A refused loopback connect stalls ~2 s on Windows; the pid check
        # must answer before any connect is tried.
        self.write_sidecar(port=free_port())
        with mock.patch.object(jp, "exchange", side_effect=AssertionError("connected")):
            t0 = time.monotonic()
            reply = jp.call({"cmd": "play"})
            elapsed = time.monotonic() - t0
        self.assertEqual(reply["err"], "not_running")
        self.assertLess(elapsed, 0.5)

    def test_recycled_pid_with_another_image_is_not_running(self):
        fake = self.run_jawnplay()
        self.alive[self.PID] = os.path.join(self.tmp, "Other", "notepad.exe")
        self.assertEqual(jp.call({"cmd": "state"})["err"], "not_running")
        self.assertEqual(fake.requests, [])

    def test_image_compare_ignores_case(self):
        self.run_jawnplay()
        self.alive[self.PID] = self.exe.upper()
        self.assertEqual(jp.status(), ("ready", ""))

    def test_empty_image_skips_the_image_check(self):
        fake = self.run_jawnplay()
        self.write_sidecar(port=fake.port, image="")
        self.alive[self.PID] = os.path.join(self.tmp, "python.exe")  # e.g. a dev run
        self.assertTrue(jp.call({"cmd": "state"})["ok"])

    def test_stopped_sidecar_is_not_running_while_exe_is_kept(self):
        self.alive[self.PID] = self.exe
        self.write_sidecar(state="stopped", port=0, token="")
        self.assertEqual(jp.status()[0], "not_running")
        self.write_sidecar(state="stopped", port=0, token="", exe="")
        self.assertEqual(jp.status()[0], "not_installed")

    def test_old_needs_the_exact_pipe_name(self):
        lock = os.path.join(self.tmp, "jawnplay", "jawnplay", "jawnplay.lock")
        digest = hashlib.sha1(lock.lower().encode("utf-8")).hexdigest()[:16]
        name = "JawnPlay.Desktop-" + digest
        self.assertEqual(jp.pipe_name(), name)
        # Some other JawnPlay data dir's pipe (e.g. a sandboxed test profile).
        self.pipes = ["JawnPlay.Desktop-0123456789abcdef", "JawnPlay.Desktop-", "other"]
        self.assertEqual(jp.status()[0], "not_installed")
        self.pipes.append(name.upper())
        self.assertEqual(jp.status()[0], "old")
        # A stale sidecar from a newer build doesn't hide a running old one.
        self.write_sidecar(state="stopped", port=0, token="")
        self.assertEqual(jp.call({"cmd": "play"})["err"], "old")

    def test_a_closing_jawnplay_still_holding_its_pipe_is_not_old(self):
        # It marks the sidecar stopped first and lets go of its pipe last.
        self.alive[self.PID] = self.exe
        self.pipes = [jp.pipe_name()]
        self.write_sidecar(state="stopped", port=0, token="")
        self.assertEqual(jp.status()[0], "not_running")
        self.write_sidecar(state="stopped", port=0, token="", exe="")
        self.assertEqual(jp.status()[0], "not_installed")
        # The pid recycled by another program: the pipe is an old JawnPlay's.
        self.alive[self.PID] = os.path.join(self.tmp, "Other", "notepad.exe")
        self.assertEqual(jp.status()[0], "old")

    def test_a_jawnplay_starting_mid_check_is_not_old(self):
        # It writes its sidecar, then makes its pipe. Both landing between the
        # bridge reading the sidecar and listing the pipes must not read as old.
        self.alive[self.PID] = self.exe
        name = jp.pipe_name()

        def list_pipes():
            if not self.pipes:              # JawnPlay starts right now
                self.write_sidecar(state="starting", phase="launching", port=0, token="")
                self.pipes.append(name)
            return list(self.pipes)
        self._patch(jp, "list_pipes", list_pipes)
        self.assertEqual(jp.call({"cmd": "status"})["status"], "starting")
        self.pipes.clear()
        os.remove(jp.sidecar_path())
        self.assertEqual(jp.call({"cmd": "play"})["err"], "starting")

    def test_a_killed_jawnplay_still_being_torn_down_is_not_old(self):
        # Its exit code is set a few ms before its handles, the pipe among
        # them, close: not running, and still no connect attempt.
        self.write_sidecar(port=free_port())
        self.pipes = [jp.pipe_name()]
        self.exiting.add(self.PID)
        with mock.patch.object(jp, "exchange", side_effect=AssertionError("connected")):
            self.assertEqual(jp.call({"cmd": "state"})["err"], "not_running")
        # Gone for good, yet the pipe is there: that's an old JawnPlay's.
        self.exiting.clear()
        self.assertEqual(jp.status()[0], "old")

    def test_no_answer_from_a_jawnplay_that_stopped_meanwhile_is_not_busy(self):
        # The request reached JawnPlay as it closed: it marks the sidecar
        # stopped and never answers. The phone hears "not running".
        fake = self.run_jawnplay()

        def reply(req):
            self.write_sidecar(state="stopped", port=0, token="")
            time.sleep(jp.CONTROL_TIMEOUT + 0.5)
        fake.reply = reply
        self.assertEqual(jp.call({"cmd": "state"})["err"], "not_running")

    def test_not_installed(self):
        self.assertEqual(jp.call({"cmd": "status"}),
                         {"ok": True, "status": "not_installed",
                          "msg": jp.STATUS_TEXT["not_installed"], "ver": ""})
        self.assertEqual(jp.call({"cmd": "play"})["err"], "not_installed")

    def test_unreadable_sidecar_counts_as_missing(self):
        d = os.path.join(self.tmp, "jawnplay", "jawnplay")
        os.makedirs(d)
        with open(os.path.join(d, "remote.json"), "w", encoding="utf-8") as f:
            f.write('{"state": "ready", "port": 1')
        self.assertIsNone(jp.read_sidecar())
        self.assertEqual(jp.status()[0], "not_installed")

    def test_starting_vs_attention(self):
        self.alive[self.PID] = self.exe
        self.write_sidecar(state="starting", phase="waiting_qbit", port=0, token="")
        self.assertEqual(jp.status(), ("starting", "waiting_qbit"))
        self.assertEqual(jp.call({"cmd": "play"}),
                         {"ok": False, "err": "starting", "msg": "waiting_qbit"})
        self.write_sidecar(state="starting", phase="needs_user", port=0, token="")
        self.assertEqual(jp.status(), ("attention", "needs_user"))
        # Still "waiting" after 80 s: probably a dialog nobody can see.
        self.write_sidecar(state="starting", phase="waiting_qbit", port=0, token="",
                           updated=time.time() - (jp.STARTING_STALE + 5))
        self.assertEqual(jp.status()[0], "attention")
        del self.alive[self.PID]
        self.assertEqual(jp.status()[0], "not_running")

    def test_slow_jawnplay_is_busy_after_the_timeout(self):
        self.run_jawnplay(delay=2.5)
        t0 = time.monotonic()
        reply = jp.call({"cmd": "state"})
        elapsed = time.monotonic() - t0
        self.assertEqual(reply["err"], "busy")
        self.assertGreater(elapsed, jp.CONTROL_TIMEOUT - 0.2)
        self.assertLess(elapsed, jp.CONTROL_TIMEOUT + 0.5)

    def test_a_refused_connect_gives_up_early(self):
        # Windows retries a refused loopback connect for ~2 s, while one to a
        # listening JawnPlay (even a frozen one) completes in under 1 ms. A
        # failed connect delivered nothing, so giving up early can't double-fire.
        self.alive[self.PID] = self.exe
        self.write_sidecar(port=free_port())
        t0 = time.monotonic()
        reply = jp.call({"cmd": "state"})
        elapsed = time.monotonic() - t0
        self.assertEqual(reply["err"], "busy")      # its sidecar still says ready
        self.assertLess(elapsed, jp.CONNECT_TIMEOUT + 0.4)
        self.assertLess(elapsed, jp.CONTROL_TIMEOUT - 0.5)

    def test_killed_after_the_check_is_not_running_without_the_full_wait(self):
        # Alive when the sidecar was checked, killed before the connect.
        self.write_sidecar(port=free_port())
        self.alive[self.PID] = self.exe
        real_exchange = jp.exchange

        def exchange(*a):
            self.alive.pop(self.PID, None)
            return real_exchange(*a)
        self._patch(jp, "exchange", exchange)
        t0 = time.monotonic()
        reply = jp.call({"cmd": "pause"})
        elapsed = time.monotonic() - t0
        self.assertEqual(reply["err"], "not_running")
        self.assertLess(elapsed, jp.CONNECT_TIMEOUT + 0.4)

    def test_reply_cap(self):
        # A bulk reply is written under the connection's write lock, which the
        # read loop also takes (pong, busy...): the cap bounds that wait.
        self.assertLessEqual(jp.REPLY_MAX, 1024 * 1024)
        fake = self.run_jawnplay()
        head, tail = b'{"ok":true,"x":"', b'"}'

        def sized(n):       # a reply line of exactly n bytes, plus its newline
            return lambda req: head + b"a" * (n - len(head) - len(tail)) + tail + b"\n"
        fake.reply = sized(jp.REPLY_MAX)
        self.assertTrue(jp.call({"cmd": "poster"}, bulk=True)["ok"])
        # One byte over, even when the newline lands in the same read.
        fake.reply = sized(jp.REPLY_MAX + 1)
        self.assertEqual(jp.call({"cmd": "poster"}, bulk=True)["err"], "error")

    def test_hangup_or_garbage_is_not_running(self):
        fake = self.run_jawnplay()
        for out in (None, b"not json\n", b"[1, 2]\n"):
            fake.reply = lambda req, out=out: out
            self.assertEqual(jp.call({"cmd": "state"})["err"], "not_running", out)

    def test_auth_rereads_the_sidecar_and_retries_once(self):
        fake = self.run_jawnplay()

        def reply(req):
            if req["token"] == "tok-1":     # JawnPlay relaunched: new token
                self.write_sidecar(port=fake.port, token="tok-2")
                return {"ok": False, "err": "auth", "msg": "bad token"}
            return {"ok": True, "state": {"st": "paused"}}
        fake.reply = reply
        self.assertEqual(jp.call({"cmd": "pause"}),
                         {"ok": True, "state": {"st": "paused"}})
        self.assertEqual([r["token"] for r in fake.requests], ["tok-1", "tok-2"])

    def test_auth_twice_is_not_running(self):
        fake = self.run_jawnplay()
        fake.reply = lambda req: {"ok": False, "err": "auth"}
        self.assertEqual(jp.call({"cmd": "pause"})["err"], "not_running")
        self.assertEqual(len(fake.requests), 2)

    def test_status_is_answered_without_contacting_jawnplay(self):
        fake = self.run_jawnplay()
        self.assertEqual(jp.call({"t": "jp", "cmd": "status", "id": 1}),
                         {"ok": True, "status": "ready", "msg": "", "ver": "0.6.0"})
        self.assertEqual(fake.requests, [])

    def test_missing_cmd_is_bad_args(self):
        self.assertEqual(jp.call({"t": "jp"})["err"], "bad_args")


class ExeAndLaunchTest(BridgeCase):
    def test_exe_resolution_order(self):
        reg_exe = self.make_exe("Reg")
        prog_exe = self.make_exe(os.path.join("Programs", "JawnPlay"))
        self.registry = [os.path.dirname(reg_exe) + "\\"]   # Inno keeps the slash
        self.assertEqual(jp.resolve_exe({"exe": self.exe}), self.exe)
        self.assertEqual(os.path.normpath(jp.resolve_exe({"exe": ""})), reg_exe)
        self.registry = [os.path.join(self.tmp, "Missing")]
        self.assertEqual(jp.resolve_exe(None), prog_exe)
        os.remove(prog_exe)
        self.assertIsNone(jp.resolve_exe(None))

    def test_exe_must_be_an_absolute_existing_jawnplay_exe(self):
        evil = self.make_exe("Evil", "evil.exe")
        self.assertIsNone(jp.resolve_exe({"exe": evil}))
        self.assertIsNone(jp.resolve_exe({"exe": jp.EXE_NAME}))       # relative
        missing = os.path.join(self.tmp, "No", jp.EXE_NAME)
        self.assertIsNone(jp.resolve_exe({"exe": missing}))
        self.assertIsNone(jp.resolve_exe({"exe": 7}))
        lower = self.make_exe("Lower", "jawnplay.EXE")
        self.assertEqual(jp.resolve_exe({"exe": lower}), lower)

    def test_launch_not_elevated_uses_the_shell(self):
        self.write_sidecar(state="stopped", port=0, token="")
        self.assertEqual(jp.call({"cmd": "launch"}), {"ok": True})
        self.assertEqual(self.opened, [("shell", self.exe)])

    def test_launch_elevated_goes_through_explorer(self):
        self.admin = True
        self.write_sidecar(state="stopped", port=0, token="")
        self.assertEqual(jp.call({"cmd": "launch"}), {"ok": True})
        self.assertEqual(self.opened, [("explorer", self.exe)])

    def test_launch_not_installed(self):
        reply = jp.call({"cmd": "launch"})
        self.assertEqual((reply["ok"], reply["err"]), (False, "not_installed"))
        self.assertEqual(self.opened, [])

    def test_launch_that_fails_to_start(self):
        self.write_sidecar(state="stopped", port=0, token="")
        self._patch(jp, "shell_open", lambda exe: False)
        self.assertEqual(jp.call({"cmd": "launch"})["err"], "error")


class LaunchHandOffTest(BridgeCase):
    """Starting the exe can wait on the PC itself: ShellExecute shows Windows'
    "Open File - Security Warning" (or SmartScreen) for an exe that came from
    the internet, e.g. a portable zip extracted with Explorer, and returns only
    once someone answers it. That must never hold up the phone's lane."""

    def setUp(self):
        super().setUp()
        self.write_sidecar(state="stopped", port=0, token="")
        self._patch(jp, "LAUNCH_WAIT", 0.2)
        self.gate = threading.Event()   # set: the prompt has been answered
        self.addCleanup(lambda: wait_for(lambda: jp._starting is None))
        self.addCleanup(self.gate.set)

    def waiting_on_the_pc(self, how="shell"):
        def opener(exe):
            self.opened.append((how, exe))
            self.gate.wait(5)
            return True
        return opener

    def test_a_start_waiting_on_the_pc_doesnt_hold_up_the_lane(self):
        self._patch(jp, "shell_open", self.waiting_on_the_pc())
        sent = []
        w = jp.JpWorker(send=sent.append)       # the real call()
        self.addCleanup(w.stop)
        t0 = time.monotonic()
        w.submit({"t": "jp", "cmd": "launch", "id": 1})
        w.submit({"t": "jp", "cmd": "status", "id": 2})
        self.assertTrue(wait_for(lambda: len(sent) == 2, timeout=2))
        self.assertLess(time.monotonic() - t0, 1.0)
        self.assertEqual(sent[0], {"ok": True, "t": "jp", "cmd": "launch", "id": 1})
        self.assertEqual((sent[1]["id"], sent[1]["status"]), (2, "not_running"))
        # Tapped again while the PC still asks: no second start, no second prompt.
        self.assertEqual(jp.call({"cmd": "launch"}), {"ok": True})
        self.assertEqual(self.opened, [("shell", self.exe)])
        # Answered: the next launch starts it again.
        self.gate.set()
        self.assertTrue(wait_for(lambda: jp._starting is None))
        self.assertEqual(jp.call({"cmd": "launch"}), {"ok": True})
        self.assertEqual(len(self.opened), 2)

    def test_elevated_it_is_handed_off_the_same_way(self):
        self.admin = True
        self._patch(jp, "open_unelevated", self.waiting_on_the_pc("explorer"))
        t0 = time.monotonic()
        self.assertEqual(jp.call({"cmd": "launch"}), {"ok": True})
        self.assertLess(time.monotonic() - t0, 1.0)
        self.assertEqual(self.opened, [("explorer", self.exe)])

    def test_a_start_that_fails_at_once_still_says_so(self):
        def boom(exe):
            raise RuntimeError("bug")
        self._patch(jp, "shell_open", boom)
        self.assertEqual(jp.call({"cmd": "launch"})["err"], "error")
        self.assertIsNone(jp._starting)         # a failed start never sticks
        self._patch(jp, "shell_open", lambda exe: self.opened.append(exe) or True)
        self.assertEqual(jp.call({"cmd": "launch"}), {"ok": True})
        self.assertEqual(self.opened, [self.exe])

    def test_shell_open_asks_once(self):
        # Cancelling the prompt makes ShellExecute fail (ERROR_CANCELLED). A
        # retry would only show the prompt again.
        calls = []

        def startfile(path, *a, **kw):
            calls.append(path)
            raise OSError(1223, "The operation was canceled by the user")
        with mock.patch.object(os, "startfile", startfile, create=True):
            self.assertFalse(REAL_SHELL_OPEN(self.exe))
        self.assertEqual(calls, [self.exe])
        with mock.patch.object(os, "startfile", calls.append, create=True):
            self.assertTrue(REAL_SHELL_OPEN(self.exe))
        self.assertEqual(calls, [self.exe, self.exe])


class PreApiTest(BridgeCase):
    """JawnPlay before 0.5.0: no sidecar, no pipe, no single-instance guard.
    It shows only as a running JawnPlay.exe nothing else accounts for."""

    OLD_PID = 777

    def setUp(self):
        super().setUp()
        self.registry = [os.path.dirname(self.exe)]     # installed: launchable

    def test_a_long_running_one_is_old_and_never_launched_twice(self):
        self.alive[self.OLD_PID] = self.exe
        self.assertEqual(jp.status(), ("old", jp.STATUS_TEXT["old"]))
        self.assertEqual(jp.call({"cmd": "status"})["status"], "old")
        self.assertEqual(jp.call({"cmd": "play"})["err"], "old")
        reply = jp.call({"cmd": "launch"})
        self.assertEqual((reply["ok"], reply["err"]), (False, "old"))
        self.assertEqual(self.opened, [])
        # A stale sidecar from a newer build that ran earlier changes nothing.
        self.write_sidecar(state="stopped", port=0, token="")
        self.assertEqual(jp.status()[0], "old")
        self.assertEqual(jp.call({"cmd": "launch"})["err"], "old")
        self.assertEqual(self.opened, [])

    def test_a_just_started_one_is_starting_then_old(self):
        # A current JawnPlay looks the same until it writes its sidecar.
        self.alive[self.OLD_PID] = self.exe
        self.started[self.OLD_PID] = time.time() - 2
        self.assertEqual(jp.status(), ("starting", "launching"))
        self.assertEqual(jp.call({"cmd": "launch"}), {"ok": True})
        self.assertEqual(self.opened, [])                # on its way already
        self.started[self.OLD_PID] = time.time() - (jp.PRE_API_GRACE + 1)
        self.assertEqual(jp.status()[0], "old")

    def test_only_an_exe_launch_would_start_counts(self):
        self.alive[self.OLD_PID] = self.make_exe("Elsewhere")
        self.assertEqual(jp.status()[0], "not_running")
        self.assertEqual(jp.call({"cmd": "launch"}), {"ok": True})
        self.assertEqual(self.opened, [("shell", self.exe)])

    def test_not_while_a_current_jawnplay_is_there(self):
        self.alive[self.OLD_PID] = self.exe
        # Its pipe: a current JawnPlay (pre-API ones never have one) that
        # hands a launch off. Closing, it holds the pipe to the end.
        self.alive[self.PID] = self.exe
        self.write_sidecar(state="stopped", port=0, token="")
        self.pipes = [jp.pipe_name()]
        self.assertEqual(jp.status()[0], "not_running")
        # Pipe gone, its process not yet: the other one is its successor,
        # waiting in the single-instance hand-off.
        self.pipes = []
        self.assertEqual(jp.status()[0], "not_running")
        # Live and ready: forwarded, whatever else runs.
        fake = self.run_jawnplay()
        self.assertTrue(jp.call({"cmd": "state"})["ok"])
        self.assertEqual(len(fake.requests), 1)

    def test_the_sidecars_own_process_is_not_a_stray(self):
        # Even when nothing else says it's on its way out (no usable image).
        self.alive[self.PID] = self.exe
        self.write_sidecar(state="stopped", port=0, token="", image=None)
        self.assertEqual(jp.status()[0], "not_running")


class UnavailableTest(BridgeCase):
    """JawnPlay runs on, but its phone control couldn't start: it replaced its
    own "starting" record with a stopped one whose phase says so. It still
    holds its pipe, and its process is a JawnPlay.exe like a pre-API one."""

    MSG = "Phone control isn't working in JawnPlay. Restart JawnPlay on the PC."

    def setUp(self):
        super().setUp()
        self.registry = [os.path.dirname(self.exe)]     # installed: launchable
        self.alive[self.PID] = self.exe
        self.pipes = [jp.pipe_name()]
        self.write_unavailable()

    def write_unavailable(self, **fields):
        return self.write_sidecar(state="stopped", phase="unavailable", port=0,
                                  token="", **fields)

    def test_it_reads_as_unavailable_and_nothing_is_tried(self):
        self.assertEqual(jp.STATUS_TEXT["unavailable"], self.MSG)
        self.assertEqual(jp.status(), ("unavailable", self.MSG))
        self.assertEqual(jp.call({"t": "jp", "cmd": "status", "id": 1}),
                         {"ok": True, "status": "unavailable", "msg": self.MSG,
                          "ver": "0.6.0"})
        with mock.patch.object(jp, "exchange", side_effect=AssertionError("connected")):
            self.assertEqual(jp.call({"cmd": "state"}),
                             {"ok": False, "err": "unavailable", "msg": self.MSG})
        # Launching would only bring it to the front, and the phone would wait
        # for a startup that never comes.
        self.assertEqual(jp.call({"cmd": "launch"}),
                         {"ok": False, "err": "unavailable", "msg": self.MSG})
        self.assertEqual(self.opened, [])

    def test_never_old_never_a_stray(self):
        # Its own pipe and its own long-running JawnPlay.exe are no pre-API
        # JawnPlay's, with or without an installed exe to compare against.
        self.started[self.PID] = time.time() - 3600
        self.assertEqual(jp.status()[0], "unavailable")
        self.pipes = []
        self.assertEqual(jp.status()[0], "unavailable")
        # Run from source: no exe to launch, no image of its own to check.
        self.registry = []
        self.alive[self.PID] = os.path.join(self.tmp, "venv", "python.exe")
        self.write_unavailable(exe="", image="")
        self.assertEqual(jp.status()[0], "unavailable")
        self.assertEqual(jp.call({"cmd": "launch"})["err"], "unavailable")
        self.assertEqual(self.opened, [])

    def test_once_its_process_exits_the_usual_rules_apply(self):
        # Killed, still being torn down (pipe not yet closed): not running.
        del self.alive[self.PID]
        self.exiting.add(self.PID)
        self.assertEqual(jp.status()[0], "not_running")
        # Gone for good.
        self.exiting.clear()
        self.pipes = []
        self.assertEqual(jp.status()[0], "not_running")
        self.assertEqual(jp.call({"cmd": "play"})["err"], "not_running")
        self.assertEqual(jp.call({"cmd": "launch"}), {"ok": True})
        self.assertEqual(self.opened, [("shell", self.exe)])
        self.registry = []
        self.write_unavailable(exe="")
        self.assertEqual(jp.status()[0], "not_installed")
        # Gone, yet the pipe is there: an old JawnPlay's.
        self.pipes = [jp.pipe_name()]
        self.assertEqual(jp.status()[0], "old")
        # Gone, and a pre-0.5.0 JawnPlay has been running a while.
        self.pipes = []
        self.registry = [os.path.dirname(self.exe)]
        self.alive[777] = self.exe
        self.assertEqual(jp.status()[0], "old")

    def test_a_recycled_pid_is_not_its_jawnplay(self):
        self.alive[self.PID] = os.path.join(self.tmp, "Other", "notepad.exe")
        self.assertEqual(jp.status()[0], "old")         # the pipe isn't its
        self.pipes = []
        self.assertEqual(jp.status()[0], "not_running")

    def test_only_that_phase_of_a_stopped_record(self):
        self.pipes = []
        self.write_sidecar(state="stopped", port=0, token="")
        self.assertEqual(jp.status()[0], "not_running")
        self.write_sidecar(state="stopped", phase="Unavailable", port=0, token="")
        self.assertEqual(jp.status()[0], "not_running")
        self.write_sidecar(state="starting", phase="unavailable", port=0, token="")
        self.assertEqual(jp.status()[0], "starting")

    def test_a_jawnplay_whose_api_fails_mid_check_is_not_old(self):
        # It starts, makes its pipe and gives up on phone control, all between
        # the bridge reading the sidecar and listing the pipes.
        os.remove(jp.sidecar_path())
        self.pipes = []
        name = jp.pipe_name()

        def list_pipes():
            if not self.pipes:
                self.write_unavailable()
                self.pipes.append(name)
            return list(self.pipes)
        self._patch(jp, "list_pipes", list_pipes)
        self.assertEqual(jp.call({"cmd": "status"})["status"], "unavailable")
        self.pipes.clear()
        os.remove(jp.sidecar_path())
        self.assertEqual(jp.call({"cmd": "launch"})["err"], "unavailable")
        self.assertEqual(self.opened, [])


class PresentTest(BridgeCase):
    """`present` (P1.5, "Show it on the TV"): JawnPlay un-minimizes its window
    and names it, and the bridge brings that window to the front. Only a
    window of the sidecar's own JawnPlay process, and the phone hears how it
    went in "front"."""

    HWND = 0x1A2B           # JawnPlay's window
    USER = 0x3C4D           # the user's browser, in front
    USER_PID = 900
    STATE = {"st": "playing", "fs": True}

    def setUp(self):
        super().setUp()
        self.fake = self.run_jawnplay()
        self.desk.add(self.HWND, self.PID)
        self.desk.add(self.USER, self.USER_PID, tid=555)
        self.desk.fg = self.USER
        self.answer = {"ok": True, "hwnd": self.HWND, "pid": self.PID,
                       "state": self.STATE}
        self.fake.reply = lambda req: self.answer
        self.release = threading.Event()        # for a desktop call that hangs
        self.addCleanup(lambda: self.assertTrue(wait_for(self.slot_free),
                                                "a winfocus thread never finished"))
        self.addCleanup(self.release.set)

    @staticmethod
    def slot_free():
        if winfocus._inflight.acquire(blocking=False):
            winfocus._inflight.release()
            return True
        return False

    def present(self, **kw):
        return jp.call({"t": "jp", "cmd": "present", "id": 3, **kw})

    def test_brings_jawnplays_window_to_the_front(self):
        reply = self.present(fs=True)
        self.assertEqual(reply, {**self.answer, "front": True})
        req = dict(self.fake.requests[0])
        req.pop("exp")
        self.assertEqual(req, {"cmd": "present", "fs": True, "token": "tok-1"})
        self.assertEqual(self.desk.fg, self.HWND)
        self.assertEqual(self.desk.actions(), [("nudge_input", ()),
                                               ("set_foreground", (self.HWND,)),
                                               ("to_top", (self.HWND,))])

    def test_already_in_front(self):
        self.desk.fg = self.HWND
        self.assertEqual(self.present(), {**self.answer, "front": True})
        self.assertEqual(self.desk.actions(), [])

    def test_front_false_when_windows_refuses(self):
        self.desk.wins = set()
        t0 = time.monotonic()
        self.assertEqual(self.present(), {**self.answer, "front": False,
                                          "front_why": "refused"})
        self.assertLess(time.monotonic() - t0, jp.FRONT_WAIT)
        self.assertEqual(self.desk.fg, self.USER)

    def test_a_locked_pc_is_not_a_refusal(self):
        # The lock screen is up: JawnPlay can't be seen, and there's no
        # taskbar button to click, so the phone mustn't suggest one.
        self.desk.locked = True
        self.desk.fg, self.desk.sent, self.desk.wins = 0, 0, set()
        self.assertEqual(self.present(fs=True), {**self.answer, "front": False,
                                                 "front_why": "locked"})

    def test_no_window_to_show_is_gone(self):
        # JawnPlay closing: its window is hidden by the time we get to it.
        self.desk.windows[self.HWND]["visible"] = False
        self.assertEqual(self.present(), {**self.answer, "front": False,
                                          "front_why": "gone"})
        self.assertEqual(self.desk.actions(), [])
        # A ctypes surprise on the server's side.
        self.desk.windows[self.HWND]["visible"] = True
        self.desk.sfw_raises = OSError("boom")
        self.assertEqual(self.present(), {**self.answer, "front": False,
                                          "front_why": "error"})

    def test_never_another_programs_window(self):
        # JawnPlay (or whatever answers in its place) names the user's window,
        # and even vouches for it with that window's pid: the bridge goes by
        # the sidecar's pid, checked against the process's image beforehand.
        for pid in (self.PID, self.USER_PID):
            self.desk.calls.clear()
            self.answer = {"ok": True, "hwnd": self.USER, "pid": pid, "state": self.STATE}
            self.assertEqual(self.present(), {**self.answer, "front": False,
                                              "front_why": "gone"})
            self.assertEqual(self.desk.calls, [("window_thread_pid", (self.USER,))])
        self.assertEqual(self.desk.fg, self.USER)

    def test_refusals_pass_through_untouched(self):
        for answer in (
                {"ok": False, "err": "dialog", "msg": "Settings", "state": self.STATE},
                {"ok": False, "err": "bad_args", "msg": "fs: bool", "state": self.STATE},
                {"ok": False, "err": "closing", "msg": "JawnPlay is closing"},
                {"ok": False, "err": "error", "msg": "boom", "hwnd": self.HWND},
                {"ok": "yes", "hwnd": self.HWND}):
            self.answer = answer
            self.assertEqual(self.present(), answer)
        self.assertEqual(self.desk.calls, [])

    def test_an_older_jawnplay_without_present_passes_through(self):
        self.answer = {"ok": False, "err": "unknown_cmd",
                       "msg": "Update JawnPlay on the PC to use that.",
                       "state": {"api": 1, "ver": "0.6.0", "st": "playing"}}
        self.assertEqual(self.present(fs=True), self.answer)
        self.assertEqual(self.desk.calls, [])

    def test_ok_without_a_usable_hwnd_passes_through(self):
        for hwnd in (None, 0, -5, True, "6699", 6699.0, 1 << 64):
            self.answer = {"ok": True, "hwnd": hwnd, "state": self.STATE}
            self.assertEqual(self.present(), self.answer, hwnd)
        self.answer = {"ok": True, "state": self.STATE}
        self.assertEqual(self.present(), self.answer)
        self.assertEqual(self.desk.calls, [])

    def test_only_present_gets_the_follow_up(self):
        for cmd in ("state", "play", "Present", "fullscreen"):
            self.assertEqual(jp.call({"cmd": cmd}), self.answer, cmd)
        self.assertEqual(self.desk.calls, [])

    def test_not_ready_never_reaches_the_desktop(self):
        self.write_sidecar(state="stopped", port=0, token="")
        self.assertEqual(self.present()["err"], "not_running")
        self.assertEqual((self.fake.requests, self.desk.calls), ([], []))

    def test_a_slow_switch_leaves_front_out_and_never_stacks(self):
        self._patch(jp, "FRONT_WAIT", 0.2)
        self.desk.block["nudge_input"] = self.release   # stuck on a busy app
        t0 = time.monotonic()
        reply = self.present()
        self.assertLess(time.monotonic() - t0, 0.2 + 0.5)
        self.assertEqual(reply, self.answer)            # no "front" either way
        # Tapped again while that one still hangs: no second attempt.
        self.assertEqual(self.present(), self.answer)
        self.assertEqual(self.desk.names(("nudge_input",)), ["nudge_input"])
        self.release.set()
        self.assertTrue(wait_for(self.slot_free))
        del self.desk.block["nudge_input"]
        self.desk.fg = self.USER
        self.assertEqual(self.present(), {**self.answer, "front": True})

    def test_a_relaunched_jawnplay_is_checked_by_its_new_pid(self):
        new_pid, new_hwnd = 5151, 0x5E5E
        self.alive[new_pid] = self.exe
        self.desk.add(new_hwnd, new_pid)

        def relaunched(names):
            def reply(req):
                if req["token"] == "tok-1":
                    self.write_sidecar(port=self.fake.port, token="tok-2", pid=new_pid)
                    return {"ok": False, "err": "auth"}
                return {"ok": True, "hwnd": names, "pid": new_pid, "state": self.STATE}
            return reply
        self.fake.reply = relaunched(new_hwnd)
        self.assertTrue(self.present()["front"])
        self.assertEqual(self.desk.fg, new_hwnd)
        # The old instance's window is no longer JawnPlay's to raise.
        self.write_sidecar(port=self.fake.port)
        self.desk.calls.clear()
        self.fake.reply = relaunched(self.HWND)
        self.assertFalse(self.present()["front"])
        self.assertEqual(self.desk.calls, [("window_thread_pid", (self.HWND,))])

    def test_through_the_worker_logged_without_the_token(self):
        sent, logs = [], []
        w = jp.JpWorker(send=sent.append, log=logs.append)     # the real call()
        self.addCleanup(w.stop)
        w.submit({"t": "jp", "cmd": "present", "fs": True, "id": 5})
        self.assertTrue(wait_for(lambda: len(sent) == 1))
        self.assertEqual(sent[0], {**self.answer, "front": True,
                                   "t": "jp", "cmd": "present", "id": 5})
        self.assertEqual(len(logs), 1)
        self.assertIn("jp present: in front (input", logs[0])
        self.assertNotIn("tok-1", logs[0])


class RealProcessListTest(unittest.TestCase):
    def test_lists_only_live_jawnplay_exes_and_never_raises(self):
        before = time.time()
        procs = jp.jawnplay_processes()
        self.assertIsInstance(procs, list)
        for pid, image, started in procs:
            self.assertIsInstance(pid, int)
            self.assertEqual(os.path.basename(image).lower(), jp.EXE_NAME.lower())
            self.assertLessEqual(started, before + 1)
        self.assertNotIn(os.getpid(), [p for p, _, _ in procs])


# --------------------------------------------------------------------------- #
#  JpWorker: lanes, expiry, coalescing, teardown
# --------------------------------------------------------------------------- #
class WorkerTest(BridgeCase):
    def make_worker(self, call, **kw):
        self.sent = []
        w = jp.JpWorker(send=self.sent.append, call=call, **kw)
        self.addCleanup(w.stop)
        return w

    def test_replies_keep_submission_order(self):
        call = GatedCall(block_first=False)
        w = self.make_worker(call)
        for i in range(jp.CONTROL_QUEUE):
            w.submit({"t": "jp", "cmd": "state", "id": i})
        self.assertTrue(wait_for(lambda: len(self.sent) == jp.CONTROL_QUEUE))
        self.assertEqual([s["id"] for s in self.sent], list(range(jp.CONTROL_QUEUE)))
        self.assertEqual(call.ids(), list(range(jp.CONTROL_QUEUE)))
        self.assertEqual(self.sent[0], {"ok": True, "t": "jp", "cmd": "state", "id": 0})

    def test_full_control_lane_is_busy_right_away(self):
        call = GatedCall()
        w = self.make_worker(call)
        w.submit({"cmd": "state", "id": 0})
        self.assertTrue(call.entered.wait(2))
        for i in range(1, jp.CONTROL_QUEUE + 1):
            w.submit({"cmd": f"c{i}", "id": i})
        self.assertEqual(self.sent, [])
        w.submit({"cmd": "play", "id": 99})
        self.assertEqual([(s["id"], s["err"]) for s in self.sent], [(99, "busy")])
        call.gate.set()
        self.assertTrue(wait_for(lambda: len(self.sent) == jp.CONTROL_QUEUE + 2))
        self.assertEqual(call.ids(), list(range(jp.CONTROL_QUEUE + 1)))

    def test_item_that_waited_too_long_expires_unforwarded(self):
        clock = FakeClock()
        call = GatedCall()
        w = self.make_worker(call, clock=clock)
        w.submit({"cmd": "state", "id": 1})
        self.assertTrue(call.entered.wait(2))
        w.submit({"cmd": "play", "id": 2})
        clock.t += jp.CONTROL_MAX_AGE + 0.5
        w.submit({"cmd": "pause", "id": 3})     # queued just now: still fresh
        call.gate.set()
        self.assertTrue(wait_for(lambda: len(self.sent) == 3))
        self.assertEqual([(s["id"], s.get("err")) for s in self.sent],
                         [(1, None), (2, "expired"), (3, None)])
        self.assertEqual(call.ids(), [1, 3])

    def test_vol_set_and_seek_to_coalesce(self):
        call = GatedCall()
        w = self.make_worker(call)
        w.submit({"cmd": "state", "id": 0})
        self.assertTrue(call.entered.wait(2))
        w.submit({"cmd": "vol_set", "v": 10, "id": 1})
        w.submit({"cmd": "seek_to", "ms": 1000, "id": 2})
        w.submit({"cmd": "play", "id": 3})
        w.submit({"cmd": "vol_set", "v": 20, "id": 4})      # replaces 1
        w.submit({"cmd": "vol_by", "d": 5, "id": 5})
        w.submit({"cmd": "vol_by", "d": 5, "id": 6})        # deltas never merge
        w.submit({"cmd": "seek_to", "ms": 2000, "id": 7})   # replaces 2
        self.assertEqual(self.sent, [
            {"ok": False, "err": "superseded", "t": "jp", "cmd": "vol_set", "id": 1},
            {"ok": False, "err": "superseded", "t": "jp", "cmd": "seek_to", "id": 2}])
        call.gate.set()
        self.assertTrue(wait_for(lambda: len(self.sent) == 2 + 6))
        self.assertEqual(call.ids(), [0, 3, 4, 5, 6, 7])
        self.assertEqual(call.calls[2][0]["v"], 20)

    def test_bulk_lane_runs_beside_a_stuck_control_lane(self):
        call = GatedCall()
        w = self.make_worker(call)
        w.submit({"cmd": "state", "id": 1})
        self.assertTrue(call.entered.wait(2))
        w.submit({"cmd": "poster", "lane": "bulk", "id": 2})
        self.assertTrue(wait_for(lambda: len(self.sent) == 1))
        self.assertEqual(self.sent[0]["id"], 2)
        self.assertEqual(call.calls[1],
                         ({"cmd": "poster", "lane": "bulk", "id": 2}, True))
        call.gate.set()
        self.assertTrue(wait_for(lambda: len(self.sent) == 2))

    def test_bulk_lane_never_coalesces(self):
        call = GatedCall()
        w = self.make_worker(call)
        w.submit({"cmd": "poster", "lane": "bulk", "id": 1})
        self.assertTrue(call.entered.wait(2))
        w.submit({"cmd": "seek_to", "lane": "bulk", "id": 2})
        w.submit({"cmd": "seek_to", "lane": "bulk", "id": 3})
        call.gate.set()
        self.assertTrue(wait_for(lambda: len(self.sent) == 3))
        self.assertEqual(call.ids(), [1, 2, 3])

    def test_stop_drops_queued_and_in_flight_replies(self):
        call = GatedCall()
        w = self.make_worker(call)
        w.submit({"cmd": "state", "id": 1})
        self.assertTrue(call.entered.wait(2))
        w.submit({"cmd": "play", "id": 2})
        w.submit({"cmd": "pause", "id": 3})
        w.stop()
        call.gate.set()                         # the in-flight one finishes now
        w.submit({"cmd": "play", "id": 4})      # after stop: ignored
        time.sleep(0.2)
        self.assertEqual(self.sent, [])
        self.assertEqual(call.ids(), [1])

    def test_closed_socket_never_raises(self):
        errors = [ValueError("I/O operation on closed file"), OSError("reset")]
        sent = []

        def send(obj):
            if errors:
                raise errors.pop(0)
            sent.append(obj)
        call = GatedCall(block_first=False)
        w = jp.JpWorker(send=send, call=call)
        self.addCleanup(w.stop)
        for i in (1, 2, 3):
            w.submit({"cmd": "state", "id": i})
        self.assertTrue(wait_for(lambda: len(sent) == 1))
        self.assertEqual(sent[0]["id"], 3)      # the lane survived both errors

        # closed() says the socket is gone: nothing is even attempted.
        attempted = []
        call = GatedCall(block_first=False)
        w = jp.JpWorker(send=attempted.append, closed=lambda: True, call=call)
        self.addCleanup(w.stop)
        w.submit({"cmd": "state", "id": 1})
        self.assertTrue(wait_for(lambda: len(call.calls) == 1))
        time.sleep(0.1)
        self.assertEqual(attempted, [])

    def test_call_that_raises_still_gets_a_reply(self):
        def boom(frame, bulk=False):
            raise RuntimeError("bug")
        w = self.make_worker(boom)
        w.submit({"cmd": "state", "id": 1})
        self.assertTrue(wait_for(lambda: len(self.sent) == 1))
        self.assertEqual((self.sent[0]["id"], self.sent[0]["err"]), (1, "error"))

    def test_writers_tolerate_a_closed_wfile(self):
        h = srv.Handler.__new__(srv.Handler)    # just the writer, no socket
        h._wlock = threading.Lock()
        h.wfile = io.BytesIO()
        h.wfile.close()
        h.send({"t": "pong"})
        web_remote._ws_send(h, {"t": "pong"})


# --------------------------------------------------------------------------- #
#  P2: library pages on the bulk lane (JAWNPLAY_PROTOCOL.md section 7.8)
# --------------------------------------------------------------------------- #
LIB_REV = "9f2c4e7a10b3d685"


def library_page(size):
    """A contract-shaped `library` reply of about `size` bytes (section 7.4)."""
    item = {"k": "c_3fa94c1e0b7d2a55", "kind": "show", "title": "Severance (2022)",
            "sub": "2 seasons · Resume S02E04", "st": "ready", "eps": 19,
            "watched": 12, "prog": True, "play": "Resume S02E04 at 12:34",
            "over": "Start S02E04 over"}
    items = [dict(item, k="c_%016x" % i) for i in range(size // len(json.dumps(item)))]
    return {"ok": True, "rev": LIB_REV, "total": len(items), "offset": 0,
            "next_offset": None, "sort": "Recently added", "items": items,
            "state": {"st": "idle", "lib_rev": LIB_REV}}


class LibraryBudgetTest(BridgeCase):
    """The bridge needs no change for P2: it forwards `library` / `episodes`
    unread, and their replies (pages of at most ~265 KB) fit the bulk lane."""

    def make_worker(self):
        self.sent = []
        w = jp.JpWorker(send=self.sent.append)  # the real call(), to the fake
        self.addCleanup(w.stop)
        return w

    def test_a_library_page_on_the_bulk_lane_arrives_intact(self):
        page = library_page(300 * 1024)
        self.assertGreater(len(json.dumps(page)), 290 * 1024)
        fake = self.run_jawnplay(reply=lambda req: page)
        w = self.make_worker()
        sent_at = time.time()
        w.submit({"t": "jp", "cmd": "library", "id": 7, "lane": "bulk", "since": "0" * 16})
        self.assertTrue(wait_for(lambda: self.sent))
        self.assertEqual(self.sent, [{**page, "t": "jp", "cmd": "library", "id": 7}])
        req = dict(fake.requests[0])
        self.assertEqual(req.pop("token"), "tok-1")
        self.assertAlmostEqual(req.pop("exp"), sent_at + jp.BULK_TTL, delta=1.0)
        self.assertEqual(req, {"cmd": "library", "since": "0" * 16})

    def test_a_reply_over_the_cap_is_an_error_never_a_cut_list(self):
        head, tail = b'{"ok":true,"items":["', b'"]}'

        def sized(n):       # a reply line of exactly n bytes, plus its newline
            return lambda req: head + b"a" * (n - len(head) - len(tail)) + tail + b"\n"
        fake = self.run_jawnplay()
        w = self.make_worker()
        fake.reply = sized(jp.REPLY_MAX)
        w.submit({"t": "jp", "cmd": "library", "id": 1, "lane": "bulk"})
        self.assertTrue(wait_for(lambda: len(self.sent) == 1, timeout=10))
        self.assertTrue(self.sent[0]["ok"])
        fake.reply = sized(jp.REPLY_MAX + 1)
        w.submit({"t": "jp", "cmd": "episodes", "k": "c_" + "0" * 16, "id": 2,
                  "lane": "bulk"})
        self.assertTrue(wait_for(lambda: len(self.sent) == 2, timeout=10))
        got = self.sent[1]
        self.assertEqual((got["ok"], got["err"], got["cmd"], got["id"]),
                         (False, "error", "episodes", 2))
        self.assertNotIn("items", got)

    def test_a_bulk_request_waits_behind_no_control_poll(self):
        polls_held = threading.Event()

        def reply(req):
            if req["cmd"] == "state":
                polls_held.wait(5)      # JawnPlay slow to answer the polls
            return {"ok": True, "state": {"st": "idle", "lib_rev": LIB_REV}}
        self.run_jawnplay(reply=reply)
        w = self.make_worker()
        for i in range(3):
            w.submit({"t": "jp", "cmd": "state", "id": i})
        w.submit({"t": "jp", "cmd": "library", "id": 9, "lane": "bulk", "since": LIB_REV})
        self.assertTrue(wait_for(lambda: self.sent))
        self.assertEqual([s["id"] for s in self.sent], [9])
        polls_held.set()
        self.assertTrue(wait_for(lambda: len(self.sent) == 4))
        self.assertEqual([(s["id"], s["ok"]) for s in self.sent],
                         [(9, True), (0, True), (1, True), (2, True)])


# --------------------------------------------------------------------------- #
#  The real server: app TCP path and browser WebSocket path
# --------------------------------------------------------------------------- #
def ws_frame(obj):
    """A masked client->server text frame."""
    data = json.dumps(obj).encode("utf-8")
    mask = os.urandom(4)
    if len(data) < 126:
        head = struct.pack("!BB", 0x81, 0x80 | len(data))
    else:
        head = struct.pack("!BBH", 0x81, 0x80 | 126, len(data))
    return head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data))


def ws_read(f):
    _, b2 = f.read(2)
    n = b2 & 0x7F
    if n == 126:
        n = struct.unpack("!H", f.read(2))[0]
    elif n == 127:
        n = struct.unpack("!Q", f.read(8))[0]
    return json.loads(f.read(n))


class ServerTest(BridgeCase):
    PIN = "2468"

    def setUp(self):
        super().setUp()
        self._patch(srv, "log", lambda *a: None)
        self._patch(srv, "get_lan_ips", lambda: ["127.0.0.1"])
        self._patch(srv.netinfo, "get_primary_mac", lambda *a: "")
        self._patch(srv.netinfo, "mac_for_ip", lambda *a: "")
        self.server = srv.build_server(port=0, host="127.0.0.1", pin=self.PIN)
        threading.Thread(target=self.server.serve_forever,
                         kwargs={"poll_interval": 0.05}, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.port = self.server.server_address[1]
        # Slow enough that the pong below provably overtakes the jp reply.
        self.fake = self.run_jawnplay(delay=0.3)
        self.fake.reply = lambda req: {"ok": True, "state": {"st": "playing"},
                                       "t": "evil", "cmd": "evil", "id": 99}

    def connect(self):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=5)
        f = s.makefile("rb")
        self.addCleanup(s.close)
        self.addCleanup(f.close)
        return s, f

    def test_app_connection(self):
        s, f = self.connect()

        def send(**obj):
            s.sendall((json.dumps(obj) + "\n").encode("utf-8"))

        def recv():
            return json.loads(f.readline())
        send(t="jp", cmd="state", id=1)         # before hello: refused
        self.assertEqual(recv(), {"t": "error", "err": "unauthorized"})
        send(t="hello", pin=self.PIN, name="test")
        welcome = recv()
        self.assertTrue(welcome["ok"])
        self.assertEqual(welcome["caps"].get("jp"), 1)
        send(t="jp", cmd="state", id=3)
        send(t="ping")
        self.assertEqual(recv(), {"t": "pong"})  # the read loop didn't wait
        self.assertEqual(recv(), {"ok": True, "state": {"st": "playing"},
                                  "t": "jp", "cmd": "state", "id": 3})
        self.assertEqual(len(self.fake.requests), 1)
        self.assertNotIn("id", self.fake.requests[0])
        # Hanging up with a request queued tears the connection down cleanly.
        send(t="jp", cmd="state", id=4)
        send(t="jp", cmd="pause", id=5)
        f.close()
        s.close()
        self.assertTrue(wait_for(lambda: not self.server.clients))

    def test_browser_websocket(self):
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
        welcome = ws_read(f)
        self.assertTrue(welcome["ok"])
        self.assertEqual(welcome["caps"].get("jp"), 1)
        s.sendall(ws_frame({"t": "jp", "cmd": "state", "id": 8}))
        s.sendall(ws_frame({"t": "ping"}))
        self.assertEqual(ws_read(f), {"t": "pong"})
        self.assertEqual(ws_read(f), {"ok": True, "state": {"st": "playing"},
                                      "t": "jp", "cmd": "state", "id": 8})

    def test_browser_websocket_library_page(self):
        # P2: the browser's JawnPlay tab asks for the library on the bulk lane;
        # a ~300 KB page reaches it as one frame (64-bit length), intact.
        page = library_page(300 * 1024)
        self.fake.reply = lambda req: page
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
        s.sendall(ws_frame({"t": "jp", "cmd": "library", "id": 21, "lane": "bulk"}))
        s.sendall(ws_frame({"t": "ping"}))
        self.assertEqual(ws_read(f), {"t": "pong"})
        self.assertEqual(ws_read(f), {**page, "t": "jp", "cmd": "library", "id": 21})
        self.assertEqual(self.fake.requests[-1]["cmd"], "library")
        self.assertNotIn("lane", self.fake.requests[-1])


# --------------------------------------------------------------------------- #
#  The browser page's JawnPlay tab (P2, JAWNPLAY_PROTOCOL.md section 7.11)
# --------------------------------------------------------------------------- #
class PageTest(unittest.TestCase):
    def script(self):
        return re.search(r"<script>(.*)</script>", web_remote.PAGE, re.S).group(1)

    def test_every_element_the_script_names_exists(self):
        html = web_remote.PAGE.split("<script>", 1)[0]
        ids = set(re.findall(r'(?<![\w-])id="([^"]+)"', html))
        script = self.script()
        used = (set(re.findall(r"\$\('([^']+)'\)", script))
                | set(re.findall(r"getElementById\('([^']+)'\)", script)))
        self.assertIn("jpseek", used)
        self.assertEqual(sorted(used - ids), [])

    def test_the_jawnplay_tab_waits_for_caps_jp(self):
        self.assertIn('<button class="tab hidden" data-tab="jp" id="jptab">', web_remote.PAGE)
        self.assertIn("caps=(m.caps && typeof m.caps==='object') ? m.caps : {}",
                      web_remote.PAGE)

    def test_nothing_in_the_jawnplay_panel_is_wired_to_pc_keys(self):
        # At load the page wires every [data-k], [data-rk], [data-power] and
        # .keys .key button to send a key press or a power action.
        panel = re.search(r'<section class="panel" data-panel="jp".*?</section>',
                          web_remote.PAGE, re.S).group(0)
        for wired in ("data-k=", "data-rk=", "data-power=", "data-mod=", 'class="keys"'):
            self.assertNotIn(wired, panel)

    @unittest.skipUnless(shutil.which("node"), "node isn't installed")
    def test_the_page_script_parses(self):
        with tempfile.TemporaryDirectory(prefix="jr-page-") as d:
            path = os.path.join(d, "page.js")
            with open(path, "w", encoding="utf-8") as f:
                f.write(self.script())
            r = subprocess.run(["node", "--check", path], capture_output=True,
                               text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_the_nav_and_toolbars_sit_in_the_sticky_bar(self):
        # .panel is the scroller: anything that has to stay reachable over a
        # long list lives in the sticky bar, not in the list's own view.
        panel = re.search(r'<section class="panel" data-panel="jp".*?</section>',
                          web_remote.PAGE, re.S).group(0)
        bar = re.search(r'<div class="jphead hidden" id="jpnav">(.*?)\n      </div>\n',
                        panel, re.S).group(1)
        for el in ("jpnavnow", "jpnavlib", "jpq", "jpref", "jpepback"):
            self.assertIn(f'id="{el}"', bar)
        # top:-12px cancels .panel's 12px padding, which sticky stops at
        self.assertRegex(web_remote.PAGE, r"\.jphead\{position:sticky;top:-12px;")
        self.assertRegex(web_remote.PAGE, r"\.panel\{[^}]*padding:12px;")


class _PageTree(html.parser.HTMLParser):
    """PAGE's markup as a JSON-able tree, for the node harness's tiny DOM."""
    VOID = {"input", "br", "meta", "img", "link", "hr"}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.root = {"tag": "#root", "attrs": {}, "children": [], "text": ""}
        self.stack = [self.root]

    def handle_starttag(self, tag, attrs):
        node = {"tag": tag, "attrs": {k: v or "" for k, v in attrs},
                "children": [], "text": ""}
        self.stack[-1]["children"].append(node)
        if tag not in self.VOID:
            self.stack.append(node)

    def handle_startendtag(self, tag, attrs):
        self.handle_starttag(tag, attrs)
        if tag not in self.VOID:
            self.stack.pop()

    def handle_endtag(self, tag):
        for i in range(len(self.stack) - 1, 0, -1):
            if self.stack[i]["tag"] == tag:
                del self.stack[i:]
                return

    def handle_data(self, data):
        if self.stack[-1]["tag"] not in ("script", "style"):
            self.stack[-1]["text"] += data


# Runs PAGE's script in node against a tiny DOM built from its markup, with
# fake timers (Date.now included), a fake socket answered by a fake PC, and a
# fake session history. A scenario is a function body given `h`; it returns
# something JSON-able. Startup connects with a saved PIN and opens the
# JawnPlay tab.
_PAGE_HARNESS = r"""
'use strict';
const fs = require('fs'), vm = require('vm');
const [treePath, pagePath, scenPath] = process.argv.slice(2);

let clock = 1.7e12, tseq = 0;
const timers = new Map();
function setT(fn, ms, rep) {
  const id = ++tseq, d = Math.max(0, +ms || 0);
  timers.set(id, {at: clock + d, fn, rep: rep ? Math.max(1, d) : 0}); return id; }
function clearT(id) { timers.delete(id); }
function advance(ms) {
  const end = clock + ms;
  for (;;) {
    let bid = null, bt = null;
    for (const [id, t] of timers) if (t.at <= end && (bt === null || t.at < bt.at)) { bid = id; bt = t; }
    if (bt === null) break;
    clock = Math.max(clock, bt.at);
    if (bt.rep) bt.at += bt.rep; else timers.delete(bid);
    bt.fn();
  }
  clock = end; }
class FakeDate extends Date { static now() { return clock; } }

const camel = s => s.replace(/-([a-z])/g, (_, c) => c.toUpperCase());
function parseC(s) {
  const r = {tag: null, id: null, cls: [], attrs: []};
  const re = /([a-zA-Z][\w-]*)|#([\w-]+)|\.([\w-]+)|\[([\w-]+)(?:=["']?([^\]"']*)["']?)?\]/g;
  let m;
  while ((m = re.exec(s))) {
    if (m[1]) r.tag = m[1].toUpperCase(); else if (m[2]) r.id = m[2];
    else if (m[3]) r.cls.push(m[3]); else r.attrs.push([m[4], m[5]]); }
  return r; }
function matchC(el, c) {
  if (el.nodeType !== 1) return false;
  if (c.tag && el.tagName !== c.tag) return false;
  if (c.id && el.id !== c.id) return false;
  for (const k of c.cls) if (!el.cls.has(k)) return false;
  for (const [a, v] of c.attrs) { const g = el.getAttribute(a);
    if (g === null || (v !== undefined && g !== v)) return false; }
  return true; }
function matches(el, sel) {
  const parts = sel.trim().split(/\s+/).map(parseC);
  if (!matchC(el, parts[parts.length - 1])) return false;
  let i = parts.length - 2;
  for (let n = el.parentNode; i >= 0 && n && n.nodeType === 1; n = n.parentNode) if (matchC(n, parts[i])) i--;
  return i < 0; }
function fire(target, type, extra) {
  const ev = Object.assign({type, target, defaultPrevented: false, stopped: false,
    preventDefault() { this.defaultPrevented = true; }, stopPropagation() { this.stopped = true; }}, extra || {});
  for (let n = target; n && !ev.stopped; n = n.parentNode) {
    ev.currentTarget = n;
    if (typeof n['on' + type] === 'function') n['on' + type].call(n, ev);
    for (const f of (n.ls[type] || []).slice()) f.call(n, ev); }
  return ev; }
class El {
  constructor(tag) {
    this.tagName = tag.toUpperCase(); this.nodeType = 1; this.children = []; this.parentNode = null;
    this.attrs = {}; this.dataset = {}; this.style = {}; this.ls = {}; this.cls = new Set(); this.txt = '';
    this.value = ''; this.id = ''; this.disabled = false; this.scrollTop = 0;
    this.clientWidth = 375; this.clientHeight = 600; }
  setAttribute(k, v) { v = String(v);
    if (k === 'class') this.className = v; else if (k === 'id') this.id = v;
    else if (k.startsWith('data-')) this.dataset[camel(k.slice(5))] = v;
    else { this.attrs[k] = v; if (k === 'value') this.value = v; } }
  getAttribute(k) {
    if (k === 'class') return this.className;
    if (k === 'id') return this.id || null;
    if (k.startsWith('data-')) { const v = this.dataset[camel(k.slice(5))]; return v === undefined ? null : v; }
    return k in this.attrs ? this.attrs[k] : null; }
  removeAttribute(k) { delete this.attrs[k]; }
  get className() { return [...this.cls].join(' '); }
  set className(v) { this.cls = new Set(String(v).split(/\s+/).filter(Boolean)); }
  get classList() { const s = this.cls; return {
    add: (...c) => c.forEach(x => s.add(x)), remove: (...c) => c.forEach(x => s.delete(x)),
    contains: c => s.has(c),
    toggle: (c, f) => { if (f === undefined) f = !s.has(c); if (f) s.add(c); else s.delete(c); return !!f; } }; }
  get textContent() { return this.txt + this.children.map(c => c.textContent).join(''); }
  set textContent(v) { for (const c of this.children) c.parentNode = null; this.children = []; this.txt = String(v); }
  set innerHTML(v) { this.textContent = ''; }
  appendChild(c) {
    if (c.frag) { for (const x of c.children.slice()) this.appendChild(x); return c; }
    if (c.parentNode) c.parentNode.removeChild(c);
    c.parentNode = this; this.children.push(c); return c; }
  removeChild(c) { const i = this.children.indexOf(c); if (i >= 0) this.children.splice(i, 1); c.parentNode = null; return c; }
  remove() { if (this.parentNode) this.parentNode.removeChild(this); }
  contains(o) { for (let n = o; n; n = n.parentNode) if (n === this) return true; return false; }
  closest(sel) { for (let n = this; n && n.nodeType === 1; n = n.parentNode) if (matches(n, sel)) return n; return null; }
  querySelectorAll(sel) { const out = [];
    const walk = n => { for (const c of n.children) { if (matches(c, sel)) out.push(c); walk(c); } };
    walk(this); return out; }
  querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
  addEventListener(t, f) { (this.ls[t] = this.ls[t] || []).push(f); }
  removeEventListener(t, f) { const a = this.ls[t] || [], i = a.indexOf(f); if (i >= 0) a.splice(i, 1); }
  click() { fire(this, 'click'); }
  focus() { doc.activeElement = this; }
  blur() { if (doc.activeElement === this) doc.activeElement = null; }
  getBoundingClientRect() { return {top: 0, bottom: 0, left: 0, right: 0, width: 0, height: 0}; }
  scrollIntoView() { this.revealed = (this.revealed || 0) + 1; }
  setPointerCapture() {} releasePointerCapture() {} select() {} setSelectionRange() {}
}
const win = new El('#window'); win.nodeType = 0;
const doc = new El('#document'); doc.nodeType = 9; doc.parentNode = win;
doc.hidden = false; doc.visibilityState = 'visible'; doc.activeElement = null;
doc.getElementById = id => { const walk = n => { for (const c of n.children) {
  if (c.id === id) return c; const r = walk(c); if (r) return r; } return null; }; return walk(doc); };
doc.createElement = t => new El(t);
doc.createDocumentFragment = () => { const f = new El('#fragment'); f.frag = true; f.nodeType = 11; return f; };
function build(node) { const el = new El(node.tag);
  for (const [k, v] of Object.entries(node.attrs)) el.setAttribute(k, v);
  el.txt = node.text || ''; for (const c of node.children) el.appendChild(build(c)); return el; }
for (const c of JSON.parse(fs.readFileSync(treePath, 'utf8')).children) doc.appendChild(build(c));

const clone = s => s == null ? null : JSON.parse(JSON.stringify(s));
const hist = {entries: [{state: null}], index: 0, left: false,
  get state() { return this.entries[this.index].state; },
  pushState(s) { this.entries.splice(this.index + 1); this.entries.push({state: clone(s)}); this.index++; },
  replaceState(s) { this.entries[this.index] = {state: clone(s)}; },
  go(n) { setT(() => { const i = this.index + n;
    if (i < 0) { this.left = true; return; }                       // Back off the page
    const j = Math.min(i, this.entries.length - 1); if (j === this.index) return;
    this.index = j; fire(win, 'popstate', {state: this.state}); }, 0); },
  back() { this.go(-1); }};

const sent = []; let sock = null;
const PC = {op: 0, state: {st: 'idle', lib_rev: 'r1', ver: '1.0'}, episodes: {},
  library: {rev: 'r1', total: 2, offset: 0, next_offset: null, sort: 'Recently added', items: [
    {k: 'c_0000000000000001', kind: 'show', title: 'Severance', sub: '2 seasons · Resume S02E04',
     st: 'ready', eps: 19, watched: 12, prog: true, play: 'Resume S02E04', over: 'Start S02E04 over'},
    {k: 'c_0000000000000002', kind: 'movie', title: 'Dune (2021)', sub: '2.1 GB · Resume 1:02:03',
     st: 'ready', eps: 1, watched: 0, prog: true, play: 'Resume 1:02:03', over: 'Start over'}]}};
PC.episodes.c_0000000000000001 = {k: 'c_0000000000000001', rev: 'e1', kind: 'show', title: 'Severance',
  sub: '2 seasons · Resume S02E04', play: {k: 'e_00000000000000a2', text: 'Resume S02E04', over: 'Start S02E04 over'},
  seasons: [{label: 'Season 2', st: 'ready', eps: [
    {k: 'e_00000000000000a1', ref: 'S02E03', label: 'S02E03 · Defiant Jazz', ready: true, watched: true},
    {k: 'e_00000000000000a2', ref: 'S02E04', label: 'S02E04 · Woe’s Hollow', ready: true, resume: 2280000}]}]};
const STARTS = ['play_item', 'play_ep', 'start_over', 'next', 'prev', 'play_continue', 'upnext_play'];
function deliver(m) { const s = sock;
  setT(() => { if (s === sock && s.onmessage) s.onmessage({data: JSON.stringify(m)}); }, 0); }
function pc(m) {
  if (m.t === 'hello') return deliver({t: 'welcome', ok: true, server: 'PC', caps: {jp: 1}});
  if (m.t === 'ping') return deliver({t: 'pong'});
  if (m.t !== 'jp') return;
  const r = {t: 'jp', cmd: m.cmd, id: m.id, ok: true};
  if (m.cmd === 'library') Object.assign(r, clone(PC.library));
  else if (m.cmd === 'episodes') Object.assign(r, clone(PC.episodes[m.k]));
  else if (STARTS.includes(m.cmd)) Object.assign(r, {queued: true, op: ++PC.op});
  else if (m.cmd === 'present') r.front = true;
  r.state = clone(PC.state);
  deliver(r); }
class FakeWS {
  constructor() { this.readyState = 0; sock = this;
    setT(() => { this.readyState = 1; if (this.onopen) this.onopen(); }, 0); }
  send(s) { const m = JSON.parse(s); sent.push(m); pc(m); }
  close() { this.readyState = 3; } }

const store = {jr_pin: '1234'};
const ctx = {document: doc, history: hist, console, Intl, Date: FakeDate,
  location: {protocol: 'http:', host: '127.0.0.1:9', hash: '', pathname: '/', search: ''},
  localStorage: {getItem: k => (k in store ? store[k] : null),
                 setItem: (k, v) => { store[k] = String(v); }, removeItem: k => { delete store[k]; }},
  WebSocket: FakeWS, setTimeout: setT, clearTimeout: clearT,
  setInterval: (f, ms) => setT(f, ms, true), clearInterval: clearT, confirm: () => true,
  addEventListener: (t, f) => win.addEventListener(t, f),
  removeEventListener: (t, f) => win.removeEventListener(t, f)};
ctx.window = ctx;
vm.createContext(ctx);
vm.runInContext(fs.readFileSync(pagePath, 'utf8'), ctx, {filename: 'page.js'});

const h = {PC, hist, sent, advance, $: id => doc.getElementById(id),
  tap(el) { if (!el) throw new Error('tap: no such element');
    fire(el, 'pointerdown'); fire(el, 'pointerup'); fire(el, 'click'); advance(0); },
  back() { hist.back(); advance(0); },
  cmds() { return sent.filter(m => m.t === 'jp' && m.cmd !== 'state').map(m => m.cmd); },
  frames(cmd) { return sent.filter(m => m.t === 'jp' && m.cmd === cmd); },
  shown(el) { for (let n = el; n && n.nodeType === 1; n = n.parentNode) if (n.cls.has('hidden')) return false; return true; },
  view() { return ['jpnow', 'jplib', 'jpeps'].filter(id => h.shown(h.$(id))).join(); },
  row(id) { return doc.querySelectorAll('.jprow').find(r => r.dataset.id === id) || null; },
  link(id) { const r = h.row(id); return r && r.querySelector('.jplink'); }};
advance(0);                           // open, hello, welcome
h.tap(h.$('jptab'));                  // the JawnPlay tab: first poll answered
const out = new Function('h', fs.readFileSync(scenPath, 'utf8'))(h);
process.stdout.write(JSON.stringify(out === undefined ? null : out));
"""


@unittest.skipUnless(shutil.which("node"), "node isn't installed")
class PageBehaviourTest(unittest.TestCase):
    """The browser tab's JawnPlay views, driven by taps (_PAGE_HARNESS)."""
    SHOW, MOVIE = "c_0000000000000001", "c_0000000000000002"
    EP_DONE, EP_RESUME = "e_00000000000000a1", "e_00000000000000a2"

    def drive(self, scenario):
        tree = _PageTree()
        tree.feed(web_remote.PAGE)
        script = re.search(r"<script>(.*)</script>", web_remote.PAGE, re.S).group(1)
        with tempfile.TemporaryDirectory(prefix="jr-page-") as d:
            paths = []
            for name, text in (("tree.json", json.dumps(tree.root)), ("page.js", script),
                               ("scenario.js", scenario), ("harness.js", _PAGE_HARNESS)):
                paths.append(os.path.join(d, name))
                with open(paths[-1], "w", encoding="utf-8") as f:
                    f.write(text)
            r = subprocess.run(["node", paths[3], *paths[:3]], capture_output=True,
                               text=True, encoding="utf-8", timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)

    def test_the_harness_reaches_now_playing(self):
        self.assertEqual(self.drive("return [h.view(), h.cmds()];"), ["jpnow", []])

    def test_start_over_in_the_library_takes_a_second_tap(self):
        out = self.drive("""
            h.tap(h.$('jpnavlib'));
            const r = {view: h.view()};
            h.tap(h.link('%s'));
            r.one = {cmds: h.cmds(), link: h.link('%s').textContent, line: h.$('jpline').textContent,
                     view: h.view()};
            h.advance(1500);                  // polls go on; still armed
            h.tap(h.link('%s'));
            r.two = {sent: h.frames('start_over').map(m => m.k), view: h.view()};
            return r;
        """ % (self.MOVIE, self.MOVIE, self.MOVIE))
        self.assertEqual(out["view"], "jplib")
        self.assertEqual(out["one"]["cmds"], ["library"])          # nothing started
        self.assertEqual(out["one"]["link"], "Tap again")
        self.assertIn("Tap again", out["one"]["line"])
        self.assertEqual(out["one"]["view"], "jplib")
        self.assertEqual(out["two"], {"sent": [self.MOVIE], "view": "jpnow"})

    def test_an_armed_start_over_lapses(self):
        out = self.drive("""
            h.tap(h.$('jpnavlib'));
            h.tap(h.link('%s'));
            h.advance(4100);
            const r = {link: h.link('%s').textContent};
            h.tap(h.link('%s'));              // arms again, sends nothing
            r.cmds = h.cmds();
            return r;
        """ % (self.MOVIE, self.MOVIE, self.MOVIE))
        self.assertEqual(out, {"link": "Start over", "cmds": ["library"]})

    def test_a_row_tap_disarms_and_plays_and_never_starts_over(self):
        out = self.drive("""
            h.tap(h.$('jpnavlib'));
            h.tap(h.link('%s'));              // the film's Start over: armed
            h.tap(h.row('%s'));               // the show: its episodes
            const r = {view: h.view()};
            h.tap(h.link('%s'));              // the episode's own Start over: armed
            r.armed = h.link('%s').textContent;
            h.tap(h.row('%s').querySelector('.jpmain'));     // the row itself resumes
            r.cmds = h.cmds();
            r.play = h.frames('play_ep').map(m => m.k);
            return r;
        """ % (self.MOVIE, self.SHOW, self.EP_RESUME, self.EP_RESUME, self.EP_RESUME))
        self.assertEqual(out["view"], "jpeps")
        self.assertEqual(out["armed"], "Tap again")
        self.assertEqual(out["cmds"], ["library", "episodes", "play_ep"])
        self.assertEqual(out["play"], [self.EP_RESUME])

    def test_start_over_on_an_episode_takes_a_second_tap(self):
        out = self.drive("""
            h.tap(h.$('jpnavlib'));
            h.tap(h.row('%s'));
            h.tap(h.link('%s'));
            const r = {one: h.frames('start_over').length};
            h.tap(h.link('%s'));
            r.two = h.frames('start_over').map(m => m.k);
            r.done = h.link('%s');            // only rows with a resume point have one
            return r;
        """ % (self.SHOW, self.EP_RESUME, self.EP_RESUME, self.EP_DONE))
        self.assertEqual(out, {"one": 0, "two": [self.EP_RESUME], "done": None})

    def test_back_goes_up_a_view_instead_of_leaving_the_page(self):
        out = self.drive("""
            const r = {};
            h.tap(h.$('jpnavlib')); h.tap(h.row('%s'));
            r.deep = [h.view(), h.hist.index];
            h.back(); r.up1 = [h.view(), h.hist.index];
            h.back(); r.up2 = [h.view(), h.hist.index, h.hist.left];
            h.tap(h.$('jpnavlib')); h.tap(h.row('%s'));
            h.tap(h.$('jpepback')); r.link = [h.view(), h.hist.index];
            h.tap(h.$('jpnavnow')); r.nav = [h.view(), h.hist.index];
            return r;
        """ % (self.SHOW, self.SHOW))
        self.assertEqual(out["deep"], ["jpeps", 2])
        self.assertEqual(out["up1"], ["jplib", 1])
        self.assertEqual(out["up2"], ["jpnow", 0, False])     # still on the page
        self.assertEqual(out["link"], ["jplib", 1])
        self.assertEqual(out["nav"], ["jpnow", 0])

    def test_another_tab_takes_the_back_entries_and_brings_them_back(self):
        out = self.drive("""
            h.tap(h.$('jpnavlib'));
            const media = h.$('jptab').parentNode.querySelector('[data-tab=media]');
            h.tap(media);
            const r = {away: h.hist.index};
            h.tap(h.$('jptab'));
            r.back = [h.view(), h.hist.index];
            h.back(); r.up = [h.view(), h.hist.index];
            return r;
        """)
        self.assertEqual(out, {"away": 0, "back": ["jplib", 1], "up": ["jpnow", 0]})

    def test_each_toolbar_shows_in_its_own_view_only(self):
        out = self.drive("""
            const bars = () => ['jpnav', 'jplibtools', 'jpepnav'].filter(id => h.shown(h.$(id))).join();
            const r = [bars()];
            h.tap(h.$('jpnavlib')); r.push(bars());
            h.tap(h.row('%s')); r.push(bars());
            return r;
        """ % self.SHOW)
        self.assertEqual(out, ["jpnav", "jpnav,jplibtools", "jpnav,jpepnav"])


if __name__ == "__main__":
    unittest.main()
