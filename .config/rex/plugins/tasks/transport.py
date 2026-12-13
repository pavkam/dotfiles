"""Route a Tasks request to one authoritative store through the user's SSH config."""
import json
import os
import re
import subprocess

import repository
from pathlib import Path

from task_values import fail


REMOTE_COMMAND = 'exec python3 "${XDG_CONFIG_HOME:-$HOME/.config}/rex/plugins/tasks/store.py" --stdio'
# A new worker must never submit a write to a SQLite-only authority.
# The file-backed authority can still serve the original request shape.
PROTOCOL = 2
BLOCK = re.compile(r"block:[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")


def alias(value):
    if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}", value):
        fail("Expected an SSH host alias containing letters, digits, dots, underscores or hyphens")
    return value


def route(board):
    alias(board)
    base = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    config = base / "rex/task-boards.json"
    try:
        settings = json.loads(config.read_text())
    except FileNotFoundError:
        fail("Configure this board in rex/task-boards.json on the calling host")
    if not isinstance(settings, dict) or not isinstance(settings.get("boards"), dict):
        fail("Expected an object with origin and boards in rex/task-boards.json")
    if board not in settings["boards"]:
        fail(f"Unknown task board: {board}")
    ssh_config = settings.get("ssh_config")
    if ssh_config is not None:
        if not isinstance(ssh_config, str) or not Path(ssh_config).expanduser().is_absolute():
            fail("ssh_config must be an absolute path or start with ~/")
        ssh_config = str(Path(ssh_config).expanduser())
    repositories = settings.get("repositories", {})
    if not isinstance(repositories, dict):
        fail("Expected repositories to map board aliases to authority checkouts")
    return alias(settings["boards"][board]), alias(settings.get("origin")), ssh_config, repositories.get(board)


def qualify_contacts(value, host):
    """Bare contacts belong to the authority. Keep stored worker contacts as issued."""
    if isinstance(value, list):
        for entry in value:
            qualify_contacts(entry, host)
    elif isinstance(value, dict):
        for key, child in value.items():
            if key in {"block_id", "owner_block", "coordinator_block"}:
                if isinstance(child, str) and BLOCK.fullmatch(child):
                    value[key] = f"{child}@{host}"
                elif isinstance(child, dict):
                    for side, contact in child.items():
                        if isinstance(contact, str) and BLOCK.fullmatch(contact):
                            child[side] = f"{contact}@{host}"
            else:
                qualify_contacts(child, host)


def forward(board, block, agent, request, *, viewer=False, pane_name=""):
    host, origin, ssh_config, target = route(board)
    request = request.copy()
    directory = request.pop("directory", None)
    request["repository"] = request.get("repository") or target or repository.portable(directory)
    if not BLOCK.fullmatch(block):
        fail("Remote requests need the calling pane's full Rex block ID")
    envelope = {"protocol": PROTOCOL, "origin": origin, "block": block, "agent": agent, "request": request}
    if pane_name:
        envelope["pane_name"] = pane_name
    command = ["ssh", *(["-F", ssh_config] if ssh_config else []),
               "-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
               "-o", "ConnectTimeout=5", "--", host, REMOTE_COMMAND]
    wait = request.get("timeout", 15) if request.get("op") == "wait" else request.get("timeout", 0)
    if type(wait) is not int or not 0 <= wait <= 60:
        fail("timeout must be 0 through 60 seconds")
    try:
        proc = subprocess.run(command, input=json.dumps(envelope), capture_output=True,
                              text=True, timeout=wait + 12)
    except subprocess.TimeoutExpired:
        fail(f"SSH to board {board} timed out. Check the board before retrying a write")
    if proc.returncode:
        fail(f"SSH to board {board} failed. Check the board before retrying a write. "
             + (proc.stderr.strip() or f"Exit {proc.returncode}"))
    try:
        reply = json.loads(proc.stdout)
    except ValueError:
        fail(f"Invalid Tasks reply from {board}. Check the installed plugin on the authority")
    if not isinstance(reply, dict) or reply.get("protocol") != PROTOCOL:
        fail("Upgrade the Tasks plugin on the SSH authority for file-backed boards")
    if "error" in reply:
        fail(str(reply["error"]))
    if not isinstance(reply.get("result"), dict):
        fail("Incomplete Tasks reply from the authority")
    qualify_contacts(reply["result"], host)
    if viewer:
        reply["result"]["route"] = {"origin": origin, "host": host}
    return reply["result"]


def receive(envelope):
    if not isinstance(envelope, dict) or envelope.get("protocol") not in (1, PROTOCOL):
        fail("Unsupported Tasks transport protocol")
    origin = alias(envelope.get("origin"))
    block = envelope.get("block")
    if not isinstance(block, str) or not BLOCK.fullmatch(block):
        fail("Remote requests need a full originating Rex block ID")
    request = envelope.get("request")
    if not isinstance(request, dict) or "board" in request:
        fail("A peer request must target this authority directly")
    if not request.get("repository"):
        fail("Set the authority repository on the calling host or upgrade its Tasks plugin")
    return f"{block}@{origin}", envelope.get("agent"), request, envelope.get("pane_name", "")
