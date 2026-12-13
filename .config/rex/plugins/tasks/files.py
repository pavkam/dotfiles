"""Directory-backed board. Serialize Rex requests and replay interrupted multi-file commits."""
import fcntl
import hashlib
import json
import os
import re
import tempfile
from contextlib import contextmanager
from pathlib import Path

import repository
from task_values import fail, number

DEFAULTS = dict(title="", description="", icon="", color="", status="", superseded_by=None,
                owner_block="", owner_agent="", owner_pane_name="", effective_status="", satisfied=0,
                completed=0, total=0, deleted=0, version=0, block_id="", agent="", pane_name="", priority=0)
STRUCTURE = {"id", "kind", "parent", "project", "lane"}
TABLES = ("dependencies", "watches", "watchers", "coordinators", "artifacts", "task_scopes",
          "reminders", "reminder_deliveries", "project_read_positions")
HISTORY_BATCH = 256


def encode(value):
    return json.dumps(value, ensure_ascii=False, indent=2, sort_keys=True) + "\n"


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def make_parent(path):
    if not path.exists():
        make_parent(path.parent)
        path.mkdir(mode=0o700, exist_ok=True)
        sync_dir(path.parent)


def atomic_write(path, data):
    make_parent(path.parent)
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent, prefix=".write-", delete=False) as tmp:
        try:
            tmp.write(data)
            tmp.flush()
            os.fsync(tmp.fileno())
            os.replace(tmp.name, path)
            sync_dir(path.parent)
        finally:
            Path(tmp.name).unlink(missing_ok=True)


def document(item):
    fields = {k: v for k, v in item.items() if k not in STRUCTURE and (k not in DEFAULTS or v != DEFAULTS[k])}
    if item["kind"] != "comment":
        return encode(fields)
    body = fields.pop("description", "")
    # JSON scalar literals are valid YAML. Keep the Markdown body byte-for-byte.
    header = "".join(f"{k}: {json.dumps(v, ensure_ascii=False)}\n" for k, v in sorted(fields.items()))
    return "---\n" + header + "---\n" + body


def read_comment(text):
    start, separator, rest = text.partition("\n")
    if start.rstrip("\r") != "---" or not separator:
        fail("Expected YAML front matter")
    fields = {}
    while rest:
        line, _, rest = rest.partition("\n")
        if line.rstrip("\r") == "---":
            return dict(fields, description=rest)
        if not line.strip() or line.startswith("#"):
            continue
        key, sep, value = line.partition(":")
        if not sep or not re.fullmatch(r"[A-Za-z_]\w*", key):
            fail("Expected a scalar front matter field")
        value = value.strip()
        try:
            fields[key] = json.loads(value)
        except ValueError:
            if value.startswith("'") and value.endswith("'"):
                value = value[1:-1].replace("''", "'")
            fields[key] = value
    fail("Unterminated comment front matter")


def item_path(item):
    parts = [str(item["project"])]
    if item["lane"]:
        parts.append(str(item["lane"]))
    if item["kind"] == "task":
        parts.append(str(item["id"]))
    return Path(*parts)


class Board:
    def __init__(self, path):
        self.path = path.parent.resolve() / path.name

    def safe(self, relative):
        path = self.path / relative
        if path.resolve() != path or not path.is_relative_to(self.path) or ".." in path.parts:
            fail(f"Unsafe board path: {relative}")
        return path

    def recover(self):
        journal = self.safe(".pending.json")
        if journal.exists():
            for name, content in json.loads(journal.read_text()).items():
                if not re.fullmatch(r"(?:[1-9][0-9]*/){1,3}(?:(?:project|lane|task)\.json|comments/[1-9][0-9]*\.md)|\.history/[0-9]+\.json|\.board\.json|\.gitignore", name):
                    fail("Invalid file in Tasks transaction")
                atomic_write(self.safe(name), content)
            journal.unlink()
            sync_dir(self.path)

    @contextmanager
    def locked(self):
        repository.prepare(self.path)
        with self.safe(".lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.recover()
            yield

    def empty(self):
        self.original_state = ""
        self.state = {key: [] for key in TABLES}
        self.items, self.original, self.fingerprints = {}, {}, {}
        self.disk_versions = {}
        self.events = {}
        self.previous_event = self.revision = 0

    def load(self):
        self.empty()
        state = self.safe(".board.json")
        if state.exists():
            self.original_state = state.read_text()
            self.state.update(json.loads(self.original_state))
        history = self.safe(".history")
        for path in sorted(history.glob("*.json"), key=lambda p: int(p.stem)):
            for event in json.loads(self.safe(path.relative_to(self.path)).read_text()):
                self.events[event["id"]] = event
        self.previous_event = max(self.events, default=0)
        if self.path.exists():
            self.scan(self.path, "project", None)
        self.revision = max(self.previous_event, self.state.get("event_floor", 0))
        archived = self.state.get("removed_files", {})
        for key in list(archived):
            if int(key) in self.items:
                del archived[key]  # A checkout restored the directory.
            else:
                self.items[int(key)] = archived[key]

    def scan(self, directory, kind, parent):
        for entry in directory.iterdir():
            if not re.fullmatch(r"[1-9][0-9]*", entry.name):
                continue
            path = self.safe(entry.relative_to(self.path))
            if not path.is_dir():
                continue
            record = self.read_item(path / (kind + ".json"), int(path.name), kind, parent)
            comments = self.safe((path / "comments").relative_to(self.path))
            for note in comments.glob("*.md"):
                if re.fullmatch(r"[1-9][0-9]*", note.stem):
                    self.read_item(note, int(note.stem), "comment", record)
            if kind != "task":
                self.scan(path, "lane" if kind == "project" else "task", record)

    def read_item(self, path, item_id, kind, parent):
        number(item_id, "directory ID")
        if item_id in self.items:
            fail(f"Duplicate item ID #{item_id} at {path}")
        path = self.safe(path.relative_to(self.path))
        try:
            with path.open("rb") as source:
                stamp = os.fstat(source.fileno())
                self.disk_versions[item_id] = (stamp.st_ino, stamp.st_mtime_ns, stamp.st_size)
                text = source.read().decode("utf-8")
            data = read_comment(text) if kind == "comment" else json.loads(text)
            if not isinstance(data, dict):
                fail("Expected an object")
        except (OSError, ValueError) as exc:
            fail(f"Cannot read {path}: {exc}")
        row = dict(DEFAULTS, **data)
        row.update(id=item_id, kind=kind, parent=parent["id"] if parent else None,
                   project=parent["project"] if parent else item_id,
                   lane=item_id if kind == "lane" else parent and parent["lane"])
        if kind == "task" and not row["status"]:
            row["status"] = "backlog"
        self.items[item_id] = row
        self.original[item_id] = document(row)
        self.fingerprints[str(item_id)] = self.fingerprint(row, self.original[item_id])
        return row

    @staticmethod
    def fingerprint(item, data):
        # Keep the last location so an external removal can be archived even
        # for imported records that predate audit history.
        return [hashlib.sha256(data.encode()).hexdigest(), item["kind"], item["project"],
                item["lane"], item["parent"], item["title"]]

    def save(self, extra=None):
        changes = dict(extra or {})
        archived = self.state.get("removed_files", {})
        for item in self.items.values():
            if str(item["id"]) in archived:
                continue
            data = document(item)
            if self.original.get(item["id"]) != data:
                if item["kind"] == "comment":
                    parent = self.items[item["parent"]]
                    path = item_path(parent) / "comments" / f"{item['id']}.md"
                else:
                    path = item_path(item) / (item["kind"] + ".json")
                target = self.safe(path)
                stamp = target.stat() if target.exists() else None
                version = (stamp.st_ino, stamp.st_mtime_ns, stamp.st_size) if stamp else None
                if self.disk_versions.get(item["id"]) != version:
                    fail(f"File changed during this request. Retry after reading {path}")
                changes[str(path)] = data
                self.fingerprints[str(item["id"])] = self.fingerprint(item, data)
        self.state["fingerprints"] = self.fingerprints
        for batch in {i // HISTORY_BATCH for i in self.events if i > self.previous_event}:
            start = batch * HISTORY_BATCH
            changes[f".history/{batch}.json"] = encode([self.events[i] for i in range(start, start + HISTORY_BATCH)
                                                        if i in self.events])
        state = encode(self.state)
        if self.original_state != state:
            changes[".board.json"] = state
        if changes:
            for name in changes:
                self.safe(name)
            atomic_write(self.safe(".pending.json"), encode(changes))
            self.recover()

    @contextmanager
    def transaction(self, write=False):
        if not write and not self.path.exists():
            # An empty read can precede a concurrent first write. It must not
            # claim this directory as the board for all its descendants.
            self.empty()
            yield self
            return
        with self.locked():
            self.load()
            previous = self.state.get("fingerprints", {})
            changed = [int(k) for k in self.fingerprints if previous.get(k) != self.fingerprints[k]]
            removed = previous.keys() - self.fingerprints.keys()
            if changed or removed:
                from store import Tracker
                tracker = Tracker(self, "files", "File edit")
                for key in sorted(removed, key=int):
                    tracker.archive_file(int(key), previous[key])
                for i in sorted(changed):
                    tracker.record_file_edit(self.items[i], new=str(i) not in previous)
                # Moving or removing a lane or task changes its old parent's totals.
                tracker.refresh(self.items)
            yield self
            if write or changed or removed:
                self.save()

    def close(self):
        pass


def connect(path=None):
    # Older reminder timers pass the legacy filename to --tick.
    if path and path.name == "tasks.sqlite3" and path.parent.name == ".tasks":
        path = path.parent
    board = Board(path or repository.board())
    if not (board.path / ".board.json").exists() and (board.path / "tasks.sqlite3").is_file():
        from migrate import convert_repository
        convert_repository(board)
    return board
