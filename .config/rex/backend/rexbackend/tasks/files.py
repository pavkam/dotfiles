"""Directory-backed Tasks board. A complete redo journal precedes any publication.

    .tasks/.board.json                 state: dependencies, watches, reminders…
    .tasks/.history/<n>.json           events, 256 per batch
    .tasks/<project>/project.json      one document per item, nested by project,
    .tasks/<p>/<lane>/lane.json        lane and task; comments are Markdown with
    .tasks/<p>/<l>/<task>/task.json    JSON-scalar front matter
    .tasks/<p>/…/comments/<id>.md
    .tasks/.attachments/<hash>-<name>  image bytes of image artifacts, outside the journal (attachments.py)
"""
import errno
import os
import re
import stat as stat_module

from . import attachments, jsonx, system
from .values import DEFAULTS, ITEM_NULLABLE, Events, Failure, assign as _assign, fail, same as _same, trim

AUXILIARY = (
    "dependencies", "watches", "watchers", "coordinators", "artifacts", "task_scopes",
    "reminders", "reminder_deliveries", "project_read_positions",
)
STRUCTURE = {"id", "kind", "parent", "project", "lane"}
KINDS = ("project", "lane", "task")
BATCH_SIZE = 256


class Board:
    def __init__(self, path):
        self.path = path
        self.items = {}
        self.events = {}
        self.purged_items = set()
        self.purged_events = set()
        # Items whose file moved to another directory, and events edited in place. Both must reach the disk.
        self.moved = set()
        self.rewritten = set()
        # Stored images to remove, when no artifact names them once this request has been published.
        self.swept = set()
        self.sweep_all = False
        self.state = {key: [] for key in AUXILIARY}
        self.revision = 0
        self.previous_revision = 0
        self.index = Events()


class Disk:
    def __init__(self, entries):
        self.entries = entries
        self.state = ""
        self.documents = {}
        self.fingerprints = {}
        self.paths = {}
        self.last_event = 0
        self.archived = {}


def obj(value):
    if not isinstance(value, dict):
        fail("Expected an object")
    return value


def id_number(text):
    if isinstance(text, str) and re.fullmatch(r"[+-]?\d+", text.strip()):
        value = int(text)
    elif type(text) is int:
        value = text
    else:
        value = None
    if value is None or value < 1:
        fail("directory ID must be a positive integer")
    return value


def item_fields(fields):
    row = dict(DEFAULTS)
    for key, value in fields.items():
        if not (key in ITEM_NULLABLE and value is None):
            row[key] = value
    if row.get("kind") == "task" and (row.get("status") == "" or not row.get("status")):
        row["status"] = "backlog"
    return row


def encode(value):
    return jsonx.encode(value, True) + "\n"


def document(item):
    fields = {}
    for key, value in item.items():
        default = DEFAULTS.get(key, _MISSING)
        if key in STRUCTURE:
            continue
        if default is not _MISSING and _same(value, default):
            continue
        if value is False and default == 0 and default is not _MISSING:
            continue
        if key in ITEM_NULLABLE and value is None:
            continue
        fields[key] = value
    if item.get("kind") != "comment":
        return encode(fields)
    body = fields.pop("description", None)
    if body is None:
        body = ""
    lines = ["---\n"]
    for key in sorted(fields):
        lines.append(key + ": " + jsonx.inline(fields[key]) + "\n")
    return "".join(lines) + "---\n" + body


class _Missing:
    pass


_MISSING = _Missing()



_KEY = re.compile(r"([a-zA-Z_][a-zA-Z_0-9\u0080-\U0010ffff]*):(.*)", re.S)


def read_comment(text):
    first = re.match(r"---\r?\n", text)
    if not first:
        fail("Expected YAML front matter")
    fields, pos = {}, first.end()
    while pos < len(text):
        stop = text.find("\n", pos)
        if stop < 0:
            stop = len(text)
        line = text[pos:stop]
        if line.endswith("\r"):
            line = line[:-1]
        pos = stop + 1
        if line == "---":
            fields["description"] = text[pos:]
            return fields
        if line[:1] != "#" and trim(line) != "":
            match = _KEY.fullmatch(line)
            if not match:
                fail("Expected a scalar front matter field")
            key, literal = match.group(1), trim(match.group(2))
            try:
                value = jsonx.decode(literal)
            except jsonx.Error:
                value = literal
                if len(value) >= 2 and value[0] == "'" and value[-1] == "'":
                    value = value[1:-1].replace("''", "'")
                elif value == "'":
                    value = ""
            fields[key] = value
    fail("Unterminated comment front matter")


def fingerprint(row, data):
    return [system.sha256(data), row.get("kind"), row.get("project"), row.get("lane"), row.get("parent"),
            row.get("title")]


def same_fingerprint(a, b):
    return isinstance(a, list) and len(a) == len(b) and all(_same(x, y) for x, y in zip(a, b))


def prepare(path, write):
    """The board directory for path, created owner-only (with a .gitignore of *)
    when write is set. Links are never followed into the board, and the returned
    path is physical. A read before the board exists returns (path, False)."""
    if not isinstance(path, str) or not path.startswith("/") or "\0" in path:
        fail("Expected an absolute Tasks board path")
    path = path.rstrip("/")
    parent, _, name = path.rpartition("/")
    if not path or name in ("", ".", ".."):
        fail("Unsafe board path")
    parent = parent or "/"
    try:
        above = os.stat(parent)
    except OSError:
        above = None
    if above is None or not stat_module.S_ISDIR(above.st_mode):
        if not write and above is None:
            return path, False
        try:
            os.makedirs(parent, mode=0o700, exist_ok=True)
        except OSError as error:
            fail("%s: %s" % (parent, error.strerror))
    real = system.realpath(parent)
    board = ("" if real == "/" else real) + "/" + name
    found = system.lstat(board)
    if found and stat_module.S_ISLNK(found.st_mode):
        fail("Expected a board directory, found a symbolic link")
    if not found or not stat_module.S_ISDIR(found.st_mode):
        if found:
            fail("Expected a board directory: " + parent + "/" + name)
        if not write:
            return path, False
        try:
            os.mkdir(board, 0o700)
            created = True
        except OSError:
            created = False
        if created:
            try:
                fd = os.open(board + "/.gitignore", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                with os.fdopen(fd, "w") as handle:
                    handle.write("*\n")
            except OSError:
                pass
    found = system.lstat(board)
    if not found or not stat_module.S_ISDIR(found.st_mode):
        fail("Unsafe board path")
    lock = system.lstat(board + "/.lock")
    if lock and not stat_module.S_ISREG(lock.st_mode):
        fail("Unsafe board path: .lock")
    return board, True


_ITEM_DIR = re.compile(r"[1-9][0-9]*")
_NESTED = re.compile(r"[1-9][0-9]*/(.+)", re.S)


def classify(name):
    """(role, depth) of a board path, or (None, None). Only board paths are
    interpreted; links are never followed."""
    if name in (".board.json", ".pending.json", ".gitignore"):
        return "file", None
    if name in (".history", attachments.DIR):
        return "dir", None
    if re.fullmatch(r"\.history/[^/]*\.json", name, re.S):
        return "history", None
    rest = name
    for depth, kind in enumerate(KINDS, 1):
        if _ITEM_DIR.fullmatch(rest):
            return "item_dir", depth
        match = _NESTED.fullmatch(rest)
        if not match:
            return None, None
        rest = match.group(1)
        if rest == kind + ".json":
            return "item", None
        # The historical journal also accepts these basenames at other depths.
        if rest in ("project.json", "lane.json", "task.json"):
            return "unused_record", None
        if rest == "comments":
            return "dir", None
        if re.fullmatch(r"comments/[1-9][0-9]*\.md", rest, re.S):
            return "comment", None
    return None, None


def _type(info):
    mode = info.st_mode
    if stat_module.S_ISDIR(mode):
        return "dir"
    if stat_module.S_ISREG(mode):
        return "file"
    if stat_module.S_ISLNK(mode):
        return "link"
    return "special"


def _walk(root, relative, depth, visit):
    here = root + "/" + relative if relative else root
    for name in os.listdir(here):
        path = relative + "/" + name if relative else name
        info = system.lstat(root + "/" + path)
        if info:
            kind = _type(info)
            visit(path, info, kind)
            if kind == "dir" and depth < 5 and (name[:1] in "123456789" and name[:1] != ""
                                                or name == "comments" or name == ".history"):
                _walk(root, path, depth + 1, visit)


def snapshot(root, versions):
    """Every board path under root, to depth 5, never following links. versions:
    True or a set of names whose stamp (mode, inode, size, mtime) to record."""
    if system.is_link(root) or system.realpath(root) != root:
        fail("Unsafe board path")
    entries = {}

    def visit(relative, info, kind):
        role, depth = classify(relative)
        if role:
            if role == "history" and not re.fullmatch(r"\.history/[0-9]+\.json", relative):
                fail("Invalid history batch: " + relative)
            entry = {"role": role, "depth": depth, "type": kind, "stamp": None}
            if kind == "file" and (versions is True or (versions and relative in versions)):
                entry["stamp"] = (info.st_mode, info.st_ino, info.st_size, info.st_mtime_ns)
            entries[relative] = entry

    _walk(root, None, 1, visit)
    return entries


def safe(entries, path, expected=None):
    prefix = ""
    for component in [part for part in path.split("/") if part]:
        prefix = component if prefix == "" else prefix + "/" + component
        node = entries.get(prefix)
        if node and (node["type"] == "link" or (prefix != path and node["type"] != "dir")
                     or (prefix == path and expected and node["type"] != expected)):
            fail("Unsafe board path: " + prefix)
    return entries.get(path)


def read_file(db, entries, path):
    if not safe(entries, path, "file"):
        fail("Cannot read " + db.path + "/" + path)
    data = system.read(db.path + "/" + path)
    if data is None:
        fail("Cannot read " + db.path + "/" + path)
    return data


def _text(data, what):
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        fail("Invalid UTF-8 in " + what)


def _decode(data):
    try:
        return jsonx.decode(data)
    except jsonx.Error as error:
        fail(str(error))


def load(db, entries):
    disk = Disk(entries)
    if safe(entries, ".board.json", "file"):
        disk.state = _text(read_file(db, entries, ".board.json"), "JSON string")
        db.state.update(obj(_decode(disk.state)))
    safe(entries, ".history")
    dirs, comments, history = [], [], []
    for path, node in entries.items():
        role = node["role"]
        if role == "item_dir":
            safe(entries, path)
            if node["type"] == "dir":
                dirs.append(path)
        elif role == "dir":
            safe(entries, path)
        elif role == "comment":
            comments.append(path)
        elif role == "history":
            history.append(path)
    history.sort(key=lambda p: int(re.search(r"\d+", p).group()))
    for path in history:
        events = _decode(read_file(db, entries, path))
        if not isinstance(events, list):
            fail("Expected a history batch array")
        for event in events:
            obj(event)
            event_id = event.get("id")
            if type(event_id) is not int or event_id < 1:
                fail("Invalid history event ID")
            db.events[event_id] = event
            disk.last_event = max(disk.last_event, event_id)

    def read_item(path, item_id, kind, parent):
        if item_id in db.items:
            fail("Duplicate item ID #%d at %s/%s" % (item_id, db.path, path))
        data = read_file(db, entries, path)
        try:
            if kind == "comment":
                try:
                    text = data.decode("utf-8")
                except UnicodeDecodeError:
                    raise Failure("Invalid UTF-8 in comment")
                fields = read_comment(text)
            else:
                fields = _decode(data)
        except Failure as error:
            fail("Cannot read " + db.path + "/" + path + ": " + str(error))
        obj(fields)["kind"] = kind
        row = item_fields(fields)
        row["id"], row["kind"] = item_id, kind
        _assign(row, "parent", parent["id"] if parent else None)
        _assign(row, "project", parent.get("project") if parent else item_id)
        _assign(row, "lane", item_id if kind == "lane" else (parent.get("lane") if parent else None))
        original = document(row)
        db.items[item_id], disk.paths[item_id], disk.documents[item_id] = row, path, original
        disk.fingerprints[str(item_id)] = fingerprint(row, original)
        return row

    removed = db.state.get("removed_files") or {}
    dirs.sort()  # Every parent path is a strict prefix of its descendants.
    parents = {}
    for directory in dirs:
        parent, _, name = directory.rpartition("/")
        kind = KINDS[entries[directory]["depth"] - 1]
        # A user file may keep a deleted project's directory nonempty.
        if name in removed and directory + "/" + kind + ".json" not in entries:
            continue
        parents[directory] = read_item(directory + "/" + kind + ".json", id_number(name or directory), kind,
                                       parents.get(parent) if parent else None)
    comments.sort()
    for path in comments:
        match = re.fullmatch(r"(.*)/comments/(\d+)\.md", path, re.S)
        directory, name = match.group(1), match.group(2)
        if directory not in parents:
            fail("Cannot read " + db.path + "/" + path)
        read_item(path, id_number(name), "comment", parents[directory])

    db.revision = max(disk.last_event, db.state.get("event_floor") or 0)
    for key in list(removed):
        raw = removed[key]
        item_id = id_number(key)
        if item_id in db.items:
            del db.state["removed_files"][key]  # A checkout restored this record.
        else:
            db.items[item_id] = item_fields(obj(raw))
            disk.archived[key] = raw
    return disk



def edits(db, disk):
    previous = db.state.get("fingerprints") or {}
    removed = sorted(id_number(key) for key in previous if key not in disk.fingerprints)
    changed = sorted(id_number(key) for key, index in disk.fingerprints.items()
                     if not same_fingerprint(previous.get(key), index))
    if not changed and not removed:
        return None
    return {"removed": removed, "changed": changed}


def reconcile(db, found):
    from . import engine
    previous = db.state.get("fingerprints") or {}
    tracker = engine.new(db, "files", "File edit", "")
    for item_id in found["removed"]:
        tracker.archive_file(item_id, previous[str(item_id)])
    for item_id in found["changed"]:
        tracker.record_file_edit(db.items[item_id], previous.get(str(item_id)) is None)
    tracker.refresh(sorted(db.items))


def item_path(row):
    path = str(row["project"])
    if row.get("lane") is not None:
        path += "/" + str(row["lane"])
    if row["kind"] == "task":
        path += "/" + str(row["id"])
    return path


def collect(db, disk):
    changes = {}
    archived = db.state.get("removed_files") or {}
    for item_id, row in db.items.items():
        key = str(item_id)
        if item_id in db.purged_items:
            if item_id in disk.paths:
                changes[disk.paths[item_id]] = None
            disk.fingerprints.pop(key, None)
        elif key in archived:
            # Keep JSON nulls in state, independently of absent keys in the row.
            raw = disk.archived.get(key)
            if raw is not None:
                # A historical archive can omit fields now supplied as defaults.
                # Overlay actual changes on the original serialized fields.
                initial = item_fields(raw)
                for field, value in row.items():
                    if field not in initial or not _same(value, initial[field]):
                        raw[field] = value
                for field in initial:
                    if field not in row:
                        if field in ITEM_NULLABLE:
                            raw[field] = None
                        else:
                            raw.pop(field, None)
                archived[key] = raw
            else:
                record = dict(row)
                for field in ITEM_NULLABLE:
                    if row.get(field) is None:
                        record[field] = None
                archived[key] = record
        else:
            data = document(row)
            moved = item_id in db.moved and disk.paths.get(item_id) is not None
            if data != disk.documents.get(item_id) or moved:
                if row["kind"] == "comment":
                    parent = db.items.get(row.get("parent"))
                    if parent is None:
                        fail("Comment #%d has no parent" % item_id)
                    path = item_path(parent) + "/comments/" + key + ".md"
                else:
                    path = item_path(row) + "/" + row["kind"] + ".json"
                if moved and disk.paths[item_id] != path:
                    changes[disk.paths[item_id]] = None
                elif disk.paths.get(item_id) and disk.paths[item_id] != path:
                    fail("Item path changed during request: " + path)
                if not disk.paths.get(item_id) and path in disk.entries:
                    fail("File changed during this request: " + path)
                changes[path] = data
                disk.fingerprints[key] = fingerprint(row, data)
    db.state["fingerprints"] = disk.fingerprints
    batches = {event_id // BATCH_SIZE for event_id in db.events if event_id > disk.last_event}
    batches.update(event_id // BATCH_SIZE for event_id in db.rewritten if event_id in db.events)
    batches.update(event_id // BATCH_SIZE for event_id in db.purged_events)
    for batch in sorted(batches):
        start = batch * BATCH_SIZE
        events = [_event(db.events[event_id]) for event_id in range(start, start + BATCH_SIZE)
                  if event_id in db.events]
        changes[".history/%d.json" % batch] = encode(events) if events else None
    state = encode(db.state)
    if state != disk.state:
        changes[".board.json"] = state
    return changes


def _event(event):
    return event


def journal_file(name):
    if name in (".board.json", ".gitignore") or re.fullmatch(r"\.history/[0-9]+\.json", name):
        return True
    role, _ = classify(name)
    return role in ("item", "unused_record", "comment")


def validate(entries, changes, old=None):
    for name, data in obj(changes).items():
        deleting = data is None and classify(name)[0] in ("item", "comment", "history")
        if not journal_file(name) or not (deleting or isinstance(data, str)):
            fail("Invalid file in Tasks transaction")
        current = safe(entries, name, "file")
        if old is not None:
            original = old.get(name)
            if (current and current["stamp"]) != (original and original["stamp"]):
                fail("File changed during this request. Retry after reading " + name)


def prepare_target(root, name):
    """A checkout need not honor the board lock. Recheck physical components at
    the point of publication, including when replaying an interrupted journal."""
    def unsafe():
        fail("Unsafe board path: " + name)
    if system.is_link(root) or system.realpath(root) != root:
        unsafe()
    parts = [part for part in name.split("/") if part]
    directory = root
    for part in parts[:-1]:
        next_dir = directory + "/" + part
        found = system.lstat(next_dir)
        if found and stat_module.S_ISLNK(found.st_mode):
            unsafe()
        if not found or not stat_module.S_ISDIR(found.st_mode):
            os.mkdir(next_dir, 0o700)
            system.fsync(directory)
        directory = next_dir
    target = system.lstat(directory + "/" + parts[-1])
    if target and not stat_module.S_ISREG(target.st_mode):
        unsafe()


def publish(root, changes):
    # Null entries delete only tracked documents. Replay is idempotent, and
    # directories containing anything else are left in place.
    directories = set()
    for name in sorted(changes):
        if changes[name] is None:
            directory = os.path.dirname(name)
            if directory != ".history":
                while directory:
                    directories.add(directory)
                    directory = os.path.dirname(directory)
            if system.lstat(root + "/" + name):
                prepare_target(root, name)
                os.remove(root + "/" + name)
                system.fsync(os.path.dirname(root + "/" + name))
            continue
        prepare_target(root, name)
        system.atomic(root + "/" + name, changes[name])
    for directory in sorted(directories, reverse=True):
        try:
            os.rmdir(root + "/" + directory)
        except OSError as error:
            if error.errno not in (errno.ENOENT, errno.ENOTEMPTY, errno.EEXIST):
                raise
        else:
            system.fsync(os.path.dirname(root + "/" + directory))
    os.remove(root + "/.pending.json")
    system.fsync(root)


def transaction(boardpath, write, fn):
    path, exists = prepare(boardpath, write)
    db = Board(path)
    if not exists:
        return fn(db)

    def locked():
        nonlocal db
        entries = snapshot(path, write)
        if safe(entries, ".pending.json", "file"):
            changes = _decode(read_file(db, entries, ".pending.json"))
            validate(entries, changes)
            publish(path, changes)
            entries = snapshot(path, write)
        disk = load(db, entries)
        edited = edits(db, disk)
        # Unchanged reads need only names, types and document bytes. When a read
        # discovers an edit it becomes a writer: take a fresh, versioned snapshot
        # before reconciliation, just as for an explicit mutation.
        if edited and not write:
            db = Board(path)
            disk = load(db, snapshot(path, True))
            edited = edits(db, disk)
        db.previous_revision = disk.last_event
        if edited:
            reconcile(db, edited)
        result = fn(db)
        if write or edited:
            from . import inquiries, reminders, timeouts
            reminders.schedule_leads(db)
            timeouts.schedule(db)
            inquiries.schedule(db)
            changes = collect(db, disk)
            if changes:
                current = snapshot(path, set(changes))
                if safe(current, ".pending.json", "file"):
                    fail("Unexpected pending Tasks transaction")
                validate(current, changes, disk.entries)
                system.atomic(path + "/.pending.json", encode(changes))
                publish(path, changes)
            attachments.sweep(db, db.sweep_all)
        return result

    try:
        return system.lock(path + "/.lock", locked)
    except RuntimeError as error:
        fail(str(error))
