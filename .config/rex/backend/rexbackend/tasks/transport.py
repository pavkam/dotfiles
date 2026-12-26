"""Cross-host boards: named boards on an SSH authority (protocol 2), boards in a
plain ssh pane's repository, and one Tasks master that holds every shared
board (protocol 3). The far side runs this same backend, shipped by SHA."""
import base64
import hashlib
import os
import re
import shlex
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
        return {"origin": alias(origin or hostname().lower()), "boards": {}}
    config = jsonx.decode(text)
    check(isinstance(config, dict) and isinstance(config.get("boards"), dict), "Invalid rex/task-boards.json")
    alias(config.get("origin"))
    if config.get("ssh_config"):
        check(isinstance(config["ssh_config"], str) and system.expand(config["ssh_config"]).startswith("/"),
              "ssh_config must be an absolute path or start with ~/")
    check(not config.get("repositories") or isinstance(config["repositories"], dict), "Invalid repository map")
    return config


def route(board):
    alias(board)
    config = settings()
    check(config["boards"].get(board), "Unknown task board: " + board)
    return alias(config["boards"][board]), config["origin"], config, (config.get("repositories") or {}).get(board)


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


def backend_command(words):
    """The remote shell command that runs the shipped backend with words."""
    sha, _, boot = blob()
    return REMOTE_ENV + "exec " + " ".join(shlex.quote(w) for w in ["python3", "-c", boot, sha] + list(words))


def ssh_argv(dest, command, config=None):
    args = ["ssh"]
    if config and config.get("ssh_config"):
        args += ["-F", system.expand(config["ssh_config"])]
    return args + SSH_OPTIONS + ["--", dest, command]


def _missing(result):
    ok, code, _, err = result
    return code == 75 and b"rex-backend-missing" in (err or b"")


def remote_backend(dest, words, data=None, config=None, timeout=25):
    """(ok, code, stdout, stderr) of the backend on dest, installing it once."""
    result = system.run_result(ssh_argv(dest, backend_command(words), config), data, timeout)
    if _missing(result):
        sha, payload, _ = blob()
        install = REMOTE_ENV + "exec " + " ".join(shlex.quote(w) for w in ["python3", "-c", blob()[2], sha, "--install"])
        installed = system.run_result(ssh_argv(dest, install, config), base64.b64encode(payload), 60)
        if not installed[0]:
            return installed
        result = system.run_result(ssh_argv(dest, backend_command(words), config), data, timeout)
    return result


def _text(data):
    return (data or b"").decode("utf-8", "replace").rstrip()


def ssh(host, words, data=None, config=None, timeout=25, backend=True):
    payload = jsonx.encode(data) if data is not None else None
    if backend:
        ok, _, out, err = remote_backend(alias(host), words, payload, config, timeout)
    else:
        ok, _, out, err = system.run_result(ssh_argv(alias(host), words, config), payload, timeout)
    check(ok, "SSH to " + host + " failed. Check the board before retrying a write. " + _text(err))
    try:
        result = jsonx.decode(out)
    except jsonx.Error:
        result = None
    check(isinstance(result, dict), "Invalid Tasks reply from " + host)
    return result


def participant(host, data):
    return ssh(host, ["tasks", "--participant"], data)


def identity(host, config):
    return ssh(host, REMOTE_ENV + "exec rex whoami --json", None, config, backend=False)


def notify(address, message):
    match = re.match(r"([^@]+)@(.+)$", address)
    block, dest = (match.group(1), match.group(2)) if match else (address, None)
    if not system.block(block):
        return False
    data = {"message": message}
    try:
        if dest:
            result = ssh(dest, REMOTE_ENV + "exec rex do -b " + block + " task_message --args - --json", data,
                         settings(), backend=False)
        else:
            out, err = system.run(["rex", "do", "-b", block, "task_message", "--args", "-", "--json"],
                                  jsonx.encode(data))
            if out is None:
                return False
            result = jsonx.decode(out)
    except Exception:
        return False
    if isinstance(result, dict) and result.get("status") == "held":
        return "held"
    return isinstance(result, dict) and result.get("queued") is True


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


def _wait(request):
    wait = request.get("timeout")
    if wait is None:
        wait = 15 if request.get("op") == "wait" else 0
    check(is_int(wait) and 0 <= wait <= 60, "timeout must be 0 through 60 seconds")
    return wait


def forward(board, block, agent, request, viewer, pane):
    host, origin, config, target = route(board)
    check(system.block(block), "Remote requests need the calling pane's full Rex block ID")
    request["repository"] = request.get("repository") or target or repository.portable(request.get("directory"))
    request.pop("directory", None)
    envelope = {"protocol": PROTOCOL, "origin": origin, "block": block, "agent": agent, "request": request,
                "pane_name": pane}
    reply = ssh(host, ["tasks", "--stdio"], envelope, config, _wait(request) + 12)
    check(reply.get("protocol") == PROTOCOL, "Incompatible Tasks protocol on the SSH authority")
    check(not reply.get("error"), reply.get("error"))
    check(isinstance(reply.get("result"), dict), "Incomplete Tasks reply from the authority")
    qualify(reply["result"], host)
    if viewer:
        reply["result"]["route"] = {"origin": origin, "host": host}
    return reply["result"]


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
    ok, _, out, err = system.run_result(command, jsonx.encode(envelope), _wait(request) + 12)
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


def forward_master(found, ident, block, agent, request, viewer, pane):
    """The master's result, or (None, reason) when it can't be reached."""
    check(system.block(block), "Remote requests need the calling pane's full Rex block ID")
    request["repository"] = ident["path"]
    request.pop("directory", None)
    envelope = {"protocol": MASTER_PROTOCOL, "origin": settings()["origin"], "block": block, "agent": agent,
                "request": request, "pane_name": pane,
                "identity": {k: v for k, v in ident.items() if v is not None}}
    wait = _wait(request)
    config = found.get("config") or settings()
    ok, _, out, err = remote_backend(found["dest"], ["tasks", "--stdio"], jsonx.encode(envelope), config, wait + 12)
    if not ok:
        return None, _text(err) or "SSH failed"
    try:
        reply = jsonx.decode(out)
    except jsonx.Error:
        reply = None
    if not isinstance(reply, dict):
        return None, "Invalid Tasks reply from " + found["label"]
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
