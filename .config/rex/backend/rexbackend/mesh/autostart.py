"""Starting Mesh at login: a LaunchAgent on macOS, a systemd user unit on Linux, and the entry that both run.

Every file is built by a pure function. The classes apply them through a runner, a function that takes the
argument list of launchctl, systemctl or loginctl and returns a Result, so that tests never touch the real services.
Nothing here starts or stops a daemon that already runs: the login entry finds its socket served and leaves.
"""
import asyncio
import os
import plistlib
import pwd
import re
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import NamedTuple

from .. import settings
from . import MeshError

LABEL = "org.dotfiles.mesh"
UNIT = "mesh.service"
# Seconds the login entry waits for Rex, and between two tries.
WAIT = 120
RETRY = 2
# Seconds the service manager waits before it restarts an entry that failed.
THROTTLE = 30
SUPPORT = "Mesh starts at login on macOS and on Linux with systemd."


class Result(NamedTuple):
    code: int
    out: str
    err: str


def execute(argv):
    """Run one program without a shell. A program that is missing or hangs is a failure, not an exception."""
    try:
        done = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return Result(127, "", f"{argv[0]} did not run")
    return Result(done.returncode, done.stdout, done.stderr)


def shown(path, home):
    path = str(path)
    return "~" + path[len(str(home)):] if path.startswith(str(home) + os.sep) else path


def problem(result):
    """What a failed command said, as one short line."""
    lines = [line.strip() for line in (result.err or result.out).splitlines() if line.strip()]
    return (lines[-1][:200] if lines else f"exit code {result.code}")


def launch_command():
    from . import COMMAND
    return [sys.executable, *COMMAND, "daemon", "--login"]


def word(value, dollar=True):
    """One word of a systemd line. Quoted when it needs it, with the characters that systemd expands doubled."""
    if any(c in value for c in "\n\r\0"):
        raise MeshError("A path with a line break cannot go into a systemd unit.")
    if re.fullmatch(r"[A-Za-z0-9_@+=:,./-]+", value):
        return value
    value = value.replace("\\", "\\\\").replace('"', '\\"').replace("%", "%%")
    return '"' + (value.replace("$", "$$") if dollar else value) + '"'


def unit_text(command, path_env):
    """The systemd user unit. KillMode=process keeps what the entry starts, such as a Rex server that it had to
    bring up, from ending with the daemon."""
    return "\n".join((
        "[Unit]",
        "Description=Mesh: messages and interfaces between agents and computers",
        "",
        "[Service]",
        "Type=simple",
        "ExecStart=" + " ".join(word(part) for part in command),
        "Environment=" + word("PATH=" + path_env, dollar=False),
        "Restart=on-failure",
        f"RestartSec={THROTTLE}",
        "KillMode=process",
        "",
        "[Install]",
        "WantedBy=default.target",
        "")).encode()


def plist_bytes(command, path_env, logs):
    """The LaunchAgent. It restarts the entry only after a failure, so a clean stop stays stopped until next login."""
    return plistlib.dumps({
        "Label": LABEL,
        "ProgramArguments": list(command),
        "RunAtLoad": True,
        "KeepAlive": {"SuccessfulExit": False},
        "ThrottleInterval": THROTTLE,
        "ProcessType": "Background",
        # A Rex server that the entry had to start must outlive the daemon.
        "AbandonProcessGroup": True,
        "EnvironmentVariables": {"PATH": path_env},
        "StandardOutPath": str(Path(logs) / "login.log"),
        "StandardErrorPath": str(Path(logs) / "login.log"),
    })


def write(path, data):
    """Put the file in place in one step, and say whether it changed. A link at the path is replaced, not followed."""
    if path.is_file() and not path.is_symlink() and path.read_bytes() == data:
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    handle, draft = tempfile.mkstemp(dir=path.parent, prefix=path.name + ".")
    try:
        with os.fdopen(handle, "wb") as out:
            out.write(data)
        os.chmod(draft, 0o644)
        os.replace(draft, path)
    except BaseException:
        Path(draft).unlink(missing_ok=True)
        raise
    return True


def env_of(text):
    return dict(line.split("=", 1) for line in text.splitlines() if "=" in line)


class Item:
    """One way of starting at login. A subclass says what file it writes and how its manager is asked."""
    kind = ""
    linger = False

    def __init__(self, home=None, run=execute, command=None, path_env=None, logs=None):
        self.home, self.run = Path(home) if home else Path.home(), run
        self.command, self.path_env, self.logs = command, path_env, logs

    def fail(self, what, result):
        raise MeshError(f"{what} failed: {problem(result)}.")

    def status(self):
        ready, why = self.ready()
        base = {"supported": ready, "platform": self.kind, "file": shown(self.file, self.home),
                "installed": self.file.is_file()}
        if not ready:
            return {**base, "state": "unsupported", "enabled": False, "running": False, "reason": why}
        enabled, running = self.query(base["installed"])
        return {**base, "state": "enabled" if enabled else "disabled", "enabled": enabled, "running": running,
                "current": base["installed"] and self.file.read_bytes() == self.content(), **self.extra()}

    def extra(self):
        return {}

    def refuse(self, ready, why):
        if not ready:
            raise MeshError(f"Mesh cannot start at login here: {why}")


class Launchd(Item):
    kind = "macos"

    def __init__(self, *args, uid=None, account=None, **options):
        super().__init__(*args, **options)
        self.uid = os.getuid() if uid is None else uid
        self.account = account
        self.domain = f"gui/{self.uid}"
        self.target = f"{self.domain}/{LABEL}"

    @property
    def file(self):
        return self.home / "Library/LaunchAgents" / f"{LABEL}.plist"

    def content(self):
        if self.logs is None:
            from .service import location
            self.logs = location()[0]
        return plist_bytes(self.command or launch_command(), self.path_env or search(), self.logs)

    def ready(self):
        home = self.account if self.account is not None else Path(pwd.getpwuid(self.uid).pw_dir)
        if home.resolve() != self.home.resolve():
            return False, "HOME is not this account's home folder, so a login item would belong to another one."
        if self.run(["launchctl", "print", self.domain]).code:
            return False, f"launchd has no login session for {self.domain} here."
        return True, ""

    def query(self, installed):
        found = self.run(["launchctl", "print", self.target])
        loaded = found.code == 0
        return (installed and loaded), loaded and bool(re.search(r"^\s*state = running$", found.out, re.M))

    def on(self, linger):
        if linger:
            raise MeshError("--linger is for Linux. A LaunchAgent starts at login only.")
        self.refuse(*self.ready())
        did = []
        if write(self.file, self.content()):
            did.append(f"wrote {shown(self.file, self.home)}")
        if self.run(["launchctl", "print", self.target]).code:
            first = self.run(["launchctl", "bootstrap", self.domain, str(self.file)])
            if first.code:
                second = self.run(["launchctl", "load", str(self.file)])
                if second.code:
                    self.fail("launchctl bootstrap", first)
            did.append("loaded it into launchd")
        elif did:
            did.append("a running login item picks it up at the next login")
        return did

    def off(self, linger):
        if linger:
            raise MeshError("--linger is for Linux. A LaunchAgent starts at login only.")
        did = []
        ready, why = self.ready()
        loaded = ready and self.run(["launchctl", "print", self.target]).code == 0
        if not ready and self.file.exists():
            self.refuse(ready, why)
        if loaded:
            first = self.run(["launchctl", "bootout", self.target])
            if first.code and self.run(["launchctl", "unload", str(self.file)]).code:
                self.fail("launchctl bootout", first)
            did.append("unloaded it from launchd")
        if self.file.exists() or self.file.is_symlink():
            self.file.unlink()
            did.append(f"removed {shown(self.file, self.home)}")
        return did


class Systemd(Item):
    kind = "linux"
    linger = True

    @property
    def file(self):
        return self.home / ".config/systemd/user" / UNIT

    def content(self):
        return unit_text(self.command or launch_command(), self.path_env or search())

    def ready(self):
        shown_env = self.run(["systemctl", "--user", "show-environment"])
        if shown_env.code:
            return False, "systemd has no user session here."
        home = env_of(shown_env.out).get("HOME")
        if not home or Path(home).resolve() != self.home.resolve():
            return False, "The systemd user session belongs to another home folder than this one."
        return True, ""

    def query(self, installed):
        if not installed:
            return False, False
        enabled = self.run(["systemctl", "--user", "is-enabled", UNIT]).out.strip() == "enabled"
        active = self.run(["systemctl", "--user", "is-active", UNIT]).out.strip() == "active"
        return enabled, active

    def lingering(self):
        found = self.run(["loginctl", "show-user", str(os.getuid()), "--property=Linger"])
        return found.code == 0 and found.out.strip() == "Linger=yes"

    def extra(self):
        return {"linger": self.lingering()}

    def systemctl(self, *args):
        result = self.run(["systemctl", "--user", *args])
        if result.code:
            self.fail("systemctl " + " ".join(args), result)

    def on(self, linger):
        self.refuse(*self.ready())
        did, installed = [], self.file.is_file()
        if write(self.file, self.content()):
            did.append(f"wrote {shown(self.file, self.home)}")
            self.systemctl("daemon-reload")
        if not (installed and self.query(True)[0]):
            self.systemctl("enable", "--now", UNIT)
            did.append(f"enabled {UNIT}")
        elif did:
            did.append("a running unit picks it up at the next start")
        if linger and not self.lingering():
            result = self.run(["loginctl", "enable-linger"])
            if result.code:
                self.fail("loginctl enable-linger", result)
            did.append("enabled lingering, so it starts at boot")
        return did

    def off(self, linger):
        did = []
        if self.file.exists() or self.file.is_symlink():
            self.refuse(*self.ready())
            self.systemctl("disable", "--now", UNIT)
            self.file.unlink()
            self.systemctl("daemon-reload")
            did.append(f"disabled {UNIT} and removed {shown(self.file, self.home)}")
        if linger and self.ready()[0] and self.lingering():
            result = self.run(["loginctl", "disable-linger"])
            if result.code:
                self.fail("loginctl disable-linger", result)
            did.append("disabled lingering")
        return did


# The system's own folders. A login item takes nothing from the session that installed it, so that the file is the same
# whoever writes it and the PATH it holds is one that a fresh login has.
SYSTEM_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"


def search():
    from .service import search_path
    return search_path(SYSTEM_PATH)


def choose(platform=None, **options):
    """The way to start at login on this computer, or None."""
    platform = platform or sys.platform
    if platform == "darwin":
        return Launchd(**options)
    if platform.startswith("linux"):
        return Systemd(**options)
    return None


def unsupported(platform=None):
    return {"supported": False, "state": "unsupported", "platform": platform or sys.platform, "installed": False,
            "enabled": False, "running": False, "reason": SUPPORT}


def configured():
    """What mesh.autostart in config.yaml asks for. The installer applies it."""
    value = settings.get("mesh.autostart", True)
    return value if isinstance(value, bool) else True


def run(action, linger=False, item=None, platform=None):
    """mesh autostart status, on or off."""
    item = item or choose(platform)
    if action == "status":
        return {**(item.status() if item else unsupported(platform)), "configured": configured()}
    if item is None:
        raise MeshError(SUPPORT)
    if linger and not item.linger:
        raise MeshError("--linger is for Linux. A LaunchAgent starts at login only.")
    did = item.on(linger) if action == "on" else item.off(linger)
    if action == "on":
        summary = "Mesh starts at login." if did else "Mesh already starts at login."
    else:
        summary = "Mesh no longer starts at login." if did else "Mesh did not start at login."
    return {**item.status(), "changed": bool(did), "did": did, "summary": summary}


def brief(item=None):
    """The state for mesh status, or None where this computer cannot start Mesh at login."""
    item = item or choose()
    try:
        state = item.status() if item else None
    except (MeshError, OSError):
        return None
    return state["state"] if state and state["supported"] else None


def served(path, seconds=0.0):
    """Whether a daemon answers on the socket, trying again for a while."""
    from .service import connect
    end = time.monotonic() + seconds
    while True:
        client = connect(path)
        if client:
            client.close()
            return True
        if time.monotonic() >= end:
            return False
        time.sleep(0.1)


def wait_for_rex(start=subprocess.run, sleep=time.sleep, clock=time.monotonic):
    """Bring Rex up as every rex command does, and wait for it. The daemon itself never starts Rex."""
    deadline = clock() + WAIT
    while True:
        try:
            ready = start(["rex", "--timeout", "10s", "whoami", "--json"], stdin=subprocess.DEVNULL,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                          timeout=max(5, min(30, deadline - clock()))).returncode == 0
        except (OSError, subprocess.SubprocessError):
            ready = False
        if ready:
            return
        if clock() + RETRY > deadline:
            raise MeshError(f"Rex did not come up within {WAIT:g} seconds. Check rex whoami.")
        sleep(RETRY)


def login(home, path, backend, serve):
    """What the login item runs: the daemon in the foreground, where the service manager can watch it.
    Exits at once when a daemon already serves the socket, and with an error when Rex never came."""
    if served(path):
        return None
    # A stop by the service manager, before the daemon listens for it, is a clean one.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    wait_for_rex()
    if served(path):
        return None
    # Starting at login is an explicit start.
    (home / "stopped").unlink(missing_ok=True)
    try:
        return asyncio.run(serve(home, path, backend))
    except MeshError:
        # Another start won the race for the daemon lock.
        if served(path, 5):
            return None
        raise
