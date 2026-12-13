"""Move legacy host-board projects into repository boards without renumbering records."""
import argparse
import sqlite3
from contextlib import closing
from pathlib import Path

import reminders
import repository
from store import MIGRATIONS, connect, upgrade
from task_values import fail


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


def move(source, destinations):
    if not source.is_file():
        fail("Legacy database does not exist")
    # Opening without CREATE also permits harmless retries after the legacy store retired.
    with closing(sqlite3.connect(source.as_uri() + "?mode=rw", uri=True)) as probe:
        pending = projects(probe)
    if not pending:
        return {}
    paths = {}
    assigned = set()
    for directory, ids in destinations:
        path = repository.database(directory)
        if path == source or assigned.intersection(ids):
            fail("Each legacy project needs one destination")
        assigned.update(ids)
        paths.setdefault(path, set()).update(ids)
    if assigned != pending.keys():
        fail("Map each legacy project to a repository in the same cutover; unmatched IDs: "
             + str(sorted(assigned.symmetric_difference(pending))))

    with closing(sqlite3.connect(source.as_uri() + "?mode=rw", uri=True, timeout=10, isolation_level=None)) as db:
        db.execute("PRAGMA foreign_keys=ON")
        # With rollback journals, SQLite commits all attached databases together.
        # FULL sync also makes the multi-file commit recoverable after a power loss.
        for i, path in enumerate([source, *paths]):
            schema = "main" if i == 0 else f"repo{i}"
            if i:
                with closing(connect(path, migrating=True)):
                    pass
                db.execute(f"ATTACH DATABASE ? AS {schema}", (str(path),))
            if db.execute(f"PRAGMA {schema}.journal_mode").fetchone()[0] != "delete":
                fail("Migration requires SQLite DELETE journal mode for " + str(path))
            db.execute(f"PRAGMA {schema}.synchronous=FULL")
        db.execute("PRAGMA main.secure_delete=ON")
        db.execute("CREATE TEMP TABLE chosen(id INTEGER PRIMARY KEY)")
        report = {}
        with db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("PRAGMA defer_foreign_keys=ON")
            version = db.execute("PRAGMA main.user_version").fetchone()[0]
            upgrade(db, MIGRATIONS if version >= len(MIGRATIONS) else MIGRATIONS[:-1])
            if assigned != projects(db).keys():
                fail("Legacy projects changed. List them again before migrating")
            floor = db.execute("SELECT max(id),(SELECT coalesce(max(id),0) FROM events) FROM items").fetchone()
            for i, (path, ids) in enumerate(paths.items(), 1):
                schema = f"repo{i}"
                if db.execute(f"SELECT 1 FROM {schema}.items LIMIT 1").fetchone():
                    fail("Destination board already contains items: " + str(path))
                db.execute("DELETE FROM chosen")
                db.executemany("INSERT INTO chosen VALUES(?)", [(p,) for p in ids])
                counts = {}
                for table, condition in TABLES.items():
                    selection = f"SELECT * FROM main.{table} WHERE {condition}"
                    db.execute(f"INSERT INTO {schema}.{table} {selection}")
                    counts[table] = db.execute("SELECT changes()").fetchone()[0]
                    if db.execute(f"{selection} EXCEPT SELECT * FROM {schema}.{table} LIMIT 1").fetchone():
                        fail("Row verification failed for " + table)
                db.execute(f"UPDATE {schema}.legacy_cursors SET item_floor=?,event_floor=?", tuple(floor))
                if db.execute(f"PRAGMA {schema}.foreign_key_check").fetchone():
                    fail("A dependency or record links projects assigned to different repositories")
                if db.execute(f"PRAGMA {schema}.integrity_check").fetchone()[0] != "ok":
                    fail("Integrity check failed for " + str(path))
                report[str(path)] = counts
            db.execute("DELETE FROM chosen")
            db.executemany("INSERT INTO chosen VALUES(?)", [(p,) for p in assigned])
            for table, condition in reversed(TABLES.items()):
                if table != "watchers":
                    db.execute(f"DELETE FROM main.{table} WHERE {condition}")
            db.execute("DELETE FROM main.watchers")
            if any(db.execute(f"SELECT 1 FROM main.{table} LIMIT 1").fetchone() for table in TABLES):
                fail("The legacy database still has unassigned rows")
            # Fail closed if an old plugin tries to recreate a project in the retired host store.
            db.execute("PRAGMA main.user_version=2147483647")
        db.execute("VACUUM main")
    for path in paths:
        with closing(connect(path)) as board:
            reminders.ensure_clock(board)
    return report


if __name__ == "__main__":
    import json
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=repository.legacy())
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--list", action="store_true")
    mode.add_argument("--to", nargs="+", action="append", metavar="REPO_OR_ID",
                      help="repository path followed by its legacy project IDs; repeat for each repository")
    args = parser.parse_args()
    try:
        source = args.source.expanduser().resolve()
        if args.list:
            with closing(sqlite3.connect(source.as_uri() + "?mode=ro", uri=True)) as db:
                print(json.dumps(projects(db), indent=2, ensure_ascii=False))
        else:
            if any(len(group) < 2 for group in args.to):
                parser.error("--to needs a repository and at least one project ID")
            print(json.dumps(move(source, [(g[0], list(map(int, g[1:]))) for g in args.to]), indent=2))
    except (ValueError, OSError, sqlite3.Error) as exc:
        parser.exit(1, str(exc) + "\n")
