"""Shared validation and configuration for the mesh command."""
import hashlib
import json
import os
import re
import shlex
import socket
import subprocess
import uuid
from pathlib import Path

MAX_FRAME = 1024 * 1024
MAX_TEXT = 4096
MAX_HOPS = 16
MAX_CHANNELS = 16
GENERAL = "general"
SCRIPT = Path(__file__).resolve().parents[1] / "mesh.py"
# What this process runs. A daemon keeps its old code after an upgrade until it restarts.
BUILD = hashlib.sha256(b"".join(p.read_bytes() for p in [SCRIPT, *sorted(Path(__file__).parent.glob("*.py"))])
                       ).hexdigest()[:12]


class MeshError(Exception):
    """A problem the agent can act on."""


class Unreachable(MeshError):
    """A route or receipt was lost. Retrying with the same message ID is safe."""


def setting(key, default=""):
    """Read plain exports, including for non-login SSH sessions. Never run shell code."""
    if key in os.environ:
        return os.environ[key]
    try:
        private = Path(os.environ.get("ZDOTDIR") or Path.home()) / ".zshenv.local"
        matches = re.findall(rf"^\s*(?:export\s+)?{key}=(.*)$", private.read_text(), re.M)
        if matches:
            words = shlex.split(matches[-1], comments=True)
            return words[0] if words else ""
    except (OSError, ValueError, IndexError):
        pass
    return default


def name(value, label="agent"):
    if not isinstance(value, str) or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}", value):
        raise MeshError(f"Invalid {label}. Start with a letter or digit and use up to 63 letters, digits, dots, - or _.")
    return value


def text(value, label, limit, empty=False):
    if (not isinstance(value, str) or len(value) > limit or (not value.strip() and not empty)
            or not value.isprintable()):
        raise MeshError(f"Use one line of up to {limit} printable characters for {label}.")
    return value


def message_text(value):
    if (not isinstance(value, str) or not value.strip() or len(value) > MAX_TEXT
            or any(not c.isprintable() and c not in "\n\t" for c in value)):
        raise MeshError(f"Use up to {MAX_TEXT} characters of plain text for the message.")
    return value


def token(value):
    if not isinstance(value, str) or not re.fullmatch("[0-9a-f]{32}", value):
        raise MeshError("Invalid message or registration ID.")
    return value


def new_id():
    return uuid.uuid4().hex


def hostname():
    return name(setting("MESH_HOST") or socket.gethostname().split(".")[0].lower(), "host (MESH_HOST)")


TARGET = r"(?:[a-zA-Z0-9_][\w.-]*@)?[a-zA-Z0-9][a-zA-Z0-9_.-]*"


def rex_hosts():
    """The SSH hosts Rex knows, by label. None when Rex cannot be asked."""
    try:
        run = subprocess.run(["rex", "--autostart=false", "--timeout", "5s", "hosts", "list", "--json"],
                             stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=8, check=True)
        hosts = [(str(e["host"]["label"]), e["host"]["endpoints"]) for e in json.loads(run.stdout)["hosts"]]
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        return None
    result, here = {}, hostname()
    for label, endpoints in hosts:
        for endpoint in endpoints:
            match = re.fullmatch(rf"ssh://({TARGET})(:\d+)?/?", str(endpoint))
            if not match:
                continue
            target = f"ssh://{match[1]}{match[2]}" if match[2] else match[1]
            key = label.lower()
            if not re.fullmatch(r"[a-z0-9][a-z0-9_.-]{0,62}", key):
                key = match[1].split("@")[-1].split(".")[0].lower()
            if key != here and target not in result.values():
                spare, number = key, 2
                while spare in result:
                    spare, number = f"{key}-{number}", number + 1
                result[spare] = target
            break
    return result


def destinations():
    """MESH_SSH_HOSTS when set, even to nothing. Otherwise the hosts Rex knows.

    An explicit logical-name=ssh-alias also suppresses a reverse dial before discovery."""
    configured = setting("MESH_SSH_HOSTS", None)
    if configured is None:
        return rex_hosts()
    result = {}
    for entry in re.split(r"[\s,]+", configured.strip()):
        if not entry:
            continue
        key, equals, target = entry.partition("=")
        if not equals:
            target = key
            key = target.split("@")[-1].split(".")[0].lower()
        if not re.fullmatch(TARGET, target):
            raise MeshError("Use SSH host aliases separated by spaces or commas in MESH_SSH_HOSTS.")
        if target in result.values():
            continue
        if key in result:
            raise MeshError("Use distinct name=alias entries in MESH_SSH_HOSTS.")
        result[name(key, "peer")] = target
    return result


def encode(data):
    raw = json.dumps(data, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode() + b"\n"
    if len(raw) > MAX_FRAME:
        raise MeshError("Mesh frame too large. Reduce the message or roster size.")
    return raw


async def read_frame(reader):
    raw = await reader.readline()
    if not raw:
        raise EOFError
    if len(raw) > MAX_FRAME or not raw.endswith(b"\n"):
        raise MeshError("Invalid mesh frame.")
    value = json.loads(raw)
    if not isinstance(value, dict):
        raise MeshError("Expected a mesh object.")
    return value
