"""
Launch apps, files, or URLs on Windows for the phone's quick-launch remote.

Uses the shell's default "open" handler (ShellExecute, like double-clicking), so
a single target string covers web URLs (https://...), protocol URIs (spotify:,
steam:), document paths, and apps registered under the Windows "App Paths" key
or on PATH (vlc.exe, kodi.exe, notepad, ...). A target that can't be opened
(e.g. an app that isn't installed) just returns False -- no "Windows cannot
find" dialog is left on the PC.

ShellExecute can wait on the PC itself: an exe that came from the internet
(a portable zip extracted with Explorer) gets Windows' "Open File - Security
Warning" or SmartScreen prompt, and the call returns only once someone answers
it. The server's connection loop therefore uses start(), which runs launch() on
its own thread, so mouse and keyboard input keep flowing meanwhile (after a
short hold that keeps the frames following a launch in order; see
server.Handler._hold_for_launch).

Zero external dependencies. The phone sends the target; the curated app list
lives in the app, so it can grow without anyone reinstalling this server.
"""
import os
import re
import shutil
import threading
import time

ERROR_CANCELLED = 1223  # the user said no to a prompt ShellExecute showed

# What ShellExecute reports when it could not find the target at all. Only then
# is a program on PATH worth a second try (see launch()).
_NOT_FOUND = (
    2,     # ERROR_FILE_NOT_FOUND
    3,     # ERROR_PATH_NOT_FOUND
    1155,  # ERROR_NO_ASSOCIATION
)

# Starts still running at once (each may be waiting on a prompt at the PC).
# Past this, a further tap starts nothing: a stuck repeat or a burst of taps
# must not pile up threads or prompts.
MAX_PENDING = 4

# A start still running after this many seconds is waiting on someone at the
# PC (a prompt nobody has answered, a drive that won't wake). It stops counting
# toward MAX_PENDING, so a few of those can't refuse every later launch, from
# every phone and browser, until someone answers them. Tapping that same
# target again is still refused (see start()).
PENDING_COUNTS_FOR = 10.0

_clock = time.monotonic
_pending_lock = threading.Lock()
_pending = {}  # target key -> when its still-running start began (_clock())

# "scheme:" of a URL or protocol URI. Two or more characters, so a drive
# letter ("C:\...") is not one.
_URI = re.compile(r"[A-Za-z][A-Za-z0-9+.\-]+:")


def _clean(target):
    # Also drops the quotes Explorer's "Copy as path" puts around a path.
    return str(target).strip().strip('"').strip()


def _key(target):
    """Which starts count as the same target. Paths compare the way Windows
    does (any case, / and \\ alike). A URL or protocol URI compares exactly:
    its path and query are case-sensitive (video and track IDs)."""
    if _URI.match(target):
        return target
    return os.path.normcase(target)


def _same_path(a, b):
    try:
        return os.path.normcase(os.path.abspath(a)) == \
            os.path.normcase(os.path.abspath(b))
    except (TypeError, ValueError):
        return False


def launch(target):
    """Open a URL / protocol / file / app. Returns True if something was
    started, False if it couldn't be found / opened. Can block while the PC
    shows a security prompt; see start()."""
    target = _clean(target)
    if not target:
        return False
    # 1) Shell "open" verb: handles http(s) URLs, protocol URIs, file paths and
    #    App Paths / PATH names exactly like double-clicking them. It fails
    #    silently (OSError) rather than showing an error dialog.
    try:
        os.startfile(target)  # noqa: S606 - intentional shell open (Windows only)
        return True
    except OSError as e:
        # Only a name the shell couldn't find is worth looking up on PATH.
        # Any other error came from the file the shell did find: a prompt the
        # user cancelled (ERROR_CANCELLED), access denied, blocked by policy
        # or Smart App Control. Opening that file again by its full path would
        # only be refused, or prompt, a second time.
        if getattr(e, "winerror", None) not in _NOT_FOUND:
            return False
    except ValueError:
        pass
    # 2) Fallback: a program on PATH that the shell didn't resolve by name.
    #    Not when that is the target itself (an absolute path comes back from
    #    shutil.which unchanged): that would only ask the same thing again.
    try:
        exe = shutil.which(target)
        if exe and not _same_path(exe, target):
            os.startfile(exe)  # noqa: S606
            return True
    except (OSError, ValueError):
        pass
    return False


def start(target, done=None):
    """Run launch(target) on its own thread and return at once.

    Returns "started", or why nothing was started: "empty", "already" (the same
    target is still starting, e.g. waiting on a prompt at the PC) or "busy"
    (MAX_PENDING starts began in the last PENDING_COUNTS_FOR seconds and are
    still running). done(target, ok), if given, is called from that thread
    with launch()'s result once it returns."""
    target = _clean(target)
    if not target:
        return "empty"
    key = _key(target)
    with _pending_lock:
        if key in _pending:
            return "already"
        now = _clock()
        recent = sum(1 for began in _pending.values()
                     if now - began < PENDING_COUNTS_FOR)
        if recent >= MAX_PENDING:
            return "busy"
        _pending[key] = now

    def run():
        ok = False
        try:
            ok = launch(target)
        except Exception:  # a bug must not leave the target marked pending
            ok = False
        finally:
            with _pending_lock:
                _pending.pop(key, None)
        if done is not None:
            try:
                done(target, ok)
            except Exception:
                pass

    try:
        threading.Thread(target=run, name="launch", daemon=True).start()
    except RuntimeError:  # can't start a thread: start nothing, leave no trace
        with _pending_lock:
            _pending.pop(key, None)
        return "busy"
    return "started"
