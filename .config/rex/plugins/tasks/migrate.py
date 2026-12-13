"""Import legacy SQLite boards into the directory format, preserving IDs and cursors."""
import argparse
import hashlib
import json
import sqlite3
from contextlib import closing, contextmanager, ExitStack
from pathlib import Path

from files import Board, TABLES as AUXILIARY
import repository
from task_values import fail


MIGRATIONS = ("schema.sql", "coordination.sql", "scheduling.sql", "timeline.sql", "pane_names.sql",
              "reminders.sql", "project_inbox.sql", "repository.sql")


def upgrade(db, migrations=MIGRATIONS):
    # The caller holds the write transaction, including when a migration moves data.
    version = db.execute("PRAGMA user_version").fetchone()[0]
    if version > len(migrations):
        fail("Upgrade the Tasks plugin to read this database version")
    for i, filename in enumerate(migrations[version:], version + 1):
        statement = ""
        for line in Path(__file__).with_name(filename).read_text().splitlines(True):
            statement += line
            if sqlite3.complete_statement(statement):
                db.execute(statement)
                statement = ""
        if statement.strip():
            fail(f"Incomplete SQL migration: {filename}")
        db.execute(f"PRAGMA user_version={i}")


# Filter by the owning item, including archived records. Watches and notification
# cursors must travel with their items even when the contributor is no longer active.
ITEMS = "SELECT id FROM main.items WHERE project IN (SELECT id FROM chosen)"
EVENTS = f"SELECT id FROM main.events WHERE item IN ({ITEMS})"
TABLES = {
    "items": f"id IN ({ITEMS})",
    "events": f"id IN ({EVENTS})",
    "dependencies": f"dependent IN ({ITEMS})",
    "watchers": "1",
    "watches": f"item IN ({ITEMS})",
    "coordinators": f"project IN ({ITEMS})",
    "artifacts": f"item IN ({ITEMS})",
    "task_scopes": f"task IN ({ITEMS})",
    "reminders": f"project IN ({ITEMS})",
    "reminder_deliveries": f"event IN ({EVENTS})",
    "project_read_positions": f"project IN ({ITEMS})",
}


def projects(db):
    return dict(db.execute("SELECT id,title FROM items WHERE kind='project' ORDER BY id").fetchall())


@contextmanager
def snapshot(source):
    if not source.is_file():
        fail("Legacy database does not exist: " + str(source))
    with closing(sqlite3.connect(source.resolve().as_uri() + "?mode=ro", uri=True)) as original:
        with closing(sqlite3.connect(":memory:")) as db:
            original.backup(db)
            db.row_factory = sqlite3.Row
            db.execute("PRAGMA foreign_keys=ON")
            if db.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
                fail("Legacy database failed its integrity check")
            upgrade(db)
            if db.execute("PRAGMA foreign_key_check").fetchone():
                fail("Legacy database contains broken references")
            db.execute("CREATE TEMP TABLE chosen(id INTEGER PRIMARY KEY)")
            yield db


def populate(board, db, ids):
    # All destinations use the old global high-water marks, including split boards.
    db.execute("DELETE FROM chosen")
    db.executemany("INSERT INTO chosen VALUES(?)", [(i,) for i in ids])
    rows = {table: [dict(r) for r in db.execute(f"SELECT * FROM {table} WHERE {condition} ORDER BY rowid")]
            for table, condition in TABLES.items()}
    items = {r["id"]: r for r in rows["items"]}
    for r in items.values():
        for key in ("superseded_by", "parent", "lane", "project"):
            if r[key] is not None and r[key] not in items:
                fail("Linked projects must be imported into the same board")
    if any(link["prerequisite"] not in items for link in rows["dependencies"]):
        fail("Linked projects must be imported into the same board")
    floors = db.execute("""SELECT max(item_floor,(SELECT coalesce(max(id),0) FROM items)),
                           (SELECT revision FROM board_revision) FROM legacy_cursors""").fetchone()
    scope = db.execute("SELECT seq FROM sqlite_sequence WHERE name='task_scopes'").fetchone()
    # A retry matches the exact imported source content, even after new work was added.
    signature = hashlib.sha256(json.dumps([rows, list(floors), scope[0] if scope else 0],
                                           sort_keys=True).encode()).hexdigest()
    if board.state.get("sqlite_import") == signature:
        return {}
    if board.items or board.original_state:
        fail("Destination board already contains data: " + str(board.path))
    board.items = items
    board.events = {r["id"]: dict(r, changes=json.loads(r["changes"])) for r in rows["events"]}
    board.state.update({table: rows[table] for table in AUXILIARY})
    board.state.update(item_floor=floors[0], event_floor=floors[1], scope_floor=scope[0] if scope else 0,
                       sqlite_import=signature)
    return {table: len(data) for table, data in rows.items()}


def save_import(board):
    ignore = board.safe(".gitignore")
    extra = {}
    if ignore.exists():
        rules = ignore.read_text()
        if any(rule in {"!tasks.sqlite3", "!/tasks.sqlite3"} for rule in rules.splitlines()):
            # Carry forward a board's explicit Git opt-in. Locks, partial
            # transactions and unrelated files keep the existing ignore rules.
            extra[".gitignore"] = rules.rstrip("\n") + """
!/.board.json
!/.history/
!/.history/*.json
!/[0-9]*/
!/[0-9]*/**/
!/[0-9]*/**/project.json
!/[0-9]*/**/lane.json
!/[0-9]*/**/task.json
!/[0-9]*/**/comments/*.md
"""
    board.save(extra)


def convert_repository(board):
    with board.locked():
        if board.safe(".board.json").exists():
            return
        board.load()
        try:
            with snapshot(board.safe("tasks.sqlite3")) as db:
                populate(board, db, projects(db))
                save_import(board)
        except sqlite3.Error as exc:
            fail(f"Cannot convert legacy Tasks database: {exc}")


def move(source, destinations):
    paths, assigned = {}, set()
    for directory, ids in destinations:
        if assigned.intersection(ids) or len(set(ids)) != len(ids):
            fail("Each legacy project needs one destination")
        assigned.update(ids)
        paths.setdefault(repository.board(directory), set()).update(ids)
    report = {}
    with snapshot(source) as db, ExitStack() as locks:
        if assigned != projects(db).keys():
            fail("Map each legacy project to a destination, including archived projects")
        pending = []
        for path, ids in sorted(paths.items()):
            board = Board(path)
            locks.enter_context(board.locked())
            if (path / "tasks.sqlite3").exists() and (path / "tasks.sqlite3").resolve() != source.resolve():
                fail("Destination has a different legacy database: " + str(path))
            board.load()
            counts = populate(board, db, ids)
            if counts:
                pending.append(board)
                report[str(path)] = counts
        for board in pending:
            save_import(board)
    from reminders import ensure_clock
    for board in pending:
        ensure_clock(board)
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=repository.legacy())
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--list", action="store_true")
    mode.add_argument("--to", nargs="+", action="append", metavar="DIR_OR_ID",
                      help="destination directory followed by its project IDs; repeat for each directory")
    args = parser.parse_args()
    try:
        source = args.source.expanduser().resolve()
        if args.list:
            with closing(sqlite3.connect(source.as_uri() + "?mode=ro", uri=True)) as db:
                print(json.dumps(projects(db), indent=2, ensure_ascii=False))
        else:
            if any(len(group) < 2 for group in args.to):
                parser.error("--to needs a directory and at least one project ID")
            print(json.dumps(move(source, [(g[0], list(map(int, g[1:]))) for g in args.to]), indent=2))
    except (ValueError, OSError, sqlite3.Error) as exc:
        parser.exit(1, str(exc) + "\n")
