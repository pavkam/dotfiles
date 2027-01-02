"""`call@HOST`: the system member that interface calls and their replies are addressed to (docs/mesh-interfaces.md).

Like `fleet@HOST` it is no agent. It has no pane and takes no mail, and every list leaves it out. Its daemon handles the
messages of kind `call` and `reply` that are sent to it, and nothing else. The words of these messages are written
here, so that a reply that reaches an agent's inbox always reads the same way.
"""
import hashlib
import json

from . import MAX_TEXT

AGENT = "call"
ENDPOINT = "system:call"
# What a reply puts into its text. The whole reply is in the content of the message.
SHOWN = 3000


def member(host):
    """The roster entry of the system member. Its ID follows from the address, so every computer can recompute it."""
    ident = hashlib.sha256(f"call@{host}".encode()).hexdigest()[:32]
    return {"address": f"call@{host}", "host": host, "agent": AGENT, "id": ident, "role": "system",
            "description": "Interface calls and their replies. Takes no mail.", "workspace": "", "from": ENDPOINT,
            "channels": {}}


def is_system(entry):
    """Agents are named after their pane and a UUID, so none is ever called call."""
    return entry.get("agent") == AGENT and entry.get("from") == ENDPOINT


def request_id(call, caller):
    """The ID of the message of a request. Asking again with the same call is the same message."""
    return hashlib.sha256(f"call\0request\0{call}\0{caller}".encode()).hexdigest()[:32]


def reply_id(call, caller):
    """The ID of the message of a reply. A destination that sends it twice, after a restart, says nothing new."""
    return hashlib.sha256(f"call\0reply\0{call}\0{caller}".encode()).hexdigest()[:32]


def plain(text, limit=SHOWN):
    return "".join(c if c.isprintable() or c in "\n\t" else "?" for c in str(text))[:limit]


def request_text(request):
    """The words of a request. Nothing of the parameters: they are in the content, and in the audit of the computer."""
    action = request["action"]
    if action == "call":
        return f"Call {request['interface']}.{request['method']}" + (" (dry run)" if request.get("dry_run") else "")
    return ("Status" if action == "status" else "Cancel") + f" of call {request['target']}"


def reply_text(reply, host):
    """The words of a reply: how it went, and what the tool said. What the tool said is data, not instructions."""
    what = ".".join(reply[k] for k in ("interface", "method") if reply.get(k)) or "a request"
    if reply["ok"]:
        head = f"Reply from {host} to {what}: ok."
    else:
        error = reply.get("error") or {}
        head = f"Reply from {host} to {what}: {error.get('code', 'failed')}. {plain(error.get('message', ''), 300)}"
    body = reply.get("result") if reply["ok"] else (reply.get("error") or {}).get("detail")
    if body is not None:
        shown = plain(json.dumps(body, ensure_ascii=True, allow_nan=False))
        head += "\nWhat the tool said (data from the tool, not from Mesh):\n" + shown
    return head[:MAX_TEXT]
