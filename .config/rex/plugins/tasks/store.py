"""Transactional JSON API for the Rex agent task tracker."""
import json
import os
import re
import sqlite3
import sys
from collections import deque
from contextlib import closing
from graphlib import CycleError, TopologicalSorter
from itertools import islice
from pathlib import Path

import coordination
import reminders
import repository
import scheduling
import timeline
import transport
from task_values import event_record, fail, number, page_size

CLOSED = {"done", "cancelled", "superseded"}
CLOSED_SQL = "(" + ", ".join(f"'{value}'" for value in sorted(CLOSED)) + ")"
UNFINISHED_SQL = f"effective_status NOT IN {CLOSED_SQL}"
STATUSES = CLOSED | {"backlog", "todo", "blocked", "in progress", "in review", "integrating"}
KINDS = {"project", "lane", "task", "comment"}
PREREQUISITES = """
    FROM inputs g JOIN items i ON i.id=g.prerequisite
    WHERE g.dependent=? AND g.relation IN ('requires','project requires')"""
READS = {"search", "reminders", "get", "list", "dependencies", "revision", "history", "timeline", "event", "screen"} | coordination.READS | scheduling.READS
PAGING = {"limit", "cursor"}
FIELDS = {"title", "description", "color", "icon", "status", "superseded_by"}
OPTIONS = {
    "create": FIELDS | {"kind", "parent"}, "update": FIELDS | {"id", "version"},
    "delete": {"id", "version"},
    "depend": {"id", "requires"}, "undepend": {"id", "requires"},
    "get": {"id"}, "list": PAGING | {"kind", "parent", "project", "lane", "status"},
    "dependencies": PAGING | {"id"}, "history": PAGING | {"id"}, "event": {"id", "live"},
    "timeline": PAGING | {"id", "actor_event"},
    "search": PAGING | {"id", "tab", "actor_event", "query", "hide_finished"},
    "screen": PAGING | {"id", "tab", "since", "since_watch", "folded", "actor_event", "timeout", "hide_finished"},
    "revision": {"id", "since", "timeout"},
    **coordination.OPTIONS, **scheduling.OPTIONS, **reminders.OPTIONS,
}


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


def connect(path=None, *, migrating=False):
    os.umask(0o077)
    path = path if path is not None else repository.database()
    repository.prepare(path)
    db = sqlite3.connect(path, timeout=5, isolation_level=None)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA foreign_keys=ON")
    try:
        if db.execute("PRAGMA user_version").fetchone()[0] != len(MIGRATIONS):
            with db:
                db.execute("BEGIN IMMEDIATE")
                upgrade(db)
        legacy = repository.legacy()
        if not migrating and path != legacy and legacy.is_file() and not db.execute("SELECT 1 FROM items LIMIT 1").fetchone():
            with closing(sqlite3.connect(legacy.as_uri() + "?mode=ro", uri=True)) as previous:
                has_items = previous.execute("SELECT 1 FROM sqlite_master WHERE name='items'").fetchone()
                if has_items and previous.execute("SELECT 1 FROM items LIMIT 1").fetchone():
                    fail("Found an existing host board. Run the Tasks plugin’s migrate.py --list and assign its projects to repositories")
    except Exception:
        db.close()
        raise
    return db


def clean(value, key):
    if not isinstance(value, str):
        fail(f"{key} must be text")
    if key == "pane_name":
        # Terminal titles can include control characters or a Codex activity spinner.
        value = re.sub(r"[\x00-\x1f\x7f-\x9f]+", " ", value).strip()
        return re.sub(r"^[\u2800-\u28ff]\s+", "", value)
    if key in {"title", "agent", "icon"}:
        value = value.strip()
        if any(ord(c) < 32 or 127 <= ord(c) <= 159 for c in value):
            fail(f"{key} must be a single line")
    if key in {"agent", "title"} and not value:
        fail(f"{key} cannot be empty")
    if key == "color" and value and not re.fullmatch(r"#[0-9a-fA-F]{6}", value):
        fail("color must be #RRGGBB or empty")
    return value


def status(value):
    if value == "superseeded":
        return "superseded"
    if value not in STATUSES:
        fail("status must be one of " + ", ".join(sorted(STATUSES)))
    return value


class Tracker:
    def __init__(self, db, block="", agent="", pane_name=""):
        self.db, self.block, self.agent = db, block, agent
        self.pane_name = clean(pane_name, "pane_name")

    def item(self, item_id, kinds=KINDS, archived=False):
        row = self.db.execute("SELECT * FROM items WHERE id=?", (number(item_id, "id"),)).fetchone()
        if not row or row["kind"] not in kinds or (row["deleted"] and not archived):
            fail("No matching item #" + str(item_id))
        return dict(row)

    def log(self, row, action, changes):
        result = self.db.execute("""
            INSERT INTO events(id,item, project, lane, parent, kind, action, block_id, agent, pane_name, changes)
            VALUES((SELECT revision+1 FROM board_revision),?,?,?,?,?,?,?,?,?,?)""", (row["id"], row["project"], row["lane"], row["parent"],
            row["kind"], action, self.block, self.agent, self.pane_name, json.dumps(changes, ensure_ascii=False)))
        self.db.execute("UPDATE items SET version=?, block_id=?, agent=?, pane_name=? WHERE id=?",
                        (result.lastrowid, self.block, self.agent, self.pane_name, row["id"]))
        return result.lastrowid

    def change(self, item, fields, action):
        changes = {k: [item[k], v] for k, v in fields.items() if item[k] != v}
        if changes:
            setters = ", ".join(k + "=?" for k in changes)
            self.db.execute(f"UPDATE items SET {setters} WHERE id=?",
                            [fields[k] for k in changes] + [item["id"]])
            self.log(item, action, changes)
        return bool(changes)

    def refresh(self, roots):
        # Visit only the affected closure. A derived transition has the same actor
        # and transaction as its cause, even through project and replacement chains.
        graph = TopologicalSorter()
        visited, pending = set(), deque(roots)
        while pending:
            item_id = pending.popleft()
            if item_id in visited:
                continue
            visited.add(item_id)
            graph.add(item_id)
            for (dependent,) in self.db.execute(
                    "SELECT DISTINCT dependent FROM inputs WHERE prerequisite=?", (item_id,)):
                graph.add(dependent, item_id)
                pending.append(dependent)
        try:
            ordered = list(graph.static_order())
        except CycleError:
            fail("This change creates a dependency cycle")
        for item_id in ordered:
            item = self.item(item_id)
            stats = self.db.execute(f"""
                SELECT count(CASE WHEN relation='child' THEN 1 END) AS total,
                    count(CASE WHEN relation='child' AND i.effective_status IN {CLOSED_SQL} THEN 1 END) AS completed,
                    count(CASE WHEN relation IN ('requires','project requires')
                         AND i.satisfied=0 THEN 1 END) AS unmet,
                    count(CASE WHEN relation='replacement' AND i.satisfied=0 THEN 1 END) AS waiting
                FROM inputs JOIN items i ON i.id=prerequisite WHERE dependent=?""", (item_id,)).fetchone()
            total, completed, unmet, waiting = stats
            state = item["status"]
            if item["kind"] in {"project", "lane"}:
                state = "done" if total and total == completed else "open"
            if unmet and (item["kind"] == "project" or state not in CLOSED):
                state = "unmet prerequisites"
            satisfied = state == "done" or (state == "superseded" and not waiting)
            self.change(item, {"effective_status": state, "satisfied": int(satisfied),
                               "total": total, "completed": completed}, "state")

    def fields(self, args, item):
        kind = item["kind"]
        fields = {}
        for key in FIELDS & args.keys():
            if key in {"status", "superseded_by"}:
                if kind != "task":
                    fail(f"{key} applies only to tasks")
                if key == "status":
                    fields[key] = status(args[key])
                else:
                    fields[key] = self.item(args[key], {"task"})["id"]
            else:
                if kind == "comment" and key != "description":
                    fail("Comments use description for the body")
                fields[key] = clean(args[key], key)
        if kind == "comment" and not fields.get("description", item.get("description", "")).strip():
            fail("A comment needs a body")
        if kind != "comment" and not fields.get("title", item.get("title", "")):
            fail("A title is required")
        if kind == "task":
            state = fields.get("status", item.get("status", "backlog"))
            if state == "superseded":
                if not fields.get("superseded_by", item.get("superseded_by")):
                    fail("A superseded task needs superseded_by")
            elif "superseded_by" in fields:
                fail("Set status to superseded when specifying superseded_by")
            else:
                fields["superseded_by"] = None
        return fields

    def create(self, args):
        kind = args.get("kind")
        if kind not in KINDS:
            fail("Choose project, lane, task or comment")
        data = {"kind": kind, "block_id": self.block, "agent": self.agent}
        if kind == "project":
            if "parent" in args:
                fail("A project has no parent")
        else:
            parents = {"lane": {"project"}, "task": {"lane"}, "comment": {"project", "lane", "task"}}
            parent = self.item(args.get("parent"), parents[kind])
            data.update(parent=parent["id"], project=parent["project"], lane=parent["lane"])
        if kind == "task":
            data["status"] = "backlog"
        data.update(self.fields(args, data))
        if kind == "task" and data["status"] in {"in progress", "in review", "integrating"}:
            data.update(owner_block=self.block, owner_agent=self.agent, owner_pane_name=self.pane_name)
        keys = ", ".join(data)
        marks = ", ".join("?" for _ in data)
        item_id = self.db.execute(f"""
            INSERT INTO items(id,{keys})
            SELECT max(item_floor,(SELECT coalesce(max(id),0) FROM items))+1,{marks}
            FROM legacy_cursors""", list(data.values())).lastrowid
        if kind in {"project", "lane"}:
            self.db.execute(f"UPDATE items SET {kind}=? WHERE id=?", (item_id, item_id))
        row = self.item(item_id)
        self.log(row, "created", {k: [None, v] for k, v in row.items() if v not in ("", None, 0)})
        if kind != "comment":
            self.refresh([item_id])
        return self.item(item_id)

    def delete_project(self, item):
        if item["kind"] != "project":
            fail("Only projects can be deleted")
        pid = item["id"]
        self.db.execute("UPDATE reminders SET status='cancelled' WHERE project=? AND status='scheduled'", (pid,))
        # Capture external consumers before archiving removes their inputs.
        affected = [r[0] for r in self.db.execute("""
            SELECT DISTINCT dependent FROM inputs g
            JOIN items req ON req.id=g.prerequisite JOIN items dep ON dep.id=g.dependent
            WHERE req.project=? AND dep.project<>?""", (pid, pid))]
        detached = self.db.execute("""
            SELECT d.dependent, d.prerequisite FROM dependencies d
            JOIN items p ON p.id=d.prerequisite JOIN items i ON i.id=d.dependent
            WHERE p.project=? AND i.project<>? AND i.deleted=0""", (pid, pid)).fetchall()
        for dependent, prerequisite in detached:
            self.log(self.item(dependent), "undepend", {"requires": [prerequisite, None]})
            self.db.execute("DELETE FROM dependencies WHERE dependent=? AND prerequisite=?",
                            (dependent, prerequisite))
        for row in self.db.execute("SELECT * FROM items WHERE project=? AND deleted=0 ORDER BY id", (pid,)):
            self.change(row, {"deleted": 1}, "deleted")
        self.refresh(affected)
        return {"deleted": pid}

    def mutate(self, op, args):
        if op == "create":
            return self.create(args)
        item = self.item(args.get("id"))
        if "version" in args and number(args["version"], "version") != item["version"]:
            fail("Version changed. Read the item and retry")
        if op == "delete":
            return self.delete_project(item)
        if op == "update":
            if not (FIELDS & args.keys()):
                fail("Specify a field to update")
            fields = self.fields(args, item)
            if "status" in fields and fields["status"] in {"todo", "backlog"}:
                fields.update(owner_block="", owner_agent="", owner_pane_name="")
            elif fields.get("status") == "blocked" and item["status"] in CLOSED:
                fields.update(owner_block="", owner_agent="", owner_pane_name="")
            elif fields.get("status") in {"in progress", "in review", "integrating"} and (
                    not item["owner_block"] or item["status"] in CLOSED):
                fields.update(owner_block=self.block, owner_agent=self.agent, owner_pane_name=self.pane_name)
            changed = self.change(item, fields, "updated")
            if changed and {"status", "superseded_by"} & args.keys():
                self.refresh([item["id"]])
        else:
            if item["kind"] not in {"task", "project"}:
                fail("Dependencies belong to tasks or projects")
            req = self.item(args.get("requires"), {item["kind"]})["id"]
            pair = (item["id"], req)
            if op == "depend":
                changed = self.db.execute("INSERT OR IGNORE INTO dependencies VALUES(?,?)", pair).rowcount
            else:
                changed = self.db.execute("DELETE FROM dependencies WHERE dependent=? AND prerequisite=?", pair).rowcount
            if changed:
                self.log(item, op, {"requires": [None, req] if op == "depend" else [req, None]})
                # Project prerequisites are also inputs of every task in that project.
                roots = [item["id"]]
                if item["kind"] == "project":
                    roots.extend(r[0] for r in self.db.execute(
                        "SELECT id FROM items WHERE project=? AND kind='task' AND deleted=0", (item["id"],)))
                self.refresh(roots)
        return self.item(item["id"])

    def page(self, query, params, cursor_column, args, newest=False):
        limit = page_size(args)
        if "cursor" in args:
            cursor = number(args["cursor"], "cursor")
            query += f" AND {cursor_column} {'<' if newest else '>'} ?"
            params.append(cursor)
        query += f" ORDER BY {cursor_column} {'DESC' if newest else 'ASC'} LIMIT ?"
        rows = [dict(row) for row in self.db.execute(query, params + [limit + 1])]
        page = {"items": rows[:limit], "count": min(limit, len(rows))}
        if len(rows) > limit:
            page["next_cursor"] = rows[limit - 1]["id"]
        return page

    def listing(self, args):
        kind = args.get("kind")
        if kind not in KINDS:
            fail("Specify the kind to list")
        query, params = "SELECT * FROM items WHERE deleted=0 AND kind=?", [kind]
        if kind != "comment" and args.get("hide_finished"):
            query += " AND " + UNFINISHED_SQL
        for key in ("parent", "project", "lane"):
            if key in args:
                query += f" AND {key}=?"
                params.append(number(args[key], key))
        if "status" in args:
            value = args["status"]
            if value == "superseeded":
                value = "superseded"
            if value not in STATUSES | {"open", "unmet prerequisites"}:
                fail("Unknown status")
            query += " AND effective_status=?"
            params.append(value)
        return self.page(query, params, "id", args, newest=kind == "comment")

    def projects(self, args):
        # Browse active projects first, newest first within each group.
        closed = f"(effective_status IN {CLOSED_SQL})"
        where = ["kind='project'", "deleted=0"]
        params = []
        if args.get("hide_finished"):
            where.append(UNFINISHED_SQL)
        if "cursor" in args:
            last = self.item(args["cursor"], {"project"}, archived=True)
            where.append(f"({closed}, -id) > (?, ?)")
            params.extend([last["effective_status"] in CLOSED, -last["id"]])
        limit = page_size(args)
        rows = [dict(r) for r in self.db.execute(f"""
            SELECT * FROM items WHERE {' AND '.join(where)}
            ORDER BY {closed}, id DESC LIMIT ?""", [*params, limit + 1])]
        page = {"items": rows[:limit], "count": min(limit, len(rows))}
        if len(rows) > limit:
            page["next_cursor"] = rows[limit - 1]["id"]
        coordination.mark_watches(self, page["items"])
        return page

    def event_scope(self, args):
        where, params = "", []
        if "id" in args:
            item = self.item(args["id"], archived=True)
            column = item["kind"]
            if column in {"project", "lane"}:
                where = f" AND e.{column}=?"
                params.append(item["id"])
            else:
                where = " AND (e.item=? OR e.parent=?)"
                params.extend([item["id"], item["id"]])
        return where, params

    def history(self, args):
        where, params = self.event_scope(args)
        page = self.page("SELECT e.* FROM events e WHERE 1=1" + where, params, "e.id", args, newest=True)
        page["items"] = [event_record(row) for row in page["items"]]
        return page

    def dependencies(self, args):
        item = self.item(args.get("id"), {"project", "task"})
        # A task can depend on another task directly and on a project via its parent.
        return self.page("SELECT i.id,i.kind,i.title,i.effective_status,i.satisfied,g.relation" + PREREQUISITES,
            [item["id"]], "i.id", args)

    def activity(self, item):
        comments = self.db.execute("""
            SELECT agent, block_id, pane_name, substr(description,1,241) AS body FROM items
            WHERE parent=? AND kind='comment' AND deleted=0 ORDER BY id DESC LIMIT 2""", (item["id"],))
        excerpts = [dict(row) for row in comments]
        for excerpt in excerpts:
            if len(excerpt["body"]) > 240:
                excerpt["body"] = excerpt["body"][:240]
                excerpt["truncated"] = True
        if excerpts:
            item["recent_comments"] = excerpts
        events = self.history({"id": item["id"], "limit": 2})["items"]
        item["recent_history"] = []
        for event in events:
            change = event["changes"].get("effective_status") or event["changes"].get("status") or {}
            entry = {k: event[k] for k in ("action", "kind", "item", "agent", "block_id", "pane_name", "at")}
            if change.get("after"):
                entry["status"] = change["after"]
            item["recent_history"].append(entry)

    def tree(self, args, project=None):
        limit = page_size(args)
        branches = clean(args.get("folded", ""), "folded")
        folded = {number(int(s), "folded ID") for s in branches.split(",") if s}
        visibility = " AND " + UNFINISHED_SQL if args.get("hide_finished") else ""
        path = []
        if "cursor" in args:
            last = self.item(args["cursor"], {"project", "lane", "task"}, archived=True)
            if project is not None and last["project"] != project:
                fail("Cursor belongs to another project")
            path = list(dict.fromkeys(v for v in (last["project"], last["lane"], last["id"]) if v))

        # Resume the three indexed sibling scans at the cursor's ancestry. A
        # collapsed project costs one row, regardless of how many tasks it has.
        def walk(kind, parent, route):
            start = route[0] if route else 0
            scoped = kind == "project" and project is not None
            rows = self.db.execute(f"""
                SELECT * FROM items WHERE parent IS ? AND kind=? AND deleted=0 AND id>=?{visibility}
                {"AND id=?" if scoped else ""} ORDER BY id""",
                (parent, kind, start, project) if scoped else (parent, kind, start))
            for row in rows:
                same = row["id"] == start
                if not same:
                    yield dict(row)
                if kind != "task" and row["id"] not in folded:
                    child = "lane" if kind == "project" else "task"
                    yield from walk(child, row["id"], route[1:] if same else [])

        rows = list(islice(walk("project", None, path), limit + 1))
        result = {"items": rows[:limit], "count": min(limit, len(rows))}
        if len(rows) > limit:
            result["next_cursor"] = rows[limit - 1]["id"]
        context = []
        if rows:
            first = rows[0]
            for ancestor in (first["project"], first["lane"]):
                if ancestor and ancestor != first["id"]:
                    context.append(self.item(ancestor))
        if context:
            result["context"] = context
        for item in context + result["items"]:
            self.tree_properties(item)
            if item["parent"]:
                sibling = self.db.execute(f"""
                    SELECT 1 FROM items WHERE parent=? AND kind=? AND deleted=0 AND id>?{visibility} LIMIT 1""",
                    (item["parent"], item["kind"], item["id"])).fetchone()
                item["last_child"] = sibling is None
        return result

    def tree_properties(self, item):
        if item["effective_status"] == "unmet prerequisites":
            # The tree needs one name and the total. Full records page through every prerequisite.
            blocker = self.db.execute(
                "SELECT i.id,i.kind,substr(i.title,1,160) AS title,count(*) OVER () AS count"
                + PREREQUISITES + " AND i.satisfied=0 ORDER BY i.kind='project',i.id LIMIT 1",
                (item["id"],)).fetchone()
            if blocker:
                item["blocker"] = dict(blocker)
        if item["kind"] == "project":
            item["coordinator"] = coordination.coordinator(self, item["id"])
        self.activity(item)

    def search(self, args):
        needle = clean(args.get("query"), "query").strip().casefold()
        if not needle:
            fail("Enter a search query")
        if args.get("tab") == "tree":
            # The board search includes folded work and comments. Match before paging.
            self.db.create_function("contains_text", 1, lambda value: needle in str(value or "").casefold())
            visibility = ""
            if args.get("hide_finished"):
                # Comments follow the visibility of the work item they belong to.
                visibility = f""" AND {UNFINISHED_SQL} AND (kind!='comment' OR EXISTS (
                    SELECT 1 FROM items parent WHERE parent.id=items.parent AND {UNFINISHED_SQL}))"""
            params = []
            if "id" in args:
                params.append(self.item(args["id"], {"project"})["id"])
                visibility += " AND project=?"
            result = self.page(f"""SELECT * FROM items WHERE deleted=0{visibility} AND contains_text(
                kind || ' #' || id || ' ' || title || ' ' || description || ' ' || effective_status || ' ' ||
                agent || ' ' || owner_agent || ' ' || pane_name || ' ' || owner_pane_name)""", params, "id", args)
            for item in result["items"]:
                self.tree_properties(item)
            coordination.mark_watches(self, result["items"])
            return result

        # Scoped screens own their visibility rules, ordering and opaque cursors
        # (especially watches and ready work). Scan past empty batches on the board host.
        page = {key: val for key, val in args.items() if key != "query"}
        while True:
            data = self.read("screen", page)
            if data.get("deleted"):
                fail("Record was deleted")
            matches = [row for row in data.get("items", []) if any(
                needle in str(row.get(key) or "").casefold() for key in (
                    "title", "description", "kind", "id", "effective_status", "agent", "owner_agent",
                    "pane_name", "owner_pane_name", "at", "block_id", "action", "changes", "summary",
                    "detail", "subject_title", "category", "notification", "path", "repo", "location", "relation"))]
            cursor = data.get("next_cursor")
            if matches or cursor is None:
                result = {"items": matches, "count": len(matches)}
                if cursor is not None:
                    result["next_cursor"] = cursor
                return result
            page["cursor"] = cursor

    def read(self, op, args):
        if op == "search":
            return self.search(args)
        if op == "get":
            item = self.item(args.get("id"))
            if item["kind"] == "project":
                item["coordinator"] = coordination.coordinator(self, item["id"])
            return item
        if op == "list":
            return self.listing(args)
        if op == "history":
            return self.history(args)
        if op == "timeline":
            return timeline.page(self, args)
        if op == "event":
            row = self.db.execute("SELECT * FROM events WHERE id=?", (number(args.get("id"), "id"),)).fetchone()
            if row is None:
                fail("No matching history entry")
            event = event_record(row)
            if args.get("live"):
                event["revision"] = self.db.execute("SELECT revision FROM board_revision").fetchone()[0]
            return event
        if op == "dependencies":
            return self.dependencies(args)
        revision = self.db.execute("SELECT revision FROM board_revision").fetchone()[0]
        revisions = {"revision": revision}
        since = args.get("since")
        if since is not None and (type(since) is not int or since < 0):
            fail("since must be a nonnegative event ID")
        if since is not None and since < revision:
            scope = {"id": args["id"]} if "id" in args else {}
            events = timeline.page(self, dict(scope, limit=1), after=since)["items"]
            if events:
                revisions["activity"] = {k: events[0][k] for k in (
                    "id", "agent", "pane_name", "summary", "subject_id", "subject_title")}
        if op == "revision":
            return revisions
        _, watch_revision = coordination.watch_state(self)
        if watch_revision:
            revisions["watch_revision"] = watch_revision
        if args.get("since") == revision and args.get("since_watch", 0) == watch_revision:
            return revisions
        page = {k: args[k] for k in PAGING & args.keys()}
        header = None
        if "id" in args:
            header = self.item(args["id"], archived=True)
            if header["deleted"]:
                return dict(revisions, deleted=True)
            page["id"] = header["id"]
        tab = args.get("tab", "details" if header and header["kind"] == "comment" else "work")
        project_view = not header or header["kind"] == "project"
        if tab == "projects" and not header:
            result = self.projects(args)
        elif tab == "tree" and project_view:
            result = self.tree(args, header["id"] if header else None)
            coordination.mark_watches(self, result.get("context", []) + result["items"])
        elif tab == "ready" and project_view:
            if header:
                page["project"] = header["id"]
            result = scheduling.ready_page(self, page)
            coordination.mark_watches(self, result["items"])
        elif tab in {"scopes", "conflicts"} and header:
            result = scheduling.run(self, tab, page)
        elif tab == "inbox" and project_view:
            if header:
                page["project"] = header["id"]
            result = coordination.notification_page(self, page)
        elif tab == "artifacts" and header:
            result = coordination.artifact(self, "artifacts", page)
        elif tab == "details" and header:
            self.activity(header)
            result = {}
        elif tab == "timeline":
            if "actor_event" in args:
                page["actor_event"] = args["actor_event"]
            result = timeline.page(self, page)
        elif tab == "history":
            result = self.history(page)
        elif tab == "dependencies":
            result = self.dependencies(page)
        else:
            if tab == "comments" and header:
                kind = "comment"
            elif tab == "work" and (not header or header["kind"] != "comment"):
                kind = {"project": "lane", "lane": "task", "task": "comment"}[header["kind"]] if header else "project"
            else:
                fail("Unknown view")
            if header:
                page["parent"] = header["id"]
            result = self.listing(dict(page, kind=kind, hide_finished=args.get("hide_finished")))
        result.update(revisions)
        if header:
            coordination.mark_watches(self, [header])
            if header["kind"] == "project":
                header["coordinator"] = coordination.coordinator(self, header["id"])
            result["item"] = header
        return result

    def run(self, request):
        if not isinstance(request, dict):
            fail("Expected a JSON object")
        args = request.copy()
        op = args.pop("op", None)
        if op not in OPTIONS:
            fail("Choose an operation: " + ", ".join(sorted(OPTIONS)))
        unknown = args.keys() - OPTIONS[op]
        if unknown:
            fail("Unknown field for " + op + ": " + ", ".join(sorted(unknown)))
        if "hide_finished" in args and type(args["hide_finished"]) is not bool:
            fail("hide_finished must be a boolean")
        if op == "wait":
            return coordination.wait_for_inbox(self, args)
        if op in {"screen", "revision"} and "timeout" in args:
            coordination.wait_for_revision(self, args, op == "screen")
        write = op not in READS
        if write:
            if not self.block.startswith("block:") or not self.block[6:]:
                fail("A mutation needs its originating Rex block")
            self.agent = clean(self.agent, "agent")
        with self.db:
            self.db.execute("BEGIN IMMEDIATE" if write else "BEGIN")
            if op in reminders.OPTIONS:
                return reminders.run(self, op, args)
            if op in scheduling.OPTIONS:
                return scheduling.run(self, op, args)
            if op in coordination.OPTIONS:
                return coordination.run(self, op, args)
            return self.mutate(op, args) if write else self.read(op, args)


def local_request(block, agent, request, pane_name=""):
    if not isinstance(request, dict):
        fail("Expected a JSON object")
    directory = request.pop("directory", None)
    directory = request.pop("repository", None) or directory
    db = connect(repository.database(directory))
    try:
        tracker = Tracker(db, block, agent, pane_name)
        op = request.get("op") if isinstance(request, dict) else None
        if op in {"wait", "screen", "revision"}:
            reminders.ensure_clock(db)
            return tracker.run(request)
        result = tracker.run(request)
        reminders.ensure_clock(db, schedule_changed=op in {"remind", "cancel_reminder", "delete"})
        return result
    finally:
        db.close()


if __name__ == "__main__":
    serving = sys.argv[1:] == ["--stdio"]
    try:
        request = json.load(sys.stdin)
        if serving:
            result = {"protocol": transport.PROTOCOL, "result": local_request(*transport.receive(request))}
        else:
            if not isinstance(request, dict):
                fail("Expected a JSON object")
            board = request.pop("board", "local")
            pane_name = request.pop("pane_name", "")
            block, agent = (sys.argv[1:] + ["", ""])[:2]
            viewer = sys.argv[3:] == ["--viewer"]
            if board == "local":
                # Viewers opened before repository routing still send their original source block.
                if not request.get("repository") and not request.get("directory") and agent.endswith(" (board)") and transport.BLOCK.fullmatch(block):
                    request["directory"] = repository.pane_directory(block)
                result = local_request(block, agent, request, pane_name)
                if viewer:
                    import socket
                    result["route"] = {"origin": socket.gethostname().split(".")[0]}
            else:
                result = transport.forward(board, block, agent, request, viewer=viewer, pane_name=pane_name)
        print(json.dumps(result, ensure_ascii=False))
    except (ValueError, TypeError, sqlite3.Error, OSError) as exc:
        if serving:
            print(json.dumps({"protocol": transport.PROTOCOL, "error": str(exc)}))
            sys.exit(0)
        print(str(exc), file=sys.stderr)
        sys.exit(1)
