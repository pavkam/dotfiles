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


def find(rows, **keys):
    return next((r for r in rows if all(r[k] == v for k, v in keys.items())), None)


def watcher(t, create=False):
    rows = t.db.state["watchers"]
    row = find(rows, block_id=t.block)
    if row is None and create:
        row = dict(block_id=t.block, acknowledged=0, revision=0)
        rows.append(row)
    return row or {}


def watch_state(t):
    row = watcher(t)
    return row.get("acknowledged", 0), row.get("revision", 0)


def watches(t):
    return {w["item"]: w for w in t.db.state["watches"] if w["block_id"] == t.block}


def mark_watches(t, rows):
    watched = watches(t)
    for row in rows:
        row["watching"] = row["id"] in watched


def set_watch(t, item, enabled, since=None):
    rows = t.db.state["watches"]
    old = find(rows, item=item, block_id=t.block)
    if enabled:
        start = t.db.revision if since is None else since
        if type(start) is not int or not 0 <= start <= t.db.revision:
            fail("since must be a committed event cursor from zero through the current revision")
    if enabled != bool(old):
        if enabled:
            rows.append(dict(id=max((r["id"] for r in rows), default=0) + 1, block_id=t.block, item=item, starts_after=start))
        else:
            rows.remove(old)
        watcher(t, True)["revision"] += 1
    return {"id": item, "watching": enabled}


ANCESTORS = ("item", "parent", "lane", "project")


def eligible(event, watched, delivered):
    return event["id"] in delivered or any(
        event[k] in watched and watched[event[k]]["starts_after"] < event["id"] for k in ANCESTORS)


def deliveries(t):
    return {d["event"] for d in t.db.state["reminder_deliveries"] if d["block_id"] == t.block}


def inbox(t, args):
    if not t.block:
        fail("An inbox needs an originating Rex block")
    acknowledged, _ = watch_state(t)
    positions = {r["project"]: r["acknowledged"] for r in t.db.state["project_read_positions"] if r["block_id"] == t.block}
    watched, delivered = watches(t), deliveries(t)
    rows = (e for e in t.db.events.values() if e["id"] > max(acknowledged, positions.get(e["project"], 0))
            and ("project" not in args or e["project"] == args["project"]) and eligible(e, watched, delivered))
    page = t.page(rows, args)
    page["items"] = [event_record(r) for r in page["items"]]
    return dict(page, acknowledged=acknowledged)


def notification_page(t, args):
    page = inbox(t, args)
    watched, delivered = watches(t), deliveries(t)
    for e in page["items"]:
        subject = t.db.items[e["parent"] if e["kind"] == "comment" else e["item"]]
        notice = {"subject": {"id": subject["id"], "kind": subject["kind"],
                              "title": title_at(t.db, subject["id"], e["id"])},
                  "direct": e["id"] in delivered}
        for key in ANCESTORS:
            watch = watched.get(e[key])
            if watch and watch["starts_after"] < e["id"]:
                row = t.db.items[watch["item"]]
                notice["watch"] = dict(id=row["id"], kind=row["kind"], title=excerpt(row["title"]))
                break
        e["notification"] = notice
    return page


def acknowledge(t, args):
    cursor = number(args.get("cursor"), "cursor")
    current, _ = watch_state(t)
    positions = t.db.state["project_read_positions"]
    project = t.item(args["project"], {"project"})["id"] if "project" in args else None
    position = find(positions, block_id=t.block, project=project)
    if position:
        current = max(current, position["acknowledged"])
    if cursor <= current:
        return {"acknowledged": current}
    event = t.db.events.get(cursor)
    if not event or not eligible(event, watches(t), deliveries(t)) or (project and event["project"] != project):
        fail("Acknowledge a matching inbox event ID")
    row = watcher(t, True)
    row["revision"] += 1
    if project is None:
        row["acknowledged"] = cursor
    elif position:
        position["acknowledged"] = cursor
    else:
        positions.append(dict(block_id=t.block, project=project, acknowledged=cursor))
    return {"acknowledged": cursor}


def poll(t, timeout, read):
    if type(timeout) is not int or not 0 <= timeout <= 60:
        fail("timeout must be 0 through 60 seconds")
    deadline = time.monotonic() + timeout
    previous = None
    while True:
        try:
            stamp = (t.db.path / ".board.json").stat().st_mtime_ns
        except FileNotFoundError:
            stamp = 0
        if previous != stamp or time.monotonic() >= deadline:
            with t.db.transaction():
                done, result = read()
            if done or time.monotonic() >= deadline:
                return result
            previous = stamp
        time.sleep(min(0.15, max(0, deadline - time.monotonic())))


def wait_for_revision(t, args, include_watches):
    def changed():
        return (t.db.revision != args.get("since") or
                (include_watches and watch_state(t)[1] != args.get("since_watch", 0))), None
    poll(t, args["timeout"] if "since" in args else 0, changed)


def wait_for_inbox(t, args):
    def read():
        page = inbox(t, args)
        return bool(page["items"]), dict(page, timed_out=not page["items"])
    return poll(t, args.get("timeout", 15), read)


def coordinator(t, project):
    row = find(t.db.state["coordinators"], project=project)
    return {k: row[k] for k in ("block_id", "agent", "pane_name")} if row else None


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
        rows = t.db.state["coordinators"]
        if current:
            rows.remove(find(rows, project=project["id"]))
        if enabled:
            rows.append(dict(new, project=project["id"]))
        changes = {"coordinator_" + key: [(current or {}).get(key), (new or {}).get(key)]
                   for key in ("agent", "block_id", "pane_name") if (current or {}).get(key) or (new or {}).get(key)}
        t.log(project, "coordinator", changes)
    return {"project": project["id"], "coordinator": new}


def brief(t, args):
    project = t.item(args.get("project"), {"project"})
    lanes = t.page(t.rows("lane", project=project["id"]), args)
    for lane in lanes["items"]:
        counts = {}
        for task in t.rows("task", lane=lane["id"]):
            status = task["effective_status"]
            counts[status] = counts.get(status, 0) + 1
        lane["statuses"] = counts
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
    rows = t.db.state["artifacts"]
    if op == "artifacts":
        return t.page((r for r in rows if r["item"] == item["id"] and not r["removed"]), args)
    checked_version(item, args)
    if op == "detach":
        aid = number(args.get("artifact"), "artifact")
        row = find(rows, id=aid, item=item["id"])
        if not row:
            fail("No matching artifact on this item")
        if not row["removed"]:
            row.update(removed=1, agent=t.agent, block_id=t.block, pane_name=t.pane_name)
            t.log(item, "detached", {"artifact": [aid, None], "location": [row["location"], None]})
        return {"id": aid, "item": item["id"], "removed": True}
    location = text_field(args.get("location"), "location")
    old = find(rows, item=item["id"], location=location)
    values = {k: text_field(args.get(k, old[k] if old else default), k, multiline=k == "description")
              for k, default in (("title", location), ("kind", "link"), ("description", ""))}
    if old and not old["removed"] and all(old[k] == v for k, v in values.items()):
        return dict(old)
    aid = old["id"] if old else max((r["id"] for r in rows), default=0) + 1
    row = dict(values, id=aid, item=item["id"], location=location, agent=t.agent,
               block_id=t.block, pane_name=t.pane_name, removed=0)
    if old:
        rows.remove(old)
    rows.append(row)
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
        return t.page((dict(id=i, item=i, starts_after=w["starts_after"], kind=t.db.items[i]["kind"],
                            title=t.db.items[i]["title"], deleted=t.db.items[i]["deleted"])
                       for i, w in watches(t).items()), args)
    if op == "inbox":
        return inbox(t, args)
    if op == "ack":
        return acknowledge(t, args)
    if op in {"coordinate", "uncoordinate"}:
        return assign_coordinator(t, args, op == "coordinate")
    if op == "brief":
        return brief(t, args)
    fail("Unknown coordination operation")
