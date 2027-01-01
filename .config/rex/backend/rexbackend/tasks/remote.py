"""Boards on other computers, over mesh. A board stays on the computer where its project started. Agents elsewhere work
on it from their own clone. Nobody sets anything up: a request names the repository, and the computer that holds a board
for it answers (docs/tasks.md)."""
import hashlib
import os
import time
from concurrent.futures import ThreadPoolExecutor

from ..mesh import MAX_TEXT, MeshError, encode, hostname, service
from ..mesh.boards import LIMIT
from . import attachments, repository, system, transport
from .values import Failure

# One reply over mesh has a few seconds, so a longer wait asks again.
SLICE = 6
# Looking for boards on every computer must not hold up a pane.
LOOK = 3
NOBODY = "block:00000000-0000-0000-0000-000000000000"
FINISHED = ("done", "cancelled", "superseded")


UNSENT = " Nothing was changed."
UNSURE = " Check the board before you repeat a change."


class Away(Failure):
    """The other computer cannot be reached now, and got nothing."""


class Lost(Failure):
    """No answer came. The other computer may have done it."""


class Missing(Failure):
    """The other computer has no board for this repository."""


def ask(op, **args):
    """One question for the running mesh. The board never starts it."""
    path = service.location()[1]
    # One that is too large fails here, before anything is sent.
    encode({"op": op, **args})
    client = service.connect(path)
    if client is None:
        raise Away("Mesh is not running on this computer. Run mesh start." + UNSENT)
    try:
        with client:
            reply = service.ask(client, {"op": op, **args})
    except (MeshError, OSError, ValueError):
        raise Lost("Mesh on this computer stopped before the answer came." + UNSURE) from None
    if "error" in reply:
        raise Failure(reply["error"] + (" " + service.RESTART if service.outdated(path) else ""))
    return reply["result"]


def passes(error):
    """Whether asking again later can help."""
    return str(error).endswith((UNSENT, UNSURE))


def place(board):
    """The computer that a board name means: its name on the mesh, on every computer."""
    return transport.alias(board)


def here(board):
    return board == "local" or place(board) == hostname()


def missing(host):
    return host + " has no board for this repository."


def holder(key):
    """The folder with the board of a repository, among the boards this computer has. Every board has its own IDs, so
    with projects in two clones an ID would not say which one it means."""
    from . import boards
    found = [root for root in boards.roots() if os.path.isdir(root + "/.tasks") and repository.identity(root)["key"] == key]
    used = [root for root in found if boards.projects(root)]
    transport.check(len(used) < 2, hostname() + " has several boards for this repository, in "
                    + " and ".join(map(repository.portable, used)) + ". Only one can have projects, also finished ones. "
                    "Ask the user which clone to clear.")
    return next(iter(used or found), None)


def exchange(host, envelope, **options):
    answer = ask("board", host=host, request=envelope, **options)
    if "away" in answer:
        raise Away(answer["away"] + UNSENT)
    if "lost" in answer:
        raise Lost(answer["lost"] + UNSURE)
    reply = answer.get("reply")
    transport.check(isinstance(reply, dict), "Invalid reply from the board on " + host)
    if reply.get("error") == missing(host):
        raise Missing(missing(host))
    transport.check(not reply.get("error"), reply.get("error"))
    transport.check(isinstance(reply.get("result"), dict), "Incomplete reply from the board on " + host)
    return reply["result"]


def settled(request, result):
    """Whether a wait or a poll has its answer."""
    if request["op"] == "wait":
        return result.get("count") != 0
    return (request.get("since") is None or result.get("revision") != request["since"]
            or request["op"] == "screen" and (result.get("watch_revision") or 0) != (request.get("since_watch") or 0))


def forward(board, block, agent, request, viewer, pane):
    host = place(board)
    transport.check(system.block(block), "A board on another computer needs the calling pane's full Rex block ID")
    key = repository.identity(request.pop("repository", None) or request.get("directory"))["key"]
    request.pop("directory", None)
    envelope = {"repository": key, "block": block, "agent": agent, "pane_name": pane, "request": request}
    deadline = time.monotonic() + transport.wait_time(request)
    while True:
        left = max(0, round(deadline - time.monotonic()))
        if request.get("timeout") is not None or request.get("op") == "wait":
            request["timeout"] = min(left, SLICE)
        if attachments.needs_parts(request):
            # One mesh frame is smaller than a big image. Each part is its own exchange, and a repeat of a part is safe.
            result = attachments.parts(request, lambda part: exchange(host, {**envelope, "request": part}))
            break
        result = exchange(host, envelope)
        if left <= SLICE or settled(request, result):
            break
        if "stamp" in result:
            request["stamp"] = result["stamp"]
    transport.qualify(result, host)
    if viewer:
        result["route"] = {"origin": hostname(), "host": host, "mesh": True}
    return result


def elsewhere(directory):
    """The other computers with open projects for the repository of directory, most projects first."""
    key, home = repository.identity(directory)["key"], hostname()
    envelope = {"repository": key, "block": NOBODY, "agent": "", "pane_name": "",
                "request": {"op": "list", "kind": "project", "limit": 100}}

    def look(host):
        try:
            rows = exchange(host, envelope, patience=LOOK).get("items") or []
            return {"board": host, "projects": sum(row.get("effective_status") not in FINISHED for row in rows)}
        except Exception:
            return {"board": host, "projects": 0}
    try:
        hosts = [host for host in ask("status")["routes"] if host != home]
    except Exception:
        return []
    with ThreadPoolExecutor(max(1, len(hosts))) as pool:
        found = [row for row in pool.map(look, hosts) if row["projects"]]
    return sorted(found, key=lambda row: (-row["projects"], row["board"]))


def receive(origin, envelope, run):
    """A request from another computer. Mesh knows which one. The request names a repository and never a folder."""
    block, request, agent, pane = (envelope.get(key) for key in ("block", "request", "agent", "pane_name"))
    transport.check(system.block(block), "Remote requests need a full originating Rex block ID")
    transport.check(isinstance(request, dict) and isinstance(agent, str) and isinstance(pane, str), "Invalid board request")
    key = envelope.get("repository")
    root = holder(key) if isinstance(key, str) else None
    transport.check(root, missing(hostname()))
    master = None if key.startswith("path:") else transport.master()
    transport.check(transport.is_master(master), "The boards of " + hostname() + " are on its Tasks master." + UNSENT)
    request = {k: v for k, v in request.items() if k not in ("board", "directory")}
    return run(block + "@" + transport.alias(origin), agent, {**request, "repository": root}, pane)


def inquire(target, ident, message, payload):
    """A repeat must reach the same registration on the same host."""
    reply = ask("notice", to=target["assignee"], target=target["assignee_id"], host=target["assignee_host"],
                id=ident, message=message, payload=payload)
    return (reply.get("status") == "received" and reply.get("to") == target["assignee_id"]
            and reply.get("host") == target["assignee_host"])


def notify(address, message, key=None):
    """Deliver to the Mesh inbox. The board keeps a notice when a mailbox is unavailable."""
    block, _, host = address.partition("@")
    if not system.block(block):
        return False
    home = hostname()
    away = host not in ("", home)
    # A message that names its IDs with the computer needs no advice about them.
    qualified = f"@{home}" in message.partition("\n")[0]
    hint = "\n" + (f"The board is on {home}. Add @{home} to its IDs, as in project show 12@{home}. "
                   if away and not qualified else "") + "Do not reply here."
    ident = hashlib.sha256(repr(key or (address, message, time.time())).encode()).hexdigest()[:32]
    text = "".join(c for c in message if c.isprintable() or c in "\n\t")
    try:
        reply = ask("notice", host=host or home, block=block, id=ident,
                    message=text[:MAX_TEXT - len(hint)] + hint)
        if reply.get("status") == "received":
            return True
    except (Failure, MeshError, OSError) as error:
        if LIMIT in str(error):
            return False
    # A missing receipt is safe to retry. Mesh deduplicates on the stable notice ID.
    return "held"
