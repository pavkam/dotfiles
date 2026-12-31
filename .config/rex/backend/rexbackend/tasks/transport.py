"""Boards reached over SSH: the repository of a plain ssh pane (protocol 2), and one Tasks master that holds every
shared board (protocol 3). The far side runs this same backend, shipped by SHA. Boards on other computers of the mesh
are in remote.py."""
import base64
import hashlib
import os
import re
import shlex
import shutil
import tempfile
import zipfile

from . import jsonx, repository, system
from .values import fail, is_int

PROTOCOL = 2
MASTER_PROTOCOL = 3
REMOTE_ENV = 'export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"; '
SSH_OPTIONS = ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=5",
               "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2"]


def check(condition, message):
    if not condition:
        fail(message)
    return condition


def alias(name):
    check(isinstance(name, str) and len(name) <= 128 and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.\-]*", name),
          "Expected an SSH host alias containing letters, digits, dots, underscores or hyphens")
    return name


def hostname():
    name = system.hostname()
    check(name, "Cannot read this host's name")
    return re.match(r"[^.\s]*", name).group()


def config_path():
    return (os.environ.get("XDG_CONFIG_HOME") or os.environ["HOME"] + "/.config") + "/rex/task-boards.json"


def settings(origin=None):
    text = system.read(config_path())
    if text is None:
        return {"origin": alias(origin or hostname().lower())}
    config = jsonx.decode(text)
    check(isinstance(config, dict), "Invalid rex/task-boards.json")
    alias(config.get("origin"))
    if config.get("ssh_config"):
        check(isinstance(config["ssh_config"], str) and system.expand(config["ssh_config"]).startswith("/"),
              "ssh_config must be an absolute path or start with ~/")
    return config


# The backend this process runs from, shipped to the far side once by SHA.
_blob = None


def entry():
    import rexbackend
    return os.path.dirname(os.path.dirname(os.path.abspath(rexbackend.__file__)))


def blob():
    """(sha, bytes, boot source) of the zipapp to ship."""
    global _blob
    if _blob is None:
        here = entry()
        if os.path.isfile(here):
            data = system.read(here)
            with zipfile.ZipFile(here) as archive:
                boot = archive.read("boot.py").decode("utf-8")
        else:
            import importlib.util
            spec = importlib.util.spec_from_file_location("rex_backend_build", os.path.join(here, "build.py"))
            build = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(build)
            data = build.archive()
            boot = system.read_text(os.path.join(here, "boot.py"))
        _blob = (hashlib.sha256(data).hexdigest(), data, boot)
    return _blob


NO_PYTHON = "rex: python3 is not installed on this computer"


def backend_command(words):
    """The remote shell command that runs the shipped backend with words. It
    names a missing python3 itself, before exec fails: an exit 127 can also
    come from a program that has run."""
    sha, _, boot = blob()
    check = "command -v python3 >/dev/null || echo " + shlex.quote(NO_PYTHON) + " >&2; "
    return REMOTE_ENV + check + "exec " + " ".join(shlex.quote(w) for w in ["python3", "-c", boot, sha] + list(words))


def ssh_argv(dest, command, config=None, log=None):
    args = ["ssh"]
    if log:
        # fate() needs every error line. The user's config could hide some.
        args += ["-E", log, "-o", "LogLevel=ERROR"]
    if config and config.get("ssh_config"):
        args += ["-F", system.expand(config["ssh_config"])]
    return args + SSH_OPTIONS + ["--", dest, command]


# What ssh says when it never got a session, and what it may add to that. Any
# other line leaves it open: a shared connection can fail after it has handed
# the command over, and the new connection that ssh tries then can fail too.
NO_SESSION = re.compile(rb"ssh: connect to host \S+ port \d+: .+|ssh: Could not resolve hostname .+"
                        rb"|\S+: Permission denied \([a-z0-9,-]+\)\.|Host key verification failed\."
                        rb"|Received disconnect from .+: Too many authentication failures")
BESIDE = re.compile(rb"No \S+ host key is known for .+ and you have requested strict checking\.|Disconnected from .+")

# What became of a command, where that is certain.
MISSING = "missing"  # boot.py ran and did not find the backend
UNSENT = "unsent"    # nothing of it ran


def _lines(data):
    return [line.strip() for line in data.splitlines() if line.strip()]


def fate(code, out, own, far):
    """MISSING, UNSENT or None. own is what the local ssh said itself, apart
    from far, which the other computer can fill with anything. Each needs its
    exit code, its own words and an empty stdout. No exit code is proof alone."""
    if out:
        return None
    if code == 75 and _lines(far)[-1:] == [b"rex-backend-missing"]:
        return MISSING
    if code == 127 and NO_PYTHON.encode() in _lines(far):
        return UNSENT
    said = _lines(own)
    if (code == 255 and any(NO_SESSION.fullmatch(line) for line in said)
            and all(NO_SESSION.fullmatch(line) or BESIDE.fullmatch(line) for line in said)):
        return UNSENT
    return None


def ssh_result(dest, command, config, data, timeout):
    """((ok, code, stdout, stderr), fate) of one command."""
    if not shutil.which("ssh"):
        return (False, None, b"", b"ssh is not installed here"), UNSENT
    try:
        folder = tempfile.mkdtemp(prefix="rex-tasks-")
    except OSError:
        folder = None
    try:
        log = folder and os.path.join(folder, "ssh")
        ok, code, out, err = system.run_result(ssh_argv(dest, command, config, log), data, timeout)
        own = log and system.read(log) or b""
    finally:
        if folder:
            shutil.rmtree(folder, ignore_errors=True)
    far = err or b""
    return (ok, code, out, own + far), fate(code, out, own, far)


def remote_backend(dest, words, data=None, config=None, timeout=25):
    """((ok, code, stdout, stderr), unsent) of the backend on dest, installing
    it once. unsent: words surely never ran there."""
    command = backend_command(words)
    result, end = ssh_result(dest, command, config, data, timeout)
    if end == MISSING:
        sha, payload, boot = blob()
        install = REMOTE_ENV + "exec " + " ".join(shlex.quote(w) for w in ["python3", "-c", boot, sha, "--install"])
        installed, _ = ssh_result(dest, install, config, base64.b64encode(payload), 60)
        if not installed[0]:
            return installed, True
        result, end = ssh_result(dest, command, config, data, timeout)
    return result, end is not None


def _text(data):
    return (data or b"").decode("utf-8", "replace").rstrip()


def notify(block, message):
    """Type a notice into the pane of an agent on this computer. None when nobody knows whether it arrived."""
    try:
        out, _ = system.run(["rex", "do", "-b", block, "task_message", "--args", "-", "--json"],
                            jsonx.encode({"message": message}))
        result = jsonx.decode(out) if out is not None else None
    except Exception:
        return None
    if not isinstance(result, dict):
        return None
    return "held" if result.get("status") == "held" else result.get("queued") is True


QUALIFIED = ("block_id", "owner_block", "coordinator_block")


def qualify(row, host):
    items = row.items() if isinstance(row, dict) else enumerate(row)
    for key, value in list(items):
        if isinstance(row, dict) and key in QUALIFIED:
            if system.block(value):
                row[key] = value + "@" + host
            elif isinstance(value, (dict, list)):
                sides = value.items() if isinstance(value, dict) else enumerate(value)
                for side, block in list(sides):
                    if system.block(block):
                        value[side] = block + "@" + host
        elif isinstance(value, (dict, list)):
            qualify(value, host)


def wait_time(request):
    wait = request.get("timeout")
    if wait is None:
        wait = 15 if request.get("op") == "wait" else 0
    check(is_int(wait) and 0 <= wait <= 60, "timeout must be 0 through 60 seconds")
    return wait


def ssh_timeout(request):
    # A pane or master can spend 12 seconds waiting for the board lock.
    # Leave time to read it and return before the viewer's own deadline.
    extra = 16 if request.get("op") in ("screen", "get", "show") else 12
    return wait_time(request) + extra


def forward_pane(target, block, agent, request, viewer, pane):
    """A board in the repository a plain ssh pane is in. target comes from the
    Rex action: the path there, a host label, and the argv (the pane's ssh
    options) that runs this backend's tasks --stdio there."""
    check(isinstance(target.get("path"), str) and target["path"].startswith("/"), "Expected a remote repository path")
    command = target.get("command")
    check(isinstance(command, list) and command and command[0] == "ssh", "Expected an ssh command")
    check(system.block(block), "Remote requests need the calling pane's full Rex block ID")
    host = target.get("host")
    check(isinstance(host, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.:\-]*", host), "Invalid SSH host label")
    request["repository"] = target["path"]
    request.pop("directory", None)
    envelope = {"protocol": PROTOCOL, "origin": settings()["origin"], "block": block, "agent": agent,
                "request": request, "pane_name": pane}
    ok, _, out, err = system.run_result(command, jsonx.encode(envelope), ssh_timeout(request))
    check(ok, "SSH to " + host + " failed. Check the board before retrying a write. " + _text(err))
    try:
        reply = jsonx.decode(out)
    except jsonx.Error:
        reply = None
    check(isinstance(reply, dict), "Invalid Tasks reply from " + host + ".")
    check(reply.get("protocol") == PROTOCOL, "Incompatible Tasks protocol on " + host)
    check(not reply.get("error"), reply.get("error"))
    check(isinstance(reply.get("result"), dict), "Incomplete Tasks reply from " + host)
    qualify(reply["result"], host)
    if viewer:
        reply["result"]["route"] = {"origin": hostname(), "host": host, "pane": True}
    return reply["result"]


def receive(e, run):
    check(isinstance(e, dict) and e.get("protocol") in (1, PROTOCOL, MASTER_PROTOCOL),
          "Unsupported Tasks transport protocol")
    if e.get("protocol") == MASTER_PROTOCOL and isinstance(e.get("request"), dict):
        e["request"]["repository"] = board_for(e.get("identity"), e["request"].get("repository"))
    check(system.block(e.get("block")), "Remote requests need a full originating Rex block ID")
    request = e.get("request")
    check(isinstance(request, dict) and request.get("board") is None, "A peer request must target this authority directly")
    check(isinstance(request.get("repository"), str) and request["repository"] != "",
          "Set the authority repository on the calling host")
    return run(e["block"] + "@" + alias(e.get("origin")), e.get("agent"), request, e.get("pane_name") or "")


def state_dir():
    return (os.environ.get("XDG_STATE_HOME") or os.environ["HOME"] + "/.local/state") + "/rex/tasks"


def data_dir():
    return (os.environ.get("XDG_DATA_HOME") or os.environ["HOME"] + "/.local/share") + "/rex/tasks"


def destination(value):
    """An ssh destination: alias, [user@]host, or ssh://[user@]host[:port]."""
    if not isinstance(value, str) or len(value) > 255:
        return None
    if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.@\-]*", value):
        return value
    if re.fullmatch(r"ssh://[A-Za-z0-9][A-Za-z0-9_.\-]*@?[A-Za-z0-9_.\-]*:?\d*", value) and not value.endswith(":"):
        return value
    return None


def master():
    """{dest, label, via} of the Tasks master or None. REX_TASKS_MASTER wins,
    then "master" in the private task-boards.json, then discovery."""
    env = os.environ.get("REX_TASKS_MASTER")
    if env:
        return {"dest": check(destination(env), "Invalid REX_TASKS_MASTER"), "label": env, "via": "env"}
    text = system.read(config_path())
    if text is not None:
        try:
            config = jsonx.decode(text)
        except jsonx.Error:
            config = None
        if isinstance(config, dict) and config.get("master"):
            return {"dest": check(destination(config["master"]), "Invalid master in rex/task-boards.json"),
                    "label": config["master"], "via": "config", "config": config}
    from . import discovery
    try:
        found, _ = discovery.discover_master()
    except Exception:
        found = None
    if isinstance(found, dict) and destination(found.get("dest")):
        return found
    return None


def is_master(found):
    if not found:
        return True
    name = re.sub(r"^ssh://", "", found.get("dest") or "")
    name = re.sub(r"^.*@", "", re.sub(r":\d+$", "", name)).lower()
    return name in ("self", "localhost", hostname().lower(), (settings().get("origin") or "").lower())


def sync_path():
    return state_dir() + "/master-sync.json"


def remember_sync(key):
    try:
        data = jsonx.decode(system.read(sync_path()) or b"{}")
    except jsonx.Error:
        data = {}
    if not isinstance(data, dict):
        data = {}
    data[key] = system.utc_seconds()
    try:
        system.mkdir(state_dir())
        system.atomic(sync_path(), jsonx.encode(data))
    except OSError:
        pass


def last_sync(key):
    try:
        data = jsonx.decode(system.read(sync_path()) or b"{}")
    except jsonx.Error:
        return None
    return data.get(key) if isinstance(data, dict) else None


def answered(reply):
    """Whether reply says what became of the request."""
    return (isinstance(reply, dict) and reply.get("protocol") == MASTER_PROTOCOL
            and (bool(reply.get("error")) and isinstance(reply["error"], str) or isinstance(reply.get("result"), dict)))


def forward_master(found, ident, block, agent, request, viewer, pane):
    """The master's result, or (None, reason) when the request can go elsewhere:
    a read that got no answer, or a write that surely never reached the master.
    Any other write without an answer fails here, since the master may have it."""
    from . import engine
    check(system.block(block), "Remote requests need the calling pane's full Rex block ID")
    request["repository"] = ident["path"]
    request.pop("directory", None)
    envelope = {"protocol": MASTER_PROTOCOL, "origin": settings()["origin"], "block": block, "agent": agent,
                "request": request, "pane_name": pane,
                "identity": {k: v for k, v in ident.items() if v is not None}}
    config = found.get("config") or settings()
    (ok, _, out, err), unsent = remote_backend(found["dest"], ["tasks", "--stdio"], jsonx.encode(envelope), config,
                                               ssh_timeout(request))
    try:
        reply = jsonx.decode(out)
    except jsonx.Error:
        reply = None
    # A whole answer counts however the connection ended after it.
    if not answered(reply):
        reason = _text(err) or "SSH failed" if not ok else "Invalid Tasks reply from " + found["label"]
        if engine.is_write(request.get("op")) and not unsent:
            fail("The board on " + found["label"] + " did not confirm the change. "
                 "Check the board before you repeat a change. " + reason)
        if not ok or not isinstance(reply, dict):
            return None, reason
    check(reply.get("protocol") == MASTER_PROTOCOL, "The master " + found["label"] + " runs an older Tasks plugin")
    check(not reply.get("error"), reply.get("error"))
    check(isinstance(reply.get("result"), dict), "Incomplete Tasks reply from " + found["label"])
    qualify(reply["result"], found["dest"])
    remember_sync(ident["key"])
    if viewer:
        reply["result"]["route"] = {"origin": hostname(), "host": found["label"], "master": found["label"]}
    return reply["result"], None


def board_for(ident, path):
    """On the master: the board directory for an identity. Registered boards
    win; then the caller's home-relative checkout when it is the same
    repository; then a master-held directory."""
    check(isinstance(ident, dict) and isinstance(ident.get("key"), str) and ident["key"] != "", "Missing board identity")
    if ident["key"].startswith("path:"):
        return path
    registry_path = state_dir() + "/boards.json"
    try:
        registry = jsonx.decode(system.read(registry_path) or b"{}")
    except jsonx.Error:
        registry = {}
    if not isinstance(registry, dict):
        registry = {}
    known = registry.get(ident["key"])
    if isinstance(known, str) and system.is_dir(known):
        return known
    directory = None
    if isinstance(path, str) and path != "":
        candidate = system.expand(path)
        try:
            if repository.identity(candidate)["key"] == ident["key"]:
                directory = repository.root(candidate)
        except Exception:
            pass
    if not directory:
        directory = data_dir() + "/boards/" + system.sha256(ident["key"])[:24]
        system.mkdir(directory + "/.tasks")
    registry[ident["key"]] = directory
    system.mkdir(state_dir())
    system.lock(registry_path, lambda: system.atomic(registry_path, jsonx.encode(registry)))
    return directory
