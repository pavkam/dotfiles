"""Agent Tasks: the file-backed board store, run where the board lives.

    tasks <block> <agent> [--viewer]      request on stdin → reply (see engine)
    tasks --resolve <board> <cwd> <repo>  → {repository, key}
    tasks --boards <cwd> [block]           → {items}, the boards this machine knows
    tasks --digest <text>                 → {digest}
    tasks --stdio                         envelope over SSH → {protocol, result|error}
    tasks --mesh <host>                   request from another computer over mesh → {result|error}
    tasks --mesh-answer <host>            a reply to board mail over mesh → {result|error}
    tasks --peer <block> <pid> [program]  Codex contact / message (JSON on stdin)
    tasks --mark-master on|off            mark or clear this host as the Tasks master
    tasks --tick|--supervise|--resume <board>   the board's reminder clock
    tasks --refresh-master                re-probe the Tasks master (detached)

Errors are one line on stderr and exit status 1. See docs/tasks.md.
"""
import sys
import time

from . import jsonx, system
from .values import Failure, is_int


def read_object():
    request = jsonx.decode(sys.stdin.buffer.read())
    if not isinstance(request, dict):
        raise Failure("Expected a JSON object")
    return request


def local_request(block, agent, request, pane, clock=True):
    from . import assignment, engine, files, reminders, repository, timeouts
    path = repository.board(request.get("repository") or request.get("directory"))
    request.pop("repository", None)
    request.pop("directory", None)
    program = request.pop("pane_program", "")
    viewer = request.pop("_viewer_action", False) is True
    op = request.get("op")
    if op in ("create", "give", "request_decision") and "assignee" in request:
        if op != "give" or request["assignee"] != "":
            request["assignee"] = assignment.resolve(request["assignee"], block)
    if op == "create" and request.get("lead") and isinstance(request["lead"], str):
        request["lead"] = assignment.resolve(request["lead"], block)
    state = request.get("status")
    claiming = op in ("claim", "queue") or (op == "update" and isinstance(state, str) and state in engine.ACTIVE)
    registration = assignment.registration(block) if claiming else None
    waiting = op == "wait"
    polling = op in ("screen", "revision")
    seconds = request.get("timeout")
    if waiting or polling:
        if seconds is None:
            seconds = 15 if waiting else 0
        if not is_int(seconds) or not 0 <= seconds <= 60:
            raise Failure("timeout must be 0 through 60 seconds")
        request.pop("timeout", None)

    def run(db):
        tracker = engine.new(db, block, agent, pane, program)
        tracker.viewer = viewer
        tracker.registration = registration
        before = reminders.deadlines(db.state)
        result = tracker.run(request)
        if polling and (seconds > 0 or (op == "screen" and "since" not in request)):
            # Start the first poll without a second full read. Take the stamp
            # under the lock so a later writer cannot give old rows its stamp.
            # A non-waiting check with "since" keeps its revision-only reply.
            result["stamp"] = system.file_digest(path + "/.board.json")
        # An older client may have written the board, or nobody has timed it yet.
        return result, before, db.state, not engine.is_write(op) and timeouts.outdated(db)

    def read():
        # The transaction recomputes the deadlines after the operation, including
        # when a read discovers a file edit. Wake the clock only for schedule changes.
        result, before, state, outdated = files.transaction(path, engine.is_write(op), run)
        changed = outdated or op in ("remind", "cancel_reminder", "delete", "merge_projects", "compact") or before != reminders.deadlines(state)
        if clock and (changed or not (waiting or polling)):
            reminders.ensure_clock(path, changed, outdated)
        return result

    if clock and (waiting or polling):
        reminders.ensure_clock(path, False)

    def stamp():
        return system.read(path + "/.board.json")

    deadline = time.time() + (seconds if is_int(seconds) else 0)
    previous = stamp() if (waiting or polling) and seconds > 0 else None
    pause = 0.15
    # A poll that carries the digest of the board it last saw skips the first
    # full read while the board is unchanged; a change or the deadline reads.
    seen = request.pop("stamp", None)
    unchanged = (polling and seconds > 0 and request.get("since") is not None and isinstance(seen, str)
                 and previous is not None and seen == system.sha256(previous))
    if unchanged:
        result = {"revision": request["since"]}
        if request.get("since_watch") is not None:
            result["watch_revision"] = request["since_watch"]
    else:
        result = read()
    if (waiting or (polling and request.get("since") is not None)) and seconds > 0:
        while ((waiting and result.get("count") == 0) or (
                polling and result.get("revision") == request.get("since")
                and (op == "revision" or (result.get("watch_revision") or 0) == (request.get("since_watch") or 0)))):
            if time.time() >= deadline:
                result = read()
                break
            # Wait cheaply: block on the board directory (at most 5 s, so a change
            # just before the watch starts is still seen soon), else back off
            # from 0.15 s to 1 s while nothing changes.
            if not system.wait_change(path, min(5, int(deadline - time.time()))):
                time.sleep(pause)
                pause = min(1, pause * 2)
            current = stamp()
            if current != previous:
                previous = current
                result = read()
                pause = 0.15
    if waiting:
        result["timed_out"] = result.get("count") == 0
    return result


def resolve(board, cwd, explicit):
    from . import remote, repository
    # A board on another computer is found by the same repository here.
    if board != "local":
        remote.place(board)
    target = repository.root(explicit or cwd)
    return {"repository": target, "key": system.sha256(target)[:24]}


def stdio():
    from . import transport
    version = transport.PROTOCOL
    try:
        envelope = read_object()
        if envelope.get("protocol") == 1:
            version = 1
        if envelope.get("protocol") == transport.MASTER_PROTOCOL:
            version = transport.MASTER_PROTOCOL
        return {"protocol": version, "result": transport.receive(envelope, local_request)}
    except Exception as error:
        return {"protocol": version, "error": str(error)}


def mesh(origin):
    from . import remote
    try:
        return {"result": remote.receive(origin, read_object(), local_request)}
    except Exception as error:
        return {"error": str(error) or error.__class__.__name__}


def mesh_answer(origin):
    from . import inquiries
    try:
        return {"result": inquiries.answer(origin, read_object())}
    except inquiries.Refused as error:
        return {"error": str(error)}
    except Exception:
        return {"error": "The board could not receive the answer yet.", "retry": True}


def request(args):
    from . import boards, engine, remote, repository
    req = read_object()
    # A JSON null board is not the local board: it fails as an invalid name.
    board, pane = req.pop("board", "local"), req.pop("pane_name", None) or ""
    if remote.here(board):
        board = "local"
    block = args[0] if args else ""
    agent = args[1] if len(args) > 1 else ""
    viewer = len(args) > 2 and args[2] == "--viewer"
    req.pop("_viewer_action", None)
    if viewer and req.get("op") in ("block", "decide", "set_limits", "merge_projects", "merge_lanes", "compact", "give"):
        req["_viewer_action"] = True
    # A viewer opened from a pane asks for the board its agent works on, and
    # notes the board a person picked instead.
    find = viewer and req.pop("locate", None) is True
    picked = viewer and req.pop("remember", None) is True
    directory, found = req.get("directory"), None
    if find and board == "local" and not req.get("repository") and directory:
        def has_projects(root):
            listed = answer("local", block, agent, {"op": "list", "kind": "project", "limit": 1, "repository": root}, False, pane)
            return listed.get("read_only") or listed.get("count", 0) > 0
        found = boards.locate(block, directory, has_projects, remote.elsewhere)
        board, req["repository"] = found.get("board", "local"), found.get("repository")
        if not req["repository"]:
            del req["repository"]
    explicit = req.get("repository")
    worked = engine.is_write(req.get("op")) and not viewer and not agent.endswith(" (board)")
    result = answer(board, block, agent, req, viewer, pane)
    if (picked or worked) and system.block(block) and not isinstance(explicit, dict):
        try:
            if board == "local":
                boards.remember(block, directory, repository.root(explicit or directory), picked=picked)
            else:
                boards.remember(block, directory, repository.root(explicit or directory), board, picked)
        except Exception:
            pass  # The note is a convenience. The request itself succeeded.
    if found:
        result["located"] = found
    return result


def answer(board, block, agent, req, viewer, pane):
    from . import engine, remote, repository, transport
    if board != "local":
        return remote.forward(board, block, agent, req, viewer, pane)
    if isinstance(req.get("repository"), dict):
        return transport.forward_pane(req["repository"], block, agent, req, viewer, pane)
    if (viewer and agent.endswith(" (board)") and not req.get("repository") and not req.get("directory")
            and system.block(block)):
        out, _ = system.run(["rex", "do", "-b", block, "com.superlogical.terminal.list_dir", "limit=1", "--json"])
        listing = None
        try:
            listing = jsonx.decode(out) if out else None
        except jsonx.Error:
            pass
        if not (isinstance(listing, dict) and listing.get("status") == "ok" and listing.get("path")):
            raise Failure("Reopen the Tasks pane from its directory")
        req["directory"] = listing["path"]
    # With a master host (REX_TASKS_MASTER, tasks.master in config.yaml or discovery),
    # every host but the master uses the master's board for this repository.
    # Unreachable: reads come from this checkout's copy, marked read-only. A
    # write goes elsewhere only if it surely never reached the master. One that
    # may have is never sent again: forward_master raises.
    master = transport.master()
    if master and not transport.is_master(master):
        ident = repository.identity(req.get("repository") or req.get("directory"))
        if not ident["key"].startswith("path:"):
            routed, problem = transport.forward_master(master, ident, block, agent, dict(req), viewer, pane)
            # A discovered master may have moved: probe again once before giving up.
            if routed is None and master.get("via") == "hosts":
                from . import discovery
                try:
                    again = discovery.reprobe()
                except Exception:
                    again = None
                if again and again.get("dest") == "self":
                    master = None
                elif again:
                    master = again
                    routed, problem = transport.forward_master(master, ident, block, agent, dict(req), viewer, pane)
            if routed is not None:
                return routed
            if master:
                if engine.is_write(req.get("op")):
                    raise Failure("Board on " + master["label"] + " is unreachable; nothing was changed. "
                                  + (problem or ""))
                req.pop("timeout", None)
                # The master times the real board. A copy must never warn anyone.
                result = local_request(block, agent, req, pane, clock=False)
                result["read_only"] = True
                if viewer:
                    result["route"] = {"origin": transport.hostname(), "host": master["label"],
                                       "master": master["label"], "read_only": True}
                    sync = transport.last_sync(ident["key"])
                    if sync is not None:
                        result["route"]["last_sync"] = sync
                return result
    result = local_request(block, agent, req, pane)
    if viewer:
        result["route"] = {"origin": transport.hostname()}
    return result


def dispatch(args):
    mode = args[0] if args else ""
    if mode == "--digest":
        return {"digest": system.sha256(args[1])}
    if mode == "--resolve":
        return resolve(args[1], args[2], args[3] if len(args) > 3 else "")
    if mode == "--boards":
        from . import boards
        return boards.listing(args[1] if len(args) > 1 else "", args[2] if len(args) > 2 else None)
    if mode == "--stdio":
        return stdio()
    if mode == "--mesh":
        return mesh(args[1])
    if mode == "--mesh-answer":
        return mesh_answer(args[1])
    if mode == "--peer":
        from . import peer
        return peer.run(args[1], args[2], args[3] if len(args) > 3 else "codex", read_object())
    if mode == "--mark-master":
        from . import discovery
        return discovery.mark_master(args[1:2] != ["off"])
    if mode == "--refresh-master":
        from . import discovery
        discovery.refresh()
        return None
    if mode in ("--tick", "--supervise", "--resume", "--clock"):
        from . import reminders
        path = reminders.board_path(args[1])
        if mode == "--tick":
            return {"delay": reminders.tick(path)}
        if mode == "--supervise":
            reminders.supervise(path)
        elif mode == "--clock":
            reminders.clock(path)
        else:
            reminders.ensure_clock(path, False)
        return None
    return request(args)


def main(args):
    try:
        result = dispatch(list(args))
    except Exception as error:  # Every failure is one message for the caller.
        message = str(error) or error.__class__.__name__
        if isinstance(error, (KeyError, IndexError, TypeError, AttributeError)) and not isinstance(error, Failure):
            message = "%s: %s" % (error.__class__.__name__, message)
        sys.stderr.write(message + "\n")
        return 1
    if result is not None:
        sys.stdout.write(jsonx.encode(result) + "\n")
    sys.stdout.flush()
    return 0
