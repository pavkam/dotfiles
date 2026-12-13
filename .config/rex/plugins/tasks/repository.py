"""Locate a directory board, falling back to the shared Git worktree root."""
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
    path = path.resolve()
    if not path.is_dir():
        fail(f"Board directory does not exist: {path}")
    # An explicitly placed board wins inside a checkout or a plain directory.
    for ancestor in (path, *path.parents):
        if (ancestor / ".tasks").is_dir():
            return ancestor
        if (ancestor / ".git").exists():
            break
    result = subprocess.run(["git", "-C", str(path), "worktree", "list", "--porcelain", "-z"],
                            capture_output=True)
    first = result.stdout.partition(b"\0")[0]
    if result.returncode or not first.startswith(b"worktree "):
        return path
    # Git always lists the main worktree first. Linked worktrees share its board.
    return Path(os.fsdecode(first[len(b"worktree "):])).resolve()


def portable(directory=None):
    path = root(directory)
    try:
        return str(Path("~") / path.relative_to(Path.home()))
    except ValueError:
        return str(path)


def board(directory=None):
    return root(directory) / ".tasks"


def prepare(path):
    if path.is_symlink():
        fail("Expected a board directory, found a symbolic link")
    try:
        path.mkdir(mode=0o700, parents=True)
    except FileExistsError:
        if not path.is_dir():
            fail("Expected a board directory: " + str(path))
        return
    try:
        with (path / ".gitignore").open("x") as ignore:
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
