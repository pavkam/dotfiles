"""Bind a live Rex Codex pane to its thread and queue messages outside its composer."""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path
from uuid import UUID


def run(block, pid, args, program="codex"):
    # Both identifiers come from Rex's inspected block, never from message text.
    if not block.startswith("block:") or str(UUID(block[6:])) != block[6:] or int(pid) <= 0:
        raise ValueError("Invalid Rex pane or Codex process")
    directory = Path(os.getenv("XDG_STATE_HOME") or Path.home() / ".local/state") / "rex/task-contacts"
    contact = directory / (block[6:] + ".json")
    if "thread" in args:
        thread = str(UUID(args["thread"]))
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        tmp = tempfile.NamedTemporaryFile("w", dir=directory, delete=False)
        try:
            with tmp:
                json.dump({"pid": pid, "thread": thread}, tmp)
            os.replace(tmp.name, contact)
        finally:
            Path(tmp.name).unlink(missing_ok=True)
        return {"block_id": block, "thread": thread}

    try:
        registered = json.loads(contact.read_text())
    except FileNotFoundError:
        registered = {}
    if registered.get("pid") != pid:
        raise ValueError("This Codex process has no registered thread. Run task_contact from the receiving agent")
    message = args.get("message")
    if not isinstance(message, str) or not message.strip():
        raise ValueError("A peer message needs text")
    thread = registered["thread"]
    proc = subprocess.run([program, "queue", "--thread", thread, "--message=" + message],
                          capture_output=True, text=True)
    if proc.returncode:
        raise ValueError(proc.stderr.strip() or "Codex could not queue the message")
    return {"queued": True, "thread": thread, "receipt": proc.stdout.strip()}


if __name__ == "__main__":
    try:
        block, pid, program = sys.argv[1:]
        print(json.dumps(run(block, pid, json.load(sys.stdin), program)))
    except (OSError, ValueError, TypeError) as exc:
        sys.exit(str(exc))
