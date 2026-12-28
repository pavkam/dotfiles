"""The boards this machine knows, and the one the agent in a pane works on.

An agent often works in another folder than the one its pane was opened in.
Every write to a board therefore notes the caller's block and the board in
${XDG_STATE_HOME:-~/.local/state}/rex/tasks/known.json, and the viewer asks
here before it settles for the pane's own folder. The list also holds the
repositories the start menu offers.
"""
import os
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
                  if isinstance(value, dict) and isinstance(value.get("at"), int)} for key in ("blocks", "boards")}


def _newest(rows, limit):
    ordered = sorted(rows.items(), key=lambda row: row[1].get("at") or 0, reverse=True)
    return dict(ordered[:limit])


def remember(block, directory, target, alias=None, picked=False, now=None):
    """Notes that block works on the board of target (or on the named board
    alias), or that a person picked it for the pane. The unchanged note is
    rewritten once a day only."""
    now = int(time.time()) if now is None else now
    note = {"directory": directory or ""}
    if alias:
        note["board"] = alias
    if target:
        note["repository"] = target
    if picked:
        note["picked"] = True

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
    from .. import start_menu
    try:
        return start_menu.find_repos(start_menu.load_config())
    except (OSError, start_menu.ConfigError):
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
    """The noted board of block as a target, the pane's directory at that time
    and who chose it ("agent" or "picked"), unless its folder or alias is gone."""
    note = known()["blocks"].get(block)
    if not note:
        return None, None, None
    alias, path = note.get("board"), note.get("repository")
    target = {}
    if isinstance(alias, str):
        from . import remote
        try:
            remote.place(alias)
        except Failure:
            return None, None, None
        target["board"] = alias
        if isinstance(path, str):
            target["repository"] = path
    elif isinstance(path, str) and os.path.isdir(path):
        target["repository"] = path
    else:
        return None, None, None
    return target, note.get("directory"), "picked" if note.get("picked") is True else "agent"


def _folder(directory):
    """The pane's directory. Linux marks the one of a removed folder."""
    marker = " (deleted)"
    if directory and directory.endswith(marker) and not os.path.isdir(directory):
        return directory[:-len(marker)]
    return directory or ""


def _own(directory):
    """The board root of directory, or None when the folder is gone."""
    try:
        return repository.root(directory) if directory else None
    except Failure:
        return None


def _master():
    """The label of the master host that holds this machine's boards, or None."""
    from . import transport
    master = transport.master()
    return master["label"] if master and not transport.is_master(master) else None


def _describe(root, master, used):
    """What the list shows for root. A master holds the boards of Git
    repositories, so their projects can't be counted here. One used from this
    machine is taken to have some."""
    row = {"repository": root}
    if master and repository.main_worktree(root):
        row["host"] = master
        if root in used:
            row["active"], row["changed"] = True, used[root].get("at")
        return row
    row["projects"] = projects(root)
    if row["projects"]:
        row["active"] = True
        try:
            row["changed"] = int(os.path.getmtime(root + "/.tasks/.board.json"))
        except OSError:
            pass
    return row


def locate(block, directory, has_projects, on_others):
    """The board to open for a pane: {repository, reason[, board, empty, others]}.

    1. The board noted for the pane while it was in this directory: the one its
       agent wrote to last (reason "agent") or a person picked ("picked").
    2. The directory's own board, when it has projects. has_projects(root) asks
       the master for a board it holds.
    3. The board noted for the pane in another directory.
    4. A known board whose history names the pane.
    5. The board for the same repository on another computer, which
       on_others(root) finds over mesh (reason "mesh").
    6. The directory's own, empty board, with the number of others to offer.
       The home folder stands in for a directory that is gone (reason "gone").
    """
    directory = _folder(directory)
    here = _own(directory)
    target, noted_in, chosen = _noted(block)
    if target and noted_in == directory:
        return dict(target, reason="folder" if target == {"repository": here} else chosen)
    if here and projects(here):
        return {"repository": here, "reason": "folder"}
    master, used = _master(), known()["boards"]
    others = [root for root in roots() if root != here and _describe(root, master, used).get("active")]
    elsewhere = target if target != {"repository": here} else None
    if here and master and repository.main_worktree(here) and (not (elsewhere or others) or has_projects(here)):
        return {"repository": here, "reason": "folder"}
    if elsewhere:
        return dict(elsewhere, reason=chosen)
    mentions = [(at, root) for at, root in ((_mentioned(root, block), root) for root in others) if at]
    if mentions:
        return {"repository": max(mentions)[1], "reason": "agent"}
    away = on_others(here) if here else []
    if away:
        return {"repository": here, "board": away[0]["board"], "reason": "mesh"}
    return {"repository": here or repository.root("~"), "reason": "folder" if here else "gone",
            "empty": True, "others": len(others)}


def listing(directory, block=None):
    """The boards to choose from: active ones first, latest change first, then
    the other repositories by name. The directory's repository can have boards
    on other computers too."""
    from . import remote
    here = _own(_folder(directory))
    target, _, chosen = _noted(block) if block else (None, None, None)
    master, used = _master(), known()["boards"]
    rows = []
    for root in roots(here):
        row = dict(_describe(root, master, used), path=repository.portable(root), name=os.path.basename(root) or root)
        if root == here:
            row["here"] = True
        if target == {"repository": root}:
            row[chosen] = True  # "agent" or "picked"
        rows.append(row)
    for row in remote.elsewhere(here) if here else ():
        away = dict(row, repository=here, path=repository.portable(here), name=os.path.basename(here) or here, active=True)
        if target == {"repository": here, "board": row["board"]}:
            away[chosen] = True
        rows.append(away)
    rows.sort(key=lambda row: (not row.get("active"), -(row.get("changed") or 0), row["name"].lower(), row["repository"]))
    return {"items": rows}
