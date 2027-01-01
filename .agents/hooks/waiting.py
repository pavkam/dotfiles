"""Remind the user through Mesh about a native prompt still open after 30 seconds.

The agent runs the hook asynchronously. Keep the timer here so Mesh can verify the sending
agent by process ancestry. An empty file marks each pending prompt. Settling deletes it.
"""
import hashlib
import json
import os
import subprocess
import sys
import time
import uuid
from pathlib import Path

STATE = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state") / "agent-waiting"
MESH = Path.home() / ".local/bin/mesh"
DELAY = 30
LIFE = 24 * 3600  # A session that was killed may never run its closing hook.
CLIENTS = {"claude": "Claude", "codex": "Codex"}
PROMPTS = {"AskUserQuestion": "has a question for you", "ExitPlanMode": "has a plan for review"}


def digest(*parts):
    return hashlib.sha256("\0".join(parts).encode()).hexdigest()[:16]


def names(agent, data):
    use = data.get("tool_use_id")
    return (digest(agent, data["session_id"]), digest(str(data.get("agent_id") or "")),
            digest(str(data.get("tool_name") or "")), digest(str(use)) if use else None)


def remove(prefix):
    for path in STATE.glob(f"{prefix}-*.open"):
        path.unlink(missing_ok=True)


def since(path):
    try:
        return path.stat().st_mtime
    except FileNotFoundError:
        return 0


def tell(path, agent, data):
    """Only one hook can take the marker, even if a prompt is reported twice."""
    start = since(path)
    if start < time.time() - LIFE:
        path.unlink(missing_ok=True)
        return
    while (left := start + DELAY - time.time()) > 0:
        time.sleep(min(left, 1))
        if not path.exists():
            return
    try:
        path.unlink()
    except FileNotFoundError:
        return

    # Tool arguments, project paths, plan and question text may be private. Mesh traffic is shared.
    what = PROMPTS.get(data.get("tool_name"), "needs your permission")
    message = f"{CLIENTS[agent]} {what}. Review the prompt in its session."
    env = dict(os.environ)
    if agent == "codex":
        # A Codex that another one started can inherit the parent's thread.
        env["CODEX_THREAD_ID"] = data["session_id"]
    subprocess.run([str(MESH), "send", "human", message, "--type", "attention"], env=env, timeout=20,
                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def asked(agent, data):
    session, member, tool, use = names(agent, data)
    if data.get("hook_event_name") == "Notification":
        # Claude confirms an ordinary permission prompt separately. A long-running tool alone
        # says nothing about whether it was approved immediately.
        found = max(STATE.glob(f"{session}-*-pending.open"), key=since, default=None)
        if found:
            tell(found, agent, data)
        return

    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    remove(f"{session}-{member}")
    confirmed = agent != "claude" or data.get("tool_name") in PROMPTS
    # A later use of the same tool gets a new timer. The old timer can only take its own file.
    state = "confirmed" if confirmed else "pending"
    path = STATE / f"{session}-{member}-{tool}-{use or 'unknown'}-{uuid.uuid4().hex}-{state}.open"
    path.touch(mode=0o600, exist_ok=False)
    if confirmed:
        tell(path, agent, data)


def settled(agent, data):
    session, member, tool, use = names(agent, data)
    event = str(data.get("hook_event_name"))
    # Another tool or a helper that finishes says nothing about the one that waits.
    if event.startswith("PostToolUse"):
        # A previous call to the same tool can finish after the next prompt opens.
        # Fall back to the tool name only when either event omitted the call ID.
        prefix = f"{session}-{member}-{tool}"
        if use:
            remove(f"{prefix}-{use}")
            remove(f"{prefix}-unknown")
        else:
            remove(prefix)
    elif event in ("Stop", "StopFailure", "SubagentStop", "PostToolBatch"):
        remove(f"{session}-{member}")
    else:
        remove(session)
    for path in STATE.glob("*.open"):
        if since(path) < time.time() - LIFE:
            path.unlink(missing_ok=True)


if __name__ == "__main__":
    data = json.load(sys.stdin)
    if data.get("session_id") and sys.argv[2] in CLIENTS:
        {"asked": asked, "settled": settled}[sys.argv[1]](sys.argv[2], data)
