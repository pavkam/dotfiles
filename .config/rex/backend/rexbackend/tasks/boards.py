"""The boards this machine knows, and the one the agent in a pane works on.

An agent often works in another folder than the one its pane was opened in.
Every write to a board therefore notes the caller's block and the board in
${XDG_STATE_HOME:-~/.local/state}/rex/tasks/known.json, and the viewer asks
here before it settles for the pane's own folder. The list also holds the
repositories the start menu offers.
"""
import json
import os
from pathlib import Path
import sys
import time

from . import jsonx, repository, system
from .discovery import decode, state_dir
from .values import Failure

BLOCKS, BOARDS, REFRESH = 200, 200, 86400


def known_path():
    return state_dir() + "/known.json"


def known():
    data = decode(system.read(known_path())) or {}
    return {key: {name: value for name, value in (data.get(key) if isinstance(data.get(key), dict) else {}).items()
                  if isinstance(value, dict)} for key in ("blocks", "boards")}


def _newest(rows, limit):
    ordered = sorted(rows.items(), key=lambda row: row[1].get("at") or 0, reverse=True)
    return dict(ordered[:limit])


def remember(block, directory, target, alias=None, now=None):
    """Notes that block works on the board of target (or on the named board
    alias). The unchanged note is rewritten once a day only."""
    now = int(time.time()) if now is None else now
    note = {"directory": directory or ""}
    if alias:
        note["board"] = alias
    if target:
        note["repository"] = target

    def fresh(row, wanted):
        return (row is not None and {k: v for k, v in row.items() if k != "at"} == wanted
                and 0 <= now - (row.get("at") or 0) < REFRESH)

    def current(data):
        return fresh(data["blocks"].get(block), note) and (alias or fresh(data["boards"].get(target), {}))

    def write():
        data = known()
        if current(data):
            return
        data["blocks"][block] = dict(note, at=now)
        if not alias:
            data["boards"][target] = {"at": now}
        data["boards"] = {path: row for path, row in data["boards"].items() if os.path.isdir(path)}
        system.atomic(known_path(), jsonx.encode({"blocks": _newest(data["blocks"], BLOCKS),
                                                  "boards": _newest(data["boards"], BOARDS)}))
    if current(known()):
        return
    system.mkdir(state_dir(), 0o700)
    system.lock(known_path() + ".lock", write, 2)


def start_menu_repositories():
    """The repositories of the start menu on this machine, or none without one."""
    checkout = Path(__file__).resolve().parents
    scripts = [str(checkout[5] / "shell/start-menu.py")] if len(checkout) > 5 else []
    scripts.append(system.expand("~/.dotfiles/shell/start-menu.py"))
    for script in scripts:
        if os.path.isfile(script):
            ok, _, out, _ = system.run_result([sys.executable or "python3", "-B", script, "--repositories"], timeout=5)
            try:
                found = json.loads(out) if ok else []
            except ValueError:
                found = []
            return [path for path in found if isinstance(path, str)] if isinstance(found, list) else []
    return []


def projects(root):
    """How many projects the board of root holds on this machine."""
    try:
        names = os.listdir(root + "/.tasks")
    except OSError:
        return 0
    return sum(1 for name in names if name.isdigit() and os.path.isfile("%s/.tasks/%s/project.json" % (root, name)))


def roots(directory=None):
    """Every board root this machine knows, without repeats."""
    paths = list(known()["boards"]) + start_menu_repositories()
    if projects(os.environ["HOME"]):
        paths.append(os.environ["HOME"])  # Agents opened outside a repository
    if directory:
        paths.append(directory)
    found = []
    for path in paths:
        try:
            root = repository.root(path)
        except Failure:
            continue
        if root not in found:
            found.append(root)
    return found


def _mentioned(root, block):
    """When block last changed something on the board of root, or None."""
    needle, latest = block.encode("utf-8"), None
    try:
        with os.scandir(root + "/.tasks/.history") as entries:
            files = [entry.path for entry in entries if entry.name.endswith(".json") and entry.is_file(follow_symlinks=False)]
    except OSError:
        return None
    for path in files:
        try:
            at = os.path.getmtime(path)
            if (latest is None or at > latest) and needle in (system.read(path) or b""):
                latest = at
        except OSError:
            continue
    return latest


def _noted(block):
    """The noted board of block as a target, unless its folder is gone."""
    note = known()["blocks"].get(block)
    if not note:
        return None, None
    alias, path = note.get("board"), note.get("repository")
    target = {}
    if isinstance(alias, str):
        target["board"] = alias
        if isinstance(path, str):
            target["repository"] = path
    elif isinstance(path, str) and os.path.isdir(path):
        target["repository"] = path
    else:
        return None, None
    return target, note.get("directory")


def _shared_elsewhere(directory):
    """True when a master host holds the board of directory, so the local copy says nothing."""
    from . import transport
    master = transport.master()
    return bool(master) and not transport.is_master(master) and not repository.identity(directory)["key"].startswith("path:")


def locate(block, directory):
    """The board to open for a pane: {repository, reason[, board, empty, others]}.

    1. The board noted for its agent while the pane was in this directory.
    2. The directory's own board, when it has projects.
    3. The board noted for the pane in another directory.
    4. A known board whose history names the pane.
    5. The directory's own, empty board, with the number of others to offer.
    """
    here = repository.root(directory)
    target, noted_in = _noted(block)
    if target and noted_in == (directory or ""):
        return dict(target, reason="folder" if target == {"repository": here} else "agent")
    if projects(here) or _shared_elsewhere(directory):
        return {"repository": here, "reason": "folder"}
    if target and target != {"repository": here}:
        return dict(target, reason="agent")
    others = [root for root in roots() if root != here and projects(root)]
    mentions = [(at, root) for at, root in ((_mentioned(root, block), root) for root in others) if at]
    if mentions:
        return {"repository": max(mentions)[1], "reason": "agent"}
    return {"repository": here, "reason": "folder", "empty": True, "others": len(others)}


def listing(directory, block=None):
    """The boards to choose from: those with projects first, latest change first,
    then the repositories without one by name."""
    here = repository.root(directory) if directory else None
    target, _ = _noted(block) if block else (None, None)
    rows = []
    for root in roots(directory):
        row = {"repository": root, "path": repository.portable(root), "name": os.path.basename(root) or root,
               "projects": projects(root)}
        try:
            if row["projects"]:
                row["changed"] = int(os.path.getmtime(root + "/.tasks/.board.json"))
        except OSError:
            pass
        if root == here:
            row["here"] = True
        if target == {"repository": root}:
            row["agent"] = True
        rows.append(row)
    rows.sort(key=lambda row: (not row["projects"], -(row.get("changed") or 0), row["name"].lower(), row["repository"]))
    return {"items": rows}
