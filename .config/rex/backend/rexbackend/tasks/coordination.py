"""Per-block subscriptions and read positions, project coordinators, and artifacts."""
from . import attachments, timeline
from .values import copy, event_record, events, fail, first, has_control, is_int, item_record, next_id, number, \
    pair, trim, version

PROJECTS = {"project"}
SCOPES = {"project", "lane", "task"}
ANCESTORS = ("item", "parent", "lane", "project")
IDENTITY = ("block_id", "agent", "pane_name", "pane_program")


def rows(db, name):
    if db.state.get(name) is None:
        db.state[name] = []
    return db.state[name]


def find(items, key, value, other=None, match=None):
    for index, row in enumerate(items):
        if row.get(key) == value and (other is None or row.get(other) == match):
            return row, index
    return None, None


def _next_id(items):
    last = 0
    for row in items:
        last = max(last, row["id"])
    return next_id(last)


def ensure_watcher(db, block):
    items = rows(db, "watchers")
    row, _ = find(items, "block_id", block)
    if row is None:
        row = {"block_id": block, "acknowledged": 0, "revision": 0}
        items.append(row)
    return row


def watch_state(t):
    w, _ = find(rows(t.db, "watchers"), "block_id", t.block)
    w = w or {}
    return first(w.get("acknowledged"), 0), first(w.get("revision"), 0)


def watches(t):
    return {row.get("item"): row for row in rows(t.db, "watches") if row.get("block_id") == t.block}


def mark_watches(t, items):
    watched = watches(t)
    for row in items:
        row["watching"] = row.get("id") in watched


def set_watch(t, item_id, enabled, since=None):
    items = rows(t.db, "watches")
    old, index = find(items, "item", item_id, "block_id", t.block)
    if since is None:
        since = t.db.revision
    if enabled and (not is_int(since) or since < 0 or since > t.db.revision):
        fail("since must be a committed event cursor from zero through the current revision")
    if enabled != (old is not None):
        if enabled:
            items.append({"id": _next_id(items), "block_id": t.block, "item": item_id, "starts_after": since})
        else:
            del items[index]
        w = ensure_watcher(t.db, t.block)
        w["revision"] = first(w.get("revision"), 0) + 1
    return {"id": item_id, "watching": enabled}


def deliveries(t):
    return {d.get("event") for name in ("reminder_deliveries", "timeout_notices") for d in t.db.state.get(name) or []
            if d.get("block_id") == t.block}


def matching_watch(event, watched):
    for key in ANCESTORS:
        w = watched.get(event.get(key))
        if w and first(w.get("starts_after"), 0) < event["id"]:
            return w
    return None


def inbox(t, args, with_context=False):
    if not t.block:
        fail("An inbox needs an originating Rex block")
    if args.get("project") is not None:
        t.item(args["project"], PROJECTS)
    acknowledged, _ = watch_state(t)
    positions = {p.get("project"): p.get("acknowledged") for p in rows(t.db, "project_read_positions")
                 if p.get("block_id") == t.block}
    watched, delivered = watches(t), deliveries(t)
    found = []
    for e in events(t.db):
        if (t.live_project(e) and e["id"] > max(acknowledged, first(positions.get(e.get("project")), 0))
                and (args.get("project") is None or e.get("project") == args["project"])
                and (e["id"] in delivered or matching_watch(e, watched))):
            found.append(e)
    page = t.page(found, args)
    for index, row in enumerate(page["items"]):
        e = event_record(row)
        page["items"][index] = e
        if with_context:
            subject_id = row.get("item")
            if row.get("kind") == "comment":
                subject_id = first(row.get("parent"), first((t.db.items.get(row.get("item")) or {}).get("parent"),
                                                            row.get("item")))
            subject = t.db.items.get(subject_id) or row
            notice = {
                "direct": e["id"] in delivered,
                "subject": {"id": subject_id, "kind": subject.get("kind"),
                            "title": timeline.title_at(t.db, subject_id, e["id"])},
            }
            match = matching_watch(row, watched)
            scope = match and t.db.items.get(match.get("item"))
            if scope:
                notice["watch"] = {"id": scope["id"], "kind": scope.get("kind"),
                                   "title": timeline.excerpt(scope.get("title"))}
            e["notification"] = notice
    page["acknowledged"] = acknowledged
    return page


def notification_page(t, args):
    return inbox(t, args, True)


def acknowledge(t, args):
    cursor = number(args.get("cursor"), "cursor")
    current, _ = watch_state(t)
    positions = rows(t.db, "project_read_positions")
    project = position = None
    if args.get("project") is not None:
        project = t.item(args["project"], PROJECTS)["id"]
        position, _ = find(positions, "project", project, "block_id", t.block)
        current = max(current, first(position.get("acknowledged"), 0) if position else 0)
    if cursor <= current:
        return {"acknowledged": current}
    event = t.db.events.get(cursor)
    if (not event or not t.live_project(event) or (project is not None and event.get("project") != project)
            or not (cursor in deliveries(t) or matching_watch(event, watches(t)))):
        fail("Acknowledge a matching inbox event ID")
    w = ensure_watcher(t.db, t.block)
    w["revision"] = first(w.get("revision"), 0) + 1
    if project is None:
        w["acknowledged"] = cursor
    elif position:
        position["acknowledged"] = cursor
    else:
        positions.append({"block_id": t.block, "project": project, "acknowledged": cursor})
    return {"acknowledged": cursor}


def coordinator(t, project):
    row, _ = find(rows(t.db, "coordinators"), "project", project)
    if row is None:
        return None
    result = {"agent": first(row.get("agent"), ""), "block_id": first(row.get("block_id"), ""),
              "pane_name": first(row.get("pane_name"), "")}
    if row.get("pane_program"):
        result["pane_program"] = row["pane_program"]
    return result


def assign_coordinator(t, args, enabled):
    project = t.item(args.get("id"), PROJECTS)
    version(project, args)
    current = coordinator(t, project["id"])
    if current is not None and current["block_id"] != t.block and args.get("version") is None:
        fail("Coordinated by %s (%s). Pass the current project version to take over" % (
            current["agent"], current["block_id"]))
    new = None
    if enabled:
        new = {"agent": t.agent, "block_id": t.block, "pane_name": first(t.pane_name, "")}
        if t.pane_program:
            new["pane_program"] = t.pane_program
        set_watch(t, project["id"], True)
    changes, changed = {}, False
    for key in IDENTITY:
        before = current.get(key) if current is not None else None
        after = new.get(key) if new is not None else None
        if before != after:
            changed = True
        if (before is not None and before != "") or (after is not None and after != ""):
            changes["coordinator_" + key] = pair(before, after)
    if changed:
        items = rows(t.db, "coordinators")
        previous, index = find(items, "project", project["id"])
        if index is not None:
            del items[index]
        if enabled:
            record = copy(new)
            if previous and previous["block_id"] == t.block:
                # Refresh display details without resetting this block's clock.
                record.update({k: v for k, v in previous.items() if k not in IDENTITY})
            record["project"] = project["id"]
            items.append(record)
        t.log(project, "coordinator", changes)
    return {"project": project["id"], "coordinator": new}


def brief(t, args):
    project = t.item(args.get("project"), PROJECTS)
    from . import team, timeouts
    lanes = t.page(t.rows("lane", {"project": project["id"]}), args)
    for index, row in enumerate(lanes["items"]):
        lane = timeouts.annotate(t.db, item_record(row))
        lanes["items"][index] = lane
        lane["statuses"] = {}
        for task in t.rows("task", {"lane": lane["id"]}):
            state = first(task.get("effective_status"), first(task.get("status"), "backlog"))
            lane["statuses"][state] = lane["statuses"].get(state, 0) + 1
    lanes["project"], lanes["coordinator"], lanes["version"] = (
        project["id"], coordinator(t, project["id"]), project.get("version"))
    group = team.policy(t, project["id"])
    if group:
        lanes["team"] = team.snapshot(t, group)
    return lanes


def text_field(value, key):
    if not isinstance(value, str):
        fail(key + " must be text")
    if key == "description":
        return value
    value = trim(value)
    if value == "" or has_control(value):
        fail(key + " must be nonempty single-line text")
    return value


def removed(row):
    return row.get("removed") == 1 or row.get("removed") is True


def artifact_record(row):
    record = copy(row)
    record["title"], record["kind"] = first(row.get("title"), row.get("location")), first(row.get("kind"), "link")
    record["description"], record["pane_name"] = first(row.get("description"), ""), first(row.get("pane_name"), "")
    record["removed"] = first(row.get("removed"), 0)
    return {k: v for k, v in record.items() if v is not None}


def artifact(t, op, args):
    item = t.item(args.get("id"), SCOPES)
    items = rows(t.db, "artifacts")
    if op == "artifacts":
        shown = [artifact_record(row) for row in items if row.get("item") == item["id"] and not removed(row)]
        page = t.page(shown, args)
        attachments.decorate(t, page["items"])
        return page
    version(item, args)
    if op == "detach":
        aid = number(args.get("artifact"), "artifact")
        row, _ = find(items, "id", aid, "item", item["id"])
        if row is None:
            fail("No matching artifact on this item")
        if not removed(row):
            row["pane_program"] = t.pane_program
            row["removed"], row["agent"], row["block_id"], row["pane_name"] = 1, t.agent, t.block, first(t.pane_name, "")
            t.log(item, "detached", {"artifact": pair(aid, None), "location": pair(row.get("location"), None)})
            if attachments.named(row.get("location")):
                t.db.swept.add(attachments.named(row["location"]))
        return {"id": aid, "item": item["id"], "removed": True}
    location = text_field(args.get("location"), "location")
    if location.startswith(attachments.LOCATION) and not args.get("_image"):
        fail("Locations that start with %s belong to attached images. Attach an image with attach_image"
             % attachments.LOCATION)
    old, index = find(items, "location", location, "item", item["id"])
    if old is not None:
        old = artifact_record(old)
    fresh = old is None or removed(old)
    aid = old["id"] if old is not None else _next_id(items)
    row = {"id": aid, "item": item["id"], "removed": 0, "location": location,
           "agent": t.agent, "block_id": t.block, "pane_name": first(t.pane_name, ""), "pane_program": t.pane_program}
    changes = {}
    for key, default in (("description", ""), ("kind", "link"), ("title", location)):
        value = args.get(key)
        if value is None:
            value = first(old.get(key), default) if old is not None else default
        row[key] = text_field(value, key)
        if fresh or row[key] != old.get(key):
            changes[key] = pair(old.get(key) if not fresh else None, row[key])
    if not fresh and not changes:
        return copy(old)
    if fresh:
        changes["location"] = pair(None, location)
    changes["artifact"] = pair(aid if not fresh else None, aid)
    if index is not None:
        items[index] = row
    else:
        items.append(row)
    t.log(item, "attached" if fresh else "artifact updated", changes)
    return copy(row)


def run(t, op, args):
    if op in ("attach", "detach", "artifacts"):
        return artifact(t, op, args)
    if op in ("watch", "unwatch"):
        item = t.item(args.get("id"), SCOPES, op == "unwatch")
        return set_watch(t, item["id"], op == "watch", args.get("since"))
    if op == "watches":
        found = []
        for item_id, w in watches(t).items():
            row = t.db.items.get(item_id)
            if row and t.live_project(row):
                found.append({"id": item_id, "item": item_id, "starts_after": first(w.get("starts_after"), 0),
                              "kind": row.get("kind"), "title": row.get("title"), "deleted": first(row.get("deleted"), 0)})
        return t.page(found, args)
    if op == "inbox":
        return inbox(t, args)
    if op == "wait":
        if args.get("timeout") is not None and (not is_int(args["timeout"]) or not 0 <= args["timeout"] <= 60):
            fail("timeout must be 0 through 60 seconds")
        page = inbox(t, args)
        page["timed_out"] = len(page["items"]) == 0
        if args.get("project") is not None:
            from . import team
            group = team.policy(t, args["project"])
            if group:
                page["team"] = team.snapshot(t, group)
        return page
    if op == "ack":
        return acknowledge(t, args)
    if op in ("coordinate", "uncoordinate"):
        return assign_coordinator(t, args, op == "coordinate")
    if op == "brief":
        return brief(t, args)
    fail("Unknown coordination operation")
