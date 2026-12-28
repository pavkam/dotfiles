"""Boards on other computers, over mesh. A board stays on the computer where its project started. Agents elsewhere work
on it from their own clone. Nobody sets anything up: a request names the repository, and the computer that holds a board
for it answers (docs/tasks.md)."""
import os
import time
from concurrent.futures import ThreadPoolExecutor

from ..mesh import MAX_TEXT, hostname, service
from . import repository, system, transport
from .values import Failure

# One reply over mesh has a few seconds, so a longer wait asks again.
SLICE = 6
# Looking for boards on every computer must not hold up a pane.
LOOK = 3
NOBODY = "block:00000000-0000-0000-0000-000000000000"
FINISHED = ("done", "cancelled", "superseded")


class Away(Failure):
    """The other computer cannot be reached now, and got nothing."""


class Missing(Failure):
    """The other computer has no board for this repository."""


def ask(op, **args):
    """One question for the running mesh. The board never starts it."""
    path = service.location()[1]
    client = service.connect(path)
    if client is None:
        raise Away("Mesh is not running on this computer. Run mesh start.")
    with client:
        reply = service.ask(client, {"op": op, **args})
    if "error" in reply:
        raise Failure(reply["error"] + (" " + service.RESTART if service.outdated(path) else ""))
    return reply["result"]


def place(board):
    """The computer that holds a named board. The private task-boards.json can give it another name."""
    return transport.alias(transport.settings()["boards"].get(transport.alias(board), board))


def here(board):
    return board == "local" or place(board) == hostname()


def missing(host):
    return host + " has no board for this repository."


def holder(key):
    """The folder with the board of a repository, among the boards this computer has."""
    from . import boards
    return next((root for root in boards.roots() if os.path.isdir(root + "/.tasks")
                 and repository.identity(root)["key"] == key), None)


def exchange(host, envelope, **options):
    answer = ask("board", host=host, request=envelope, **options)
    if "away" in answer:
        raise Away(answer["away"] + " Nothing was changed.")
    if "lost" in answer:
        raise Failure(answer["lost"] + " Check the board before you repeat a change.")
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
    request = {k: v for k, v in request.items() if k not in ("board", "directory")}
    return run(block + "@" + transport.alias(origin), agent, {**request, "repository": root}, pane)


def notify(address, message):
    """Tell an agent about its board: in its mailbox, or in its pane when it runs here without mesh."""
    block, _, host = address.partition("@")
    if not system.block(block):
        return False
    home = hostname()
    away = host not in ("", home)
    hint = "\n" + (f"The board is on {home}. Add @{home} to its IDs, as in project show 12@{home}. " if away else "") + "Do not reply here."
    text = "".join(c for c in message if c.isprintable() or c in "\n\t")
    try:
        reply = ask("notice", host=host or home, block=block, message=text[:MAX_TEXT - len(hint)] + hint)
        if reply.get("status") == "received":
            return True
        held = True
    except Away:
        held = True
    except Exception:
        held = False
    # The board tries again for a while, and keeps the notice in the agent's inbox there either way.
    return ("held" if held else False) if away else transport.notify(block, message)
