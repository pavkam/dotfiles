"""What the session hooks of coding agents do: join when a session starts, leave when it ends.

The settings of an agent only hold "mesh hook start claude", so this can change without a change there. A hook must
never fail or hold up a session. What it prints goes into the agent's context.
"""
import json
import os
import sqlite3
import sys

from . import MeshError, text
from .service import request

# The program keeps running after these, with a new conversation. Its mail and channels stay.
GOES_ON = ("clear", "resume")


def start(source):
    # Fails when the user stopped mesh here.
    request({"op": "wake"})
    if source == "compact":
        # The same conversation goes on. An agent that left did so on purpose.
        return request({"op": "whoami", "agent": None})
    try:
        description = text(os.environ.get("MESH_DESCRIPTION"), "description", 256)
    except MeshError:
        description = None
    return request({"op": "arrive", "description": description})


def say(agent, text):
    """Codex reads output that starts with "[" as JSON, so it gets the notice in its SessionStart envelope."""
    if agent == "codex":
        text = json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": text}})
    print(text)


def run(when, agent):
    try:
        data = json.loads(sys.stdin.read() or "{}") if not sys.stdin.isatty() else {}
        if "REX_BLOCK" not in os.environ:
            return
        if agent == "codex" and data.get("session_id"):
            # A Codex that another one started inherits the thread of its parent.
            os.environ["CODEX_THREAD_ID"] = data["session_id"]
        if when == "start":
            member = start(data.get("source"))
            if "address" in member:
                say(agent, f"[mesh] You are on mesh as {member['address']}.")
            elif member.get("arriving"):
                say(agent, "[mesh] Registering your assigned purpose. If mesh whoami says you have not joined, "
                    "run mesh join with --role and --description.")
            else:
                say(agent, "[mesh] Join with mesh join --role ROLE --description \"Your current purpose\" "
                    "when you start work. Use a short description safe for every linked account.")
        elif not (agent == "claude" and data.get("reason") in GOES_ON) and request({"op": "status"})["running"]:
            request({"op": "leave", "agent": None})
    except (MeshError, OSError, ValueError, KeyError, TypeError, AttributeError, sqlite3.Error):
        # Outside Rex, in an agent that another one started, or without a daemon there is nothing to do.
        pass
