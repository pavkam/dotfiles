"""Notes: the JSON notes file, updated under a lock shared by all Rex panes.

    notes <path|default> list            → the file's JSON
    notes <path|default> add|edit|delete  (value on stdin) → the note's ID
"""
import fcntl
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import uuid


def update(path, operation, value):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock = os.open(path.with_suffix(".lock"), os.O_CREAT | os.O_RDWR, 0o600)
    with os.fdopen(lock, "r+") as lock_file:
        fcntl.flock(lock_file, fcntl.LOCK_EX)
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


def default_path():
    """The Notes file on this machine, so a remote host resolves its own home."""
    data = os.getenv("XDG_DATA_HOME") or os.path.join(os.path.expanduser("~"), ".local", "share")
    return Path(data) / "rex" / "notes.json"


def read(path):
    try:
        return path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return "[]"


def main(args):
    try:
        path, operation = args
        path = default_path() if path == "default" else Path(path)
        if operation == "list":
            sys.stdout.write(read(path))
        else:
            print(update(path, operation, sys.stdin.buffer.read().decode("utf-8")))
        return 0
    except (OSError, ValueError) as error:
        sys.stderr.write("Cannot update Notes: %s\n" % error)
        return 1
