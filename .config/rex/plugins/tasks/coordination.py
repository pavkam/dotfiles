"""Scoped change feeds, optional project coordination and attributed artifact references."""
import time

from timeline import excerpt, title_at

from task_values import event_record, fail, number

PAGING = {"limit", "cursor"}
READS = {"watches", "inbox", "wait", "artifacts", "brief"}
OPTIONS = {
    "watch": {"id", "since"}, "unwatch": {"id"}, "watches": PAGING,
    "inbox": PAGING, "wait": PAGING | {"timeout"}, "ack": {"cursor", "project"},
    "attach": {"id", "location", "kind", "title", "description", "version"},
    "detach": {"id", "artifact", "version"}, "artifacts": {"id"} | PAGING,
    "coordinate": {"id", "version"}, "uncoordinate": {"id", "version"},
    "brief": {"project"} | PAGING,
}


def watch_state(t):
    row = t.db.execute("SELECT acknowledged,revision FROM watchers WHERE block_id=?", (t.block,)).fetchone()
    return (row["acknowledged"], row["revision"]) if row else (0, 0)


def mark_watches(t, rows):
    if not rows:
        return
    placeholders = ",".join("?" for _ in rows)
    watched = {r[0] for r in t.db.execute(
        f"SELECT item FROM watches WHERE block_id=? AND item IN ({placeholders})",
        [t.block, *(r["id"] for r in rows)])}
    for row in rows:
        row["watching"] = row["id"] in watched


def set_watch(t, item, enabled, since=None):
    if enabled:
        latest = t.db.execute("SELECT coalesce(max(id),0) FROM events").fetchone()[0]
        start = latest if since is None else since
        if type(start) is not int or not 0 <= start <= latest:
            fail("since must be a committed event cursor from zero through the current revision")
        t.db.execute("INSERT OR IGNORE INTO watchers(block_id) VALUES(?)", (t.block,))
        changed = t.db.execute("""
            INSERT OR IGNORE INTO watches(block_id,item,starts_after)
            VALUES(?,?,?)""", (t.block, item, start)).rowcount
    else:
        changed = t.db.execute("DELETE FROM watches WHERE block_id=? AND item=?", (t.block, item)).rowcount
    if changed:
        t.db.execute("UPDATE watchers SET revision=revision+1 WHERE block_id=?", (t.block,))
    return {"id": item, "watching": enabled}


# IDs are unique across item kinds. A comment carries its parent, lane and
# project, so the same predicate covers direct changes and descendant changes.
ELIGIBLE = """
    FROM events e WHERE e.id > ? AND (EXISTS (
        SELECT 1 FROM watches w WHERE w.block_id=? AND w.starts_after<e.id
        AND w.item IN (e.item,e.parent,e.lane,e.project)) OR EXISTS (
        SELECT 1 FROM reminder_deliveries d WHERE d.event=e.id AND d.block_id=?))"""


def inbox(t, args):
    if not t.block:
        fail("An inbox needs an originating Rex block")
    acknowledged, _ = watch_state(t)
    # Global reads also respect work acknowledged inside individual projects.
    unread = """ AND NOT EXISTS (SELECT 1 FROM project_read_positions p
        WHERE p.block_id=? AND p.project=e.project AND p.acknowledged>=e.id)"""
    params = [t.block]
    if "project" in args:
        unread += " AND e.project=?"
        params.append(args["project"])
    first = t.db.execute("SELECT min(starts_after) FROM watches WHERE block_id=?", (t.block,)).fetchone()[0]
    if first is None:
        page = t.page("""SELECT e.* FROM reminder_deliveries d JOIN events e ON e.id=d.event
            WHERE d.block_id=? AND d.event>?""" + unread, [t.block, acknowledged, *params], "d.event", args)
    else:
        # Seek straight to the first watch or unread direct delivery.
        delivery = t.db.execute("""SELECT min(event) FROM reminder_deliveries
            WHERE block_id=? AND event>?""", (t.block, acknowledged)).fetchone()[0]
        floor = max(acknowledged, first)
        if delivery is not None:
            floor = min(floor, delivery - 1)
        page = t.page("SELECT e.* " + ELIGIBLE + unread, [floor, t.block, t.block, *params], "e.id", args)
    page["items"] = [event_record(row) for row in page["items"]]
    page["acknowledged"] = acknowledged
    return page


def notification_page(t, args):
    page = inbox(t, args)
    events = page["items"]
    if not events:
        return page
    # Resolve only the records on this page. The most specific qualifying
    # subscription explains each event once, even when several watches match.
    keys = ("item", "parent", "lane", "project")
    ids = sorted({e[k] for e in events for k in keys if e[k] is not None})
    marks = ",".join("?" for _ in ids)
    records = {r["id"]: r for r in t.db.execute(f"""
        SELECT i.id,i.kind,i.title,w.starts_after FROM items i
        LEFT JOIN watches w ON w.item=i.id AND w.block_id=?
        WHERE i.id IN ({marks})""", [t.block, *ids])}
    event_ids = [e["id"] for e in events]
    marks = ",".join("?" for _ in event_ids)
    delivered = {r[0] for r in t.db.execute(f"""SELECT event FROM reminder_deliveries
        WHERE block_id=? AND event IN ({marks})""", [t.block, *event_ids])}
    for e in events:
        subject = records[e["parent"] if e["kind"] == "comment" else e["item"]]
        notice = {"subject": {"id": subject["id"], "kind": subject["kind"],
                              "title": title_at(t.db, subject["id"], e["id"])},
                  "direct": e["id"] in delivered}
        for key in keys:
            watch = records.get(e[key])
            if watch and watch["starts_after"] is not None and watch["starts_after"] < e["id"]:
                notice["watch"] = {"id": watch["id"], "kind": watch["kind"], "title": excerpt(watch["title"])}
                break
        e["notification"] = notice
    return page


def acknowledge(t, args):
    cursor = number(args.get("cursor"), "cursor")
    current, _ = watch_state(t)
    project = None
    if "project" in args:
        project = t.item(args["project"], {"project"})["id"]
        row = t.db.execute("SELECT acknowledged FROM project_read_positions WHERE block_id=? AND project=?",
                           (t.block, project)).fetchone()
        if row:
            current = max(current, row[0])
    if cursor <= current:
        return {"acknowledged": current}
    row = t.db.execute("SELECT e.project " + ELIGIBLE + " AND e.id=?", (current, t.block, t.block, cursor)).fetchone()
    if not row or (project is not None and row[0] != project):
        fail("Acknowledge a matching inbox event ID")
    if project is None:
        t.db.execute("UPDATE watchers SET acknowledged=?,revision=revision+1 WHERE block_id=?", (cursor, t.block))
    else:
        t.db.execute("""INSERT INTO project_read_positions(block_id,project,acknowledged) VALUES(?,?,?)
            ON CONFLICT(block_id,project) DO UPDATE SET acknowledged=excluded.acknowledged""", (t.block, project, cursor))
        t.db.execute("UPDATE watchers SET revision=revision+1 WHERE block_id=?", (t.block,))
    return {"acknowledged": cursor}


def wait_for_revision(t, args, include_watches):
    timeout = args["timeout"]
    if type(timeout) is not int or not 0 <= timeout <= 60:
        fail("timeout must be 0 through 60 seconds")
    since = args.get("since")
    if since is None or timeout == 0:
        return
    deadline = time.monotonic() + timeout
    last_version = None
    while True:
        version = t.db.execute("PRAGMA data_version").fetchone()[0]
        if last_version != version:
            revision = t.db.execute("SELECT coalesce(max(id),0) FROM events").fetchone()[0]
            if revision != since or (include_watches and watch_state(t)[1] != args.get("since_watch", 0)):
                return
            last_version = version
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return
        time.sleep(min(0.15, remaining))


def wait_for_inbox(t, args):
    timeout = args.get("timeout", 15)
    if type(timeout) is not int or not 0 <= timeout <= 60:
        fail("timeout must be 0 through 60 seconds")
    deadline = time.monotonic() + timeout
    last_version = None
    while True:
        version = t.db.execute("PRAGMA data_version").fetchone()[0]
        if version != last_version:
            # Open a fresh snapshot only after a commit; sleep outside it so
            # a waiting agent cannot block the workers whose events it needs.
            with t.db:
                t.db.execute("BEGIN")
                page = inbox(t, args)
            if page["items"]:
                return dict(page, timed_out=False)
            last_version = version
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return dict(page, timed_out=True)
        time.sleep(min(0.2, remaining))


def coordinator(t, project):
    row = t.db.execute("SELECT block_id,agent,pane_name FROM coordinators WHERE project=?", (project,)).fetchone()
    return dict(row) if row else None


def checked_version(item, args):
    if "version" in args and number(args["version"], "version") != item["version"]:
        fail("Version changed. Read the item and retry")


def assign_coordinator(t, args, enabled):
    project = t.item(args.get("id"), {"project"})
    checked_version(project, args)
    current = coordinator(t, project["id"])
    if current and current["block_id"] != t.block and "version" not in args:
        fail(f"Coordinated by {current['agent']} ({current['block_id']}). Pass the current project version to take over")
    new = {"agent": t.agent, "block_id": t.block, "pane_name": t.pane_name} if enabled else None
    if enabled:
        set_watch(t, project["id"], True)
    if current != new:
        if enabled:
            t.db.execute("""INSERT INTO coordinators(project,block_id,agent,pane_name) VALUES(?,?,?,?)
                ON CONFLICT(project) DO UPDATE SET block_id=excluded.block_id,agent=excluded.agent,
                pane_name=excluded.pane_name""", (project["id"], t.block, t.agent, t.pane_name))
        else:
            t.db.execute("DELETE FROM coordinators WHERE project=?", (project["id"],))
        changes = {"coordinator_" + key: [(current or {}).get(key), (new or {}).get(key)]
                   for key in ("agent", "block_id", "pane_name") if (current or {}).get(key) or (new or {}).get(key)}
        t.log(project, "coordinator", changes)
    return {"project": project["id"], "coordinator": new}


def brief(t, args):
    project = t.item(args.get("project"), {"project"})
    # Bound the aggregate to the requested lanes, including empty ones.
    lanes = t.page("SELECT id,title,effective_status,completed,total FROM items WHERE kind='lane' AND deleted=0 AND project=?",
                   [project["id"]], "id", args)
    by_id = {lane["id"]: lane for lane in lanes["items"]}
    for lane in by_id.values():
        lane["statuses"] = {}
    if by_id:
        marks = ",".join("?" for _ in by_id)
        for lane, status, count in t.db.execute(f"""
                SELECT lane,effective_status,count(*) FROM items
                WHERE deleted=0 AND kind='task' AND lane IN ({marks}) GROUP BY lane,effective_status""", list(by_id)):
            by_id[lane]["statuses"][status] = count
    lanes.update(project=project["id"], coordinator=coordinator(t, project["id"]), version=project["version"])
    return lanes


def text_field(value, key, multiline=False):
    if not isinstance(value, str):
        fail(f"{key} must be text")
    if multiline:
        return value
    value = value.strip()
    if not value or any(ord(c) < 32 or 127 <= ord(c) <= 159 for c in value):
        fail(f"{key} must be nonempty single-line text")
    return value


def artifact(t, op, args):
    item = t.item(args.get("id"), {"project", "lane", "task"})
    if op == "artifacts":
        return t.page("SELECT * FROM artifacts WHERE item=? AND removed=0", [item["id"]], "id", args)
    checked_version(item, args)
    if op == "detach":
        aid = number(args.get("artifact"), "artifact")
        row = t.db.execute("SELECT * FROM artifacts WHERE id=? AND item=?", (aid, item["id"])).fetchone()
        if not row:
            fail("No matching artifact on this item")
        if not row["removed"]:
            t.db.execute("UPDATE artifacts SET removed=1,agent=?,block_id=?,pane_name=? WHERE id=?",
                         (t.agent, t.block, t.pane_name, aid))
            t.log(item, "detached", {"artifact": [aid, None], "location": [row["location"], None]})
        return {"id": aid, "item": item["id"], "removed": True}
    location = text_field(args.get("location"), "location")
    old = t.db.execute("SELECT * FROM artifacts WHERE item=? AND location=?", (item["id"], location)).fetchone()
    values = {k: text_field(args.get(k, old[k] if old else default), k, multiline=k == "description")
              for k, default in (("title", location), ("kind", "link"), ("description", ""))}
    if old and not old["removed"] and all(old[k] == v for k, v in values.items()):
        return dict(old)
    t.db.execute("""INSERT INTO artifacts(item,location,kind,title,description,agent,block_id,pane_name)
        VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(item,location) DO UPDATE SET kind=excluded.kind,title=excluded.title,
        description=excluded.description,agent=excluded.agent,block_id=excluded.block_id,pane_name=excluded.pane_name,removed=0""",
                 (item["id"], location, values["kind"], values["title"], values["description"], t.agent, t.block, t.pane_name))
    row = dict(t.db.execute("SELECT * FROM artifacts WHERE item=? AND location=?", (item["id"], location)).fetchone())
    fresh = not old or old["removed"]
    changes = {k: [None if fresh else old[k], row[k]] for k in (*values, "location") if fresh or old[k] != row[k]}
    changes["artifact"] = [None if fresh else row["id"], row["id"]]
    t.log(item, "attached" if fresh else "artifact updated", changes)
    return row


def run(t, op, args):
    if op in {"attach", "detach", "artifacts"}:
        return artifact(t, op, args)
    if op in {"watch", "unwatch"}:
        item = t.item(args.get("id"), {"project", "lane", "task"}, archived=op == "unwatch")
        return set_watch(t, item["id"], op == "watch", args.get("since"))
    if op == "watches":
        return t.page("""SELECT w.item AS id,w.item,w.starts_after,i.kind,i.title,i.deleted FROM watches w
            JOIN items i ON i.id=w.item WHERE w.block_id=?""", [t.block], "w.item", args)
    if op == "inbox":
        return inbox(t, args)
    if op == "ack":
        return acknowledge(t, args)
    if op in {"coordinate", "uncoordinate"}:
        return assign_coordinator(t, args, op == "coordinate")
    if op == "brief":
        return brief(t, args)
    fail("Unknown coordination operation")
