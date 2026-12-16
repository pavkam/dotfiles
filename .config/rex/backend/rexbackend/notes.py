"""Notes: the JSON notes file, updated under a lock shared by all Rex panes.

    notes <default|folder:directory> inspect → path, JSON text and folder Git status
    notes <path|default> list            → the file's JSON
    notes <path|default> add|edit|delete  (value on stdin) → the note's ID
"""
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import uuid


def folder_path(directory):
    base = Path(directory).expanduser()
    if not base.is_absolute() or not base.is_dir() or base.samefile("/"):
        raise ValueError("Choose a work folder before saving notes.")
    path = base / ".rex" / "notes.json"
    if path.parent.is_symlink() or path.is_symlink():
        raise ValueError("Folder notes cannot follow symbolic links.")
    return path


def git_status(path):
    """Check the exact file, including before the first note exists."""
    def git(*args):
        return subprocess.run(
            ["git", "--no-optional-locks", *args], cwd=path.parent.parent,
            capture_output=True, timeout=2, env={**os.environ, "LC_ALL": "C"},
        )

    relative = path.relative_to(path.parent.parent).as_posix()
    try:
        index = git("ls-files", "--cached", "--", relative)
        if index.returncode:
            return "outside" if b"not a git repository" in index.stderr else "unknown"
        if index.stdout:
            return "tracked"
        result = git("check-ignore", "-q", "--", relative)
        return {0: "ignored", 1: "visible"}.get(result.returncode, "unknown")
    except (OSError, subprocess.TimeoutExpired):
        return "unknown"


def update(path, operation, value, *, folder=False):
    path.parent.mkdir(mode=0o700, parents=not folder, exist_ok=True)
    # Lock the directory for folder notes so no lock file enters a checkout.
    lock = (os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW) if folder
            else os.open(path.with_suffix(".lock"), os.O_CREAT | os.O_RDWR, 0o600))
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            notes = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            notes = []
        if not isinstance(notes, list) or any(
            not isinstance(note, dict)
            or not isinstance(note.get("id"), str)
            or not isinstance(note.get("text"), str)
            for note in notes
        ):
            raise ValueError("Invalid Notes file")

        if operation == "add":
            note_id = uuid.uuid4().hex
            now = time.time()
            notes.insert(0, {"id": note_id, "text": value, "created_at": now, "updated_at": now})
        elif operation == "edit":
            edit = json.loads(value)
            if not isinstance(edit, dict) or not all(
                isinstance(edit.get(key), str) for key in ("id", "original", "text")
            ):
                raise ValueError("Invalid note edit")
            note_id = edit["id"]
            current = next((note for note in notes if note["id"] == note_id), None)
            if current is None:
                raise ValueError("Note deleted elsewhere")
            if current["text"] != edit["original"]:
                raise ValueError("Note changed elsewhere")
            if not edit["text"].strip():
                raise ValueError("Note cannot be empty")
            if edit["text"] == current["text"]:
                return note_id
            current["text"] = edit["text"]
            # Older records have no reliable creation time.
            current["updated_at"] = time.time()
        elif operation == "delete":
            note_id = value
            notes = [note for note in notes if note["id"] != note_id]
        else:
            raise ValueError("Unknown Notes operation")

        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=path.parent, prefix=".notes-", delete=False
        ) as temporary:
            try:
                json.dump(notes, temporary, ensure_ascii=False, indent=2)
                temporary.write("\n")
                temporary.flush()
                os.fsync(temporary.fileno())
                os.replace(temporary.name, path)
            finally:
                Path(temporary.name).unlink(missing_ok=True)
        return note_id
    finally:
        os.close(lock)


def default_path():
    """The Notes file on this machine, so a remote host resolves its own home."""
    data = os.getenv("XDG_DATA_HOME") or ""
    if not os.path.isabs(data):
        home = Path.home()
        if not home.is_absolute() or home == Path("/"):
            raise ValueError("Set a home directory for Notes.")
        data = home / ".local" / "share"
    return Path(data) / "rex" / "notes.json"


def read(path):
    try:
        return path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return "[]"


def main(args):
    try:
        target, operation = args
        folder = target.startswith("folder:")
        if folder:
            path = folder_path(target[len("folder:"):])
        else:
            path = default_path() if target == "default" else Path(target)
        if operation == "inspect":
            report = {"path": str(path), "text": read(path)}
            if folder:
                report["git"] = git_status(path)
            print(json.dumps(report, ensure_ascii=False))
        elif operation == "list":
            sys.stdout.write(read(path))
        else:
            print(update(path, operation, sys.stdin.buffer.read().decode("utf-8"), folder=folder))
        return 0
    except PermissionError:
        action = "read" if operation in ("list", "inspect") else "write"
        sys.stderr.write(f"No permission to {action} notes here. Check folder permissions.\n")
    except OSError as error:
        sys.stderr.write(f"Cannot access notes here. {error.strerror or 'Check the folder.'}\n")
    except ValueError as error:
        sys.stderr.write(f"{error}\n")
    return 1
