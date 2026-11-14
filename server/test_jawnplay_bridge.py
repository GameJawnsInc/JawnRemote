"""
Tests for the JawnPlay bridge (jawnplay_bridge.py) and its jp plumbing in
server.py and web_remote.py.

  py -m unittest -v test_jawnplay_bridge

Every OS lookup the bridge makes (jp.OS_HOOKS) is patched: the dev PC may
really run JawnPlay, so an unpatched pipe listing would report "old" and an
unpatched launch could start it. JawnPlay itself is a fake listener on
127.0.0.1:0, LOCALAPPDATA is a temp dir, and the server binds 127.0.0.1:0.
"""
import base64
import hashlib
import io
import json
import os
import shutil
import socket
import struct
import tempfile
import threading
import time
import unittest
from unittest import mock

import jawnplay_bridge as jp
import server as srv
import web_remote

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


if __name__ == "__main__":
    unittest.main()
