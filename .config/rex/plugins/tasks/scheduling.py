"""Ready work and repo-relative scope reservations inside a Tracker transaction."""
import re

from task_values import event_record, fail, number, page_size

READS = {"queue", "scopes", "conflicts"}
OPTIONS = {
    "claim": {"project", "lane"},
    "queue": {"project", "lane", "limit", "cursor", "revision"},
    "prioritize": {"id", "priority", "version"},
    "scope": {"id", "repo", "path", "version"},
    "unscope": {"id", "repo", "path", "version"},
    "scopes": {"id", "limit", "cursor"},
    "conflicts": {"id", "limit", "cursor"},
}


def scope_key(args):
    repo, path = args.get("repo"), args.get("path")
    # A portable repository label, optionally namespaced, shared by all projects.
    if not isinstance(repo, str) or not re.fullmatch(
        r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*", repo
    ) or any(part in {".", ".."} for part in repo.split("/")):
        fail("repo must be a repository name or a slash-separated repository label")
    if not isinstance(path, str) or not path or path.startswith("/") or "\\" in path:
        fail("path must be a repo-relative POSIX path or '.' for the repo root")
    if any(ord(c) < 32 or 127 <= ord(c) <= 159 for c in path):
        fail("path must be a single repo-relative POSIX path")
    parts = path.split("/")
    if ".." in parts:
        fail("path cannot contain '..'")
    path = "/".join(part for part in parts if part not in {"", "."}) or "."
    if re.match(r"^[A-Za-z]:", path) or path == "~" or path.startswith("~/"):
        fail("path must be repo-relative")
    return repo.lower(), path


def ready_rows(tracker, args, limit):
    clauses = ["q.kind='task'", "q.deleted=0", "q.effective_status='todo'"]
    params = []
    project = lane = None
    if "project" in args:
        project = tracker.item(args["project"], {"project"})["id"]
        clauses.append("q.project=?")
        params.append(project)
    if "lane" in args:
        lane = tracker.item(args["lane"], {"lane"})
        if project is not None and lane["project"] != project:
            fail("Lane belongs to another project")
        clauses.append("q.lane=?")
        params.append(lane["id"])
    if "cursor" in args:
        # The event fixes both sort keys even if the boundary task is claimed,
        # archived or reprioritized between requests.
        cursor = number(args["cursor"], "cursor")
        row = tracker.db.execute("""
            SELECT * FROM events WHERE id=? AND kind='task'
            AND action IN ('created','prioritized')""", (cursor,)).fetchone()
        if row is None or (project and row["project"] != project) or (lane and row["lane"] != lane["id"]):
            fail("Cursor does not belong to this queue")
        change = event_record(row)["changes"].get("priority")
        priority = change["after"] if change else 0
        clauses.append("q.priority <= ? AND (q.priority < ? OR q.id > ?)")
        params.extend([priority, priority, row["item"]])
    # Materialize the small set of holder IDs once per query. The scope index
    # can then seek by (holder, repo) instead of scanning all declarations in
    # the repo for every ready candidate.
    clauses.append("""NOT EXISTS (SELECT 1 FROM task_scope_conflicts WHERE requester=q.id
                                AND task IN (SELECT id FROM reserving_tasks))""")
    query = "SELECT q.* FROM items q WHERE " + " AND ".join(clauses)
    return [dict(row) for row in tracker.db.execute(
        query + " ORDER BY q.priority DESC, q.id ASC LIMIT ?", params + [limit]
    )]


def ready_page(tracker, args):
    """The board can omit the project to see all ready work on this Rex host."""
    limit = page_size(args)
    revision = tracker.db.execute("SELECT coalesce(max(id),0) FROM events").fetchone()[0]
    if "revision" in args and (type(args["revision"]) is not int or args["revision"] != revision):
        fail("Queue revision changed. Restart at the first page")
    rows = ready_rows(tracker, args, limit + 1)
    page = {"items": rows[:limit], "count": min(len(rows), limit), "revision": revision}
    if len(rows) > limit:
        page["next_cursor"] = tracker.db.execute("""
            SELECT id FROM events WHERE item=? AND kind='task'
            AND action IN ('created','prioritized') ORDER BY id DESC LIMIT 1""",
            (rows[limit - 1]["id"],)).fetchone()[0]
    return page


def conflicts(tracker, task, args):
    # Two declarations on the requester can intersect the same held scope.
    return tracker.page("""
        SELECT DISTINCT c.id,c.task,c.project,c.lane,c.title,c.repo,c.path,c.owner_block,c.owner_agent,c.status,
            CASE WHEN i.owner_block='' THEN i.pane_name ELSE i.owner_pane_name END AS owner_pane_name
        FROM task_scope_conflicts c JOIN items i ON i.id=c.task WHERE c.requester=?""", [task], "c.id", args)


def change_scope(tracker, op, item, args):
    repo, path = scope_key(args)
    key = (item["id"], repo, path)
    if op == "scope":
        changed = tracker.db.execute("""
            INSERT INTO task_scopes(task,repo,path) VALUES(?,?,?)
            ON CONFLICT(task,repo,path) DO NOTHING""", key).rowcount
        if changed and tracker.db.execute(
            "SELECT 1 FROM reserving_tasks WHERE id=?", (item["id"],)
        ).fetchone():
            blockers = conflicts(tracker, item["id"], {"limit": 1})["items"]
            if blockers:
                blocker = blockers[0]
                fail(f"File scope conflict with #{blocker['task']} at {blocker['repo']}:{blocker['path']}"
                     f" held by {blocker['owner_agent']} ({blocker['owner_block']})")
        changes = {"repo": [None, repo], "path": [None, path]}
    else:
        changed = tracker.db.execute(
            "DELETE FROM task_scopes WHERE task=? AND repo=? AND path=?", key
        ).rowcount
        changes = {"repo": [repo, None], "path": [path, None]}
    if changed:
        tracker.log(item, op, changes)


def run(tracker, op, args):
    if op in {"claim", "queue"}:
        if "project" not in args:
            fail("Specify the project")
        if op == "queue":
            return ready_page(tracker, args)
        rows = ready_rows(tracker, args, 1)
        if not rows:
            return {"claimed": False}
        task = rows[0]
        tracker.change(task, {"status": "in progress", "owner_block": tracker.block,
                              "owner_agent": tracker.agent, "owner_pane_name": tracker.pane_name}, "claimed")
        tracker.refresh([task["id"]])
        return {"claimed": True, "task": tracker.item(task["id"])}

    item = tracker.item(args.get("id"), {"task"})
    if op == "scopes":
        return tracker.page("SELECT * FROM task_scopes WHERE task=?", [item["id"]], "id", args)
    if op == "conflicts":
        return conflicts(tracker, item["id"], args)
    if "version" in args and number(args["version"], "version") != item["version"]:
        fail("Version changed. Read the item and retry")
    if op == "prioritize":
        priority = args.get("priority")
        if type(priority) is not int or not -2**31 <= priority < 2**31:
            fail("priority must be a signed 32-bit integer")
        tracker.change(item, {"priority": priority}, "prioritized")
    elif op in {"scope", "unscope"}:
        change_scope(tracker, op, item, args)
    else:
        fail("Unknown scheduling operation")
    return tracker.item(item["id"])
