"""Notes: the JSON notes file, updated under a lock shared by all Rex panes.

    notes <default|folder:directory> inspect → path, JSON text and folder Git status
    notes <path|default> list            → the file's JSON
    notes <path|default> add|edit|delete  (value on stdin) → the note's ID

add takes the text. edit and delete take JSON and can be repeated after a lost reply:

    edit    {id, original, text, sent}  original: the text the change starts from, null for a new note
                                        sent: texts the same draft sent without hearing back
            {…, revision}               for a new note, from inspect: a request that arrives late,
                                        when the note was stored and deleted, must not bring it back.
                                        Exit code 4 says that the file has another revision by now
                                        and that nothing was written.
    delete  {id, original}              original: the text that was shown
"""
import fcntl
import json
import os
from pathlib import Path
import re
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


class Stale(ValueError):
    """The file is no longer the one that a create saw."""


def snapshot(path):
    """The text of the file and its revision. Every write replaces the file, so it gets a new one."""
    with open(path, encoding="utf-8") as file:
        state = os.fstat(file.fileno())
        return file.read(), f"{state.st_ino}.{state.st_mtime_ns}.{state.st_size}"


def request(value, *texts):
    """The JSON object of an edit or a delete, with an ID and the named texts."""
    try:
        found = json.loads(value)
    except ValueError:
        found = None
    if not isinstance(found, dict) or not all(isinstance(found.get(key), str) for key in ("id", *texts)):
        raise ValueError("Invalid note request")
    return found


def edit(notes, value, revision):
    """Apply an edit. Returns the note's ID and whether the notes changed."""
    change = request(value, "text")
    note_id, text, original, sent = change["id"], change["text"], change.get("original"), change.get("sent") or []
    if not isinstance(original, (str, type(None))) or not isinstance(sent, list) or not all(
        isinstance(entry, str) for entry in sent
    ):
        raise ValueError("Invalid note request")
    if original is None:
        if not re.fullmatch(r"[0-9a-f]{32}", note_id):
            raise ValueError("Invalid ID for a new note")
        if not isinstance(change.get("revision"), str):
            raise ValueError("Invalid note request")
    if not text.strip():
        raise ValueError("Note cannot be empty")
    current = next((note for note in notes if note["id"] == note_id), None)
    now = time.time()
    if current is None:
        if original is not None:
            raise ValueError("Note deleted elsewhere")
        if change["revision"] != revision:
            raise Stale("Notes changed meanwhile. Save again")
        notes.insert(0, {"id": note_id, "text": text, "created_at": now, "updated_at": now})
    elif current["text"] == text:
        return note_id, False  # stored already, perhaps by a request whose reply was lost
    elif current["text"] == original or current["text"] in sent:
        current["text"] = text
        # Older records have no reliable creation time.
        current["updated_at"] = now
    else:
        raise ValueError("Note changed elsewhere")
    return note_id, True


def delete(notes, value, _revision):
    """Remove the note that was shown. One that is gone already needs nothing."""
    question = request(value, "original")
    for index, note in enumerate(notes):
        if note["id"] == question["id"]:
            if note["text"] != question["original"]:
                raise ValueError("Note changed elsewhere")
            del notes[index]
            return question["id"], True
    return question["id"], False


def update(path, operation, value, *, folder=False):
    path.parent.mkdir(mode=0o700, parents=not folder, exist_ok=True)
    # Lock the directory for folder notes so no lock file enters a checkout.
    lock = (os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW) if folder
            else os.open(path.with_suffix(".lock"), os.O_CREAT | os.O_RDWR, 0o600))
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            text, revision = snapshot(path)
            notes = json.loads(text)
        except FileNotFoundError:
            notes, revision = [], ""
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
        elif operation in ("edit", "delete"):
            note_id, changed = (edit if operation == "edit" else delete)(notes, value, revision)
            if not changed:
                return note_id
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
            try:
                text, revision = snapshot(path)
            except FileNotFoundError:
                text, revision = "[]", ""
            report = {"path": str(path), "text": text, "revision": revision}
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
    except Stale as error:
        sys.stderr.write(f"{error}\n")
        return 4
    except ValueError as error:
        sys.stderr.write(f"{error}\n")
    return 1
