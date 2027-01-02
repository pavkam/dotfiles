"""Mesh: agents find and message each other across the computers that Rex connects. See docs/mesh.md.

This file holds the validation and configuration that the modules share.
"""
import hashlib
import json
import os
import re
import socket
import uuid
from pathlib import Path

from .. import settings

MAX_FRAME = 16 * 1024 * 1024
MAX_TEXT = 4096
MAX_HOPS = 16
MAX_CHANNELS = 16
GENERAL = "general"
# What a peer is told when it asks for an operation this daemon does not know.
UNKNOWN = "Unknown peer operation."
# Where config.yaml keeps what these environment variables set.
SETTINGS = {"MESH_HOST": "mesh.host", "MESH_HOSTS": "mesh.hosts", "MESH_MACHINE": "mesh.machine",
            "MESH_COCKPIT": "mesh.cockpit"}
# What to hand to Python to run this package.
COMMAND = (str(Path(__file__).resolve().parents[2]), "mesh")
# What this process runs. A daemon keeps its old code after an upgrade until it restarts.
BUILD = hashlib.sha256(b"".join(p.read_bytes() for p in sorted(Path(__file__).parent.glob("*.py")))).hexdigest()[:12]


def eligible_address(target, member):
    """A pane label cannot take over a reserved mailbox, even when its host is offline."""
    key = target.partition("@")[0].lower()
    if key == "human":
        return member["from"] == "cockpit:human"
    return key != "me"  # Only the authenticated sender can resolve this alias.


class MeshError(Exception):
    """A problem the agent can act on."""


class Refused(MeshError):
    """A definitive refusal before queueing mail or attempting a launch."""


class Unreachable(MeshError):
    """A route or receipt was lost. Retrying with the same message ID is safe."""


def setting(key, default="", *, strict=False):
    """The environment variable, else its setting in config.yaml as the same text. Strict refuses a broken file."""
    if key in os.environ:
        return os.environ[key]
    if strict:
        try:
            if not isinstance(settings.load().get("mesh") or {}, dict):
                raise MeshError("mesh in config.yaml must be a mapping.")
        except settings.ConfigError as error:
            raise MeshError(str(error)) from None
    value = settings.get(SETTINGS[key])
    if value is None:
        return default
    if isinstance(value, dict):
        return json.dumps(value)
    if isinstance(value, list):
        # A label can hold spaces, which separate the names in the variable.
        return " ".join(re.sub(r"[\s,]+", "-", str(item).strip()) for item in value)
    return str(value)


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
            or any(not c.isprintable() and c not in "\n\t\u200d" for c in value)):
        raise MeshError(f"Use up to {MAX_TEXT} characters of plain text for the message.")
    return value


def token(value):
    if not isinstance(value, str) or not re.fullmatch("[0-9a-f]{32}", value):
        raise MeshError("Invalid message or registration ID.")
    return value


def new_id():
    return uuid.uuid4().hex


def hostname():
    return name(setting("MESH_HOST") or socket.gethostname().split(".")[0].lower(), "host (mesh.host in config.yaml)")


def slug(label):
    """A host name for a label."""
    return re.sub(r"[^a-z0-9_.-]+", "-", label.lower()).strip("_.-")[:60]


def destinations(backend):
    """The computers to dial, by host name, and what is wrong. mesh.hosts picks some of those the backend knows,
    or none when empty."""
    chosen = setting("MESH_HOSTS", None, strict=True)
    names = dict.fromkeys(re.findall(r"[^\s,]+", chosen or ""))
    if chosen is not None and not names:
        return {}, ""
    known = backend.hosts()
    if chosen is None or known is None:
        return known, ""
    missing = [n for n in names if slug(n) not in known]
    return ({slug(n): known[slug(n)] for n in names if n not in missing},
            f"Rex has no host {', '.join(missing)}. Compare mesh.hosts in config.yaml with rex hosts." if missing else "")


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


def main(argv):
    from .cli import main as run
    return run(argv)
