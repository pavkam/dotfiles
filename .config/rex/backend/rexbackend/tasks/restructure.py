"""Merge projects or lanes, and compact a project. Each runs in the one transaction of its request.

Items keep their IDs when they move, so cursors, links and comments stay valid. The file of a moved item goes to the
directory of its new parent (files.collect), and events that name the old parent are edited in place.
"""
from . import assignment, attachments, coordination, decisions, scheduling, team
from .values import DEFAULTS, Events, fail, first, number, pair, trim

CLOSED = ("done", "cancelled", "superseded")
# What a claim, an assignment or a pending handoff leaves on a task.
CLAIM_FIELDS = ("lead_only", "user_hold", "resume_from", "ttl", "return_limit", "decision_request",
                "decision_questions", "decision_question", *assignment.FIELDS)


def bury(db, keys):
    """Replace items by the structural markers that keep their IDs and tree cursors valid, as delete does."""
    for key in keys:
        row = db.items[key]
        marker = {k: row[k] for k in ("id", "kind", "project", "lane", "parent") if k in row}
        marker["deleted"] = 1
        db.state.setdefault("removed_files", {})[str(key)] = marker
        db.items[key] = dict(DEFAULTS, **marker)
    db.purged_items.update(keys)


def purge_events(db, ids):
    db.purged_events.update(ids)
    for key in ids:
        db.events.pop(key, None)
    db.index = Events()
    db.state["reminder_deliveries"] = [d for d in db.state.get("reminder_deliveries") or []
                                       if d.get("event") not in db.purged_events]


def move_watches(db, source, target):
    rows, touched = coordination.rows(db, "watches"), set()
    for row in list(rows):
        if row.get("item") != source:
            continue
        touched.add(row["block_id"])
        if any(r.get("item") == target and r.get("block_id") == row["block_id"] for r in rows):
            rows.remove(row)
        else:
            row["item"] = target
    for block in touched:
        watcher = coordination.ensure_watcher(db, block)
        watcher["revision"] = first(watcher.get("revision"), 0) + 1


def move_references(db, source, target):
    """Point what the board state records about an item at its replacement."""
    move_watches(db, source, target)
    for name, field in (("artifacts", "item"), ("comment_requests", "parent")):
        for row in db.state.get(name) or []:
            if row.get(field) == source:
                row[field] = target


def live(db, project):
    return [row for row in db.items.values() if row.get("project") == project and row.get("deleted") == 0]


def refusals(t, project):
    """What coordination a project has that a move or compaction would orphan, as short phrases."""
    found = []
    group = team.policy(t, project["id"])
    if group and (group["members"] or team.lead(t, group)):
        found.append("an active team")
    elif coordination.coordinator(t, project["id"]):
        found.append("a registered coordinator")
    claims = sorted(r["id"] for r in live(t.db, project["id"]) if r["kind"] == "task" and scheduling.holding(r))
    if claims:
        found.append("claimed tasks (%s%s)" % (", ".join("#%d" % c for c in claims[:5]), ", …" if len(claims) > 5 else ""))
    return found


def wrong_kind(row, want, hint=""):
    fail("Only a %s can be %s. #%d is a %s%s" % (want[0], want[1], row["id"], row["kind"], hint))


# Lanes

def absorb(t, target, source):
    """Move what belongs to lane source under lane target of the same project. The caller removes source."""
    db, tid, sid, tasks = t.db, target["id"], source["id"], 0
    for row in list(db.items.values()):
        if row["id"] == sid:
            continue
        moved = False
        for key in ("lane", "parent"):
            if row.get(key) == sid:
                row[key], moved = tid, True
        if moved and row.get("deleted") == 0:
            db.moved.add(row["id"])
            tasks += row["kind"] == "task"
    for event in db.events.values():
        if event.get("item") != sid and (event.get("lane") == sid or event.get("parent") == sid):
            for key in ("lane", "parent"):
                if event.get(key) == sid:
                    event[key] = tid
            db.rewritten.add(event["id"])
    group = team.policy(t, target["project"])
    for member in (group or {}).get("members", []):
        if member.get("lane") == sid:
            member["lane"] = tid
    move_references(db, sid, tid)
    lane = db.items[tid]
    if not lane.get("lead") and source.get("lead"):
        lane.update({key: source[key] for key in assignment.LEAD if source.get(key) is not None})
    return tasks


def remove_lane(t, source):
    purge_events(t.db, [e["id"] for e in t.db.events.values() if e.get("item") == source["id"]])
    bury(t.db, [source["id"]])


def merge_lanes(t, target, args):
    want = ("lane", "merged into a lane")
    if target["kind"] != "lane":
        wrong_kind(target, want)
    source = t.item(number(args.get("from"), "from"))
    if source["kind"] != "lane":
        wrong_kind(source, want)
    if source["id"] == target["id"]:
        fail("Choose two different lanes")
    if source["project"] != target["project"]:
        fail("Both lanes must be in the same project. Use merge_projects to bring a whole project in")
    tasks = absorb(t, target, source)
    remove_lane(t, source)
    t.log(t.db.items[target["id"]], "merged", {"merged": pair(source["id"], target["id"]),
                                               "from_title": pair(source["title"], None), "tasks": pair(None, tasks)})
    t.refresh([target["id"]])
    return {"merged": {"lane": target["id"], "from": source["id"], "tasks": tasks}, "item": t.item(target["id"])}


# Projects

def merge_projects(t, target, args):
    db = t.db
    want = ("project", "merged into a project")
    if target["kind"] != "project":
        wrong_kind(target, want)
    source = t.item(number(args.get("from"), "from"))
    if source["kind"] != "project":
        wrong_kind(source, want, ". Use merge_lanes for lanes")
    tid, sid = target["id"], source["id"]
    if tid == sid:
        fail("Choose two different projects")
    problems = refusals(t, source)
    reminders = [r for r in db.state.get("reminders") or []
                 if r.get("project") == sid and first(r.get("status"), "scheduled") == "scheduled"]
    if reminders:
        problems.append("%d open reminder%s" % (len(reminders), "" if len(reminders) == 1 else "s"))
    if problems:
        fail("Project #%d has %s. Finish it with project finish, or release the claims and cancel the reminders "
             "first, then merge. Nothing was changed" % (sid, " and ".join(problems)))
    lanes = [r for r in live(db, sid) if r["kind"] == "lane"]
    moved = [r for r in live(db, sid) if r["id"] != sid]
    tasks = sum(r["kind"] == "task" for r in moved)
    twins = {}
    if args.get("join_lanes") is True:
        for lane in sorted(live(db, tid), key=lambda r: r["id"]):
            if lane["kind"] == "lane":
                twins.setdefault(trim(lane["title"]).casefold(), lane["id"])

    for row in db.items.values():
        if row.get("project") == sid and row["id"] != sid:
            row["project"] = tid
            if row.get("parent") == sid:
                row["parent"] = tid
    db.moved.update(row["id"] for row in moved)
    for event in db.events.values():
        if event.get("project") == sid and event.get("item") != sid:
            event["project"] = tid
            if event.get("parent") == sid:
                event["parent"] = tid
            db.rewritten.add(event["id"])
    move_references(db, sid, tid)
    for row in db.state.get("timeout_notices") or []:
        if row.get("project") == sid:
            row["project"] = tid
    links, seen = [], set()
    for link in db.state["dependencies"]:
        edge = tuple(tid if link.get(key) == sid else link.get(key) for key in ("dependent", "prerequisite"))
        if edge[0] != edge[1] and edge not in seen:
            seen.add(edge)
            links.append(dict(link, dependent=edge[0], prerequisite=edge[1]))
    db.state["dependencies"] = links
    old = db.state.get("reminders") or []
    if any(r.get("project") == sid for r in old):
        db.state["reminder_floor"] = max(db.state.get("reminder_floor", 0), max(r["id"] for r in old))
    for name, field in (("project_read_positions", "project"), ("reminders", "project"), ("teams", "project"),
                        ("lead_notices", "project")):
        db.state[name] = [r for r in db.state.get(name) or [] if r.get(field) != sid]

    note = trim(source.get("description") or "")
    t.create({"kind": "comment", "parent": tid,
              "description": "Merged project #%d “%s”%s" % (sid, source["title"], ": " + note if note else ".")})
    for lane in sorted(lanes, key=lambda r: r["id"]):
        twin = twins.get(trim(lane["title"]).casefold())
        if twin:
            absorb(t, db.items[twin], db.items[lane["id"]])
            remove_lane(t, db.items[lane["id"]])
            t.log(db.items[twin], "merged", {"merged": pair(lane["id"], twin), "from_title": pair(lane["title"], None)})
    purge_events(db, [e["id"] for e in db.events.values() if e.get("item") == sid])
    bury(db, [sid])
    if team.policy(t, tid):
        for row in moved:
            if row["kind"] == "task" and "ttl" not in row and row.get("status") not in CLOSED:
                row.update(decisions.budget(decisions.DEFAULT_TTL))
    t.log(db.items[tid], "merged", {"merged": pair(sid, tid), "from_title": pair(source["title"], None),
                                    "lanes": pair(None, len(lanes)), "tasks": pair(None, tasks)})
    t.refresh([tid] + [r["id"] for r in moved if r["kind"] in ("lane", "task")])
    return {"merged": {"project": tid, "from": sid, "lanes": len(lanes), "tasks": tasks}, "item": t.item(tid)}


# Compaction

# The board state that concerns one project: the name of the list, the field that names the owner of a row,
# and whether that field holds an item of the project or the project itself.
SCOPED = (("watches", "item", "items"), ("project_read_positions", "project", "project"),
          ("reminders", "project", "project"), ("teams", "project", "project"), ("task_scopes", "task", "items"),
          ("comment_requests", "comment", "items"), ("inquiry_receipts", "comment", "items"),
          ("timeout_notices", "project", "project"), ("lead_notices", "project", "project"),
          ("inquiries", "task", "items"))


def belongs(row, field, scope, pid, members):
    return row.get(field) == pid if scope == "project" else row.get(field) in members


def events_of(db, pid, members):
    return {e["id"] for e in db.events.values() if e.get("project") == pid or e.get("item") in members}


def survey(t, project):
    """What a compaction keeps and throws away. Changes nothing, and refuses while the project is coordinated."""
    db, pid = t.db, project["id"]
    problems = refusals(t, project)
    undecided = sorted(r["id"] for r in live(db, pid) if r["kind"] == "task"
                       and (r.get("status") == decisions.PENDING or r.get("user_hold")))
    if undecided:
        problems.append("tasks waiting for a decision (%s)" % ", ".join("#%d" % c for c in undecided[:5]))
    if problems:
        fail("Project #%d has %s. Run project finish, release the claims and settle the decisions first. "
             "Nothing was changed" % (pid, " and ".join(problems)))
    members = {key for key, row in db.items.items() if row.get("project") == pid}
    rows = [db.items[key] for key in sorted(members) if db.items[key].get("deleted") == 0]
    artifacts = [a for a in db.state.get("artifacts") or [] if a.get("item") in members]
    shown = {a["item"] for a in artifacts if not coordination.removed(a)}
    comments = [r for r in rows if r["kind"] == "comment"]
    results = set()
    for task in rows:
        if task["kind"] == "task" and task.get("status") in CLOSED and task["id"] not in shown:
            own = [c["id"] for c in comments if c.get("parent") == task["id"]]
            if own:
                results.add(max(own))
    return {"members": members, "rows": rows, "comments": len(comments),
            "dropped": {c["id"] for c in comments if c["id"] not in results},
            "artifacts": [a for a in artifacts if coordination.removed(a)],
            "events": events_of(db, pid, members),
            "links": [d for d in db.state["dependencies"] if d.get("dependent") in members],
            "other": sum(belongs(row, field, scope, pid, members) for name, field, scope in SCOPED
                         for row in db.state.get(name) or [])}


def compact(t, project, args):
    db, pid = t.db, project["id"]
    if project["kind"] != "project":
        wrong_kind(project, ("project", "compacted"))
    found = survey(t, project)
    members, dropped = found["members"], found["dropped"]
    removed = {"comments": len(dropped), "events": len(found["events"]), "artifacts": len(found["artifacts"]),
               "links": len(found["links"]), "other": found["other"]}
    result = {"compacted": {"project": pid, "lanes": sum(r["kind"] == "lane" for r in found["rows"]),
                            "tasks": sum(r["kind"] == "task" for r in found["rows"]), "removed": removed},
              "dry_run": args.get("dry_run") is True}
    if result["dry_run"]:
        return result
    db.state["dependencies"] = [d for d in db.state["dependencies"] if d.get("dependent") not in members]
    for row in found["rows"]:
        if row["kind"] == "task":
            row.update(owner_block="", owner_agent="", owner_pane_name="", owner_program="")
            for key in CLAIM_FIELDS:
                row.pop(key, None)
        elif row["kind"] == "lane":
            for key in assignment.LEAD:
                row.pop(key, None)
    old = db.state.get("reminders") or []
    if any(r.get("project") == pid for r in old):
        db.state["reminder_floor"] = max(db.state.get("reminder_floor", 0), max(r["id"] for r in old))
    for name, field, scope in SCOPED:
        if db.state.get(name) is not None:
            db.state[name] = [r for r in db.state[name] if not belongs(r, field, scope, pid, members)]
    gone = {id(a) for a in found["artifacts"]}
    db.swept.update(attachments.named(a.get("location")) for a in found["artifacts"])
    db.swept.discard(None)
    db.sweep_all = True
    db.state["artifacts"] = [a for a in db.state.get("artifacts") or [] if id(a) not in gone]
    bury(db, sorted(dropped))
    # Without prerequisites the states of the work change. Their events go with the rest.
    t.refresh([row["id"] for row in found["rows"] if row["kind"] != "comment"])
    purge_events(db, events_of(db, pid, members))
    event = t.log(db.items[pid], "compacted", {
        "title": pair(project["title"], project["title"]),
        "comments": pair(found["comments"], found["comments"] - len(dropped)), "events": pair(removed["events"], 1),
        "artifacts": pair(removed["artifacts"], 0), "links": pair(removed["links"], 0),
        "other": pair(removed["other"], 0)})
    db.state["event_floor"] = max(db.state.get("event_floor") or 0, db.revision)
    for row in found["rows"]:
        if row["id"] not in dropped and row["id"] != pid:
            row["version"] = event
    return result
