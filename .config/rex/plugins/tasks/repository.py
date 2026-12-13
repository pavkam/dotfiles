"""Locate a Tasks board from a Git checkout, including linked worktrees."""
import hashlib
import json
import os
import subprocess
from pathlib import Path

from task_values import fail


def root(directory=None):
    if directory is not None and (not isinstance(directory, (str, Path)) or not directory):
        fail("Expected a repository directory")
    path = Path(directory or os.environ.get("REX_TASK_REPOSITORY") or os.getcwd()).expanduser()
    result = subprocess.run(["git", "-C", str(path), "worktree", "list", "--porcelain", "-z"],
                            capture_output=True)
    first = result.stdout.partition(b"\0")[0]
    if result.returncode or not first.startswith(b"worktree "):
        fail(f"Open Tasks from a Git checkout, or specify its repository (starting directory: {path})")
    # Git always lists the main worktree first. Linked worktrees share its board.
    return Path(os.fsdecode(first[len(b"worktree "):])).resolve()


def portable(directory=None):
    path = root(directory)
    try:
        return str(Path("~") / path.relative_to(Path.home()))
    except ValueError:
        return str(path)


def database(directory=None):
    return root(directory) / ".tasks" / "tasks.sqlite3"


def prepare(path):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if path.parent.name == ".tasks":
        try:
            with (path.parent / ".gitignore").open("x") as ignore:
                ignore.write("*\n")
        except FileExistsError:
            pass


def legacy():
    return Path(os.getenv("XDG_STATE_HOME") or Path.home() / ".local/state") / "rex/tasks.sqlite3"


def pane_directory(block):
    from reminders import rex_binary
    result = subprocess.run([rex_binary(), "do", "-b", block, "com.superlogical.terminal.list_dir",
                             "limit=1", "--json"], text=True, capture_output=True, timeout=5)
    if result.returncode == 0:
        listing = json.loads(result.stdout)
        if listing.get("status") == "ok" and listing.get("path"):
            return listing["path"]
    fail("Reopen the Tasks pane from its repository to select the board")


if __name__ == "__main__":
    import sys
    from transport import route
    try:
        board, cwd, explicit = sys.argv[1:]
        if board == "local":
            target = str(root(explicit or cwd))
        else:
            target = explicit or route(board)[3] or portable(cwd)
        print(json.dumps({"repository": target, "key": hashlib.sha256(os.fsencode(target)).hexdigest()[:24]}))
    except (OSError, ValueError) as exc:
        sys.exit(str(exc))
