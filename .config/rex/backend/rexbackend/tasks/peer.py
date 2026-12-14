"""Codex peers: a pane registers its Codex thread, then messages queue to it."""
import os
import re

from . import jsonx, system


def run(block, pid, program, args):
    if not (system.block(block) and re.fullmatch(r"[1-9]\d*", str(pid))):
        raise ValueError("Invalid Rex pane or Codex process")
    directory = (os.environ.get("XDG_STATE_HOME") or os.environ["HOME"] + "/.local/state") + "/rex/task-contacts"
    path = directory + "/" + block[6:] + ".json"
    if args.get("thread") is not None:
        if not system.uuid(args["thread"]):
            raise ValueError("Expected a Codex thread UUID")
        system.mkdir(directory, 0o700)
        thread = args["thread"].lower()
        system.atomic(path, jsonx.encode({"pid": str(pid), "thread": thread}))
        return {"block_id": block, "thread": thread}
    registered = jsonx.decode(system.read(path) or b"{}")
    if str(registered.get("pid")) != str(pid) or not system.uuid(registered.get("thread")):
        raise ValueError("This Codex process has no registered thread. Run task_contact from the receiving agent")
    message = args.get("message")
    if not isinstance(message, str) or not message.strip():
        raise ValueError("A peer message needs text")
    out, err = system.run([program, "queue", "--thread", registered["thread"], "--message=" + message])
    if out is None:
        raise ValueError(err)
    return {"queued": True, "thread": registered["thread"], "receipt": out.strip()}
