"""Attribute contributions using only the audit that existed at the event cursor."""
from . import assignment, timeouts
from .values import collapse, event_row, events, fail, first, lua_string, number, prefix, trim

STATUS_LABELS = {
    "in progress": ("claim", "Started work"), "in review": ("review", "Moved to review"),
    "integrating": ("review", "Started integration"), "done": ("finish", "Completed task"),
    "blocked": ("dependency", "Marked blocked"), "cancelled": ("release", "Cancelled task"),
    "superseded": ("release", "Superseded task"),
}
ARTIFACTS = {"attached": "Shared artifact", "artifact updated": "Updated artifact", "detached": "Removed artifact"}
REMINDERS = {"delivery reminder", "reminder scheduled", "reminder cancelled"}
WORK = {"created": "Created", "updated": "Edited", "deleted": "Archived"}


def excerpt(value, limit=200):
    text = collapse(lua_string(first(value, "")))
    if len(text) <= limit:
        return text
    return trim(prefix(text, limit - 1)[0]) + "…"


def title_at(db, item, through):
    if item is None:
        return ""
    for e in reversed(events(db, item)):
        if e["id"] <= through and e.get("action") in ("created", "updated", "compacted"):
            title = (e.get("changes") or {}).get("title")
            if title:
                return excerpt(title[1])
    if not events(db, item):
        # A compacted project keeps its items but not the events that named them.
        return excerpt((db.items.get(item) or {}).get("title"))
    return ""


def owner_at(db, item, through, stop_at_release):
    for e in reversed(events(db, item)):
        change = (e.get("changes") or {}).get("owner_block")
        if e["id"] <= through and change:
            block = change[1]
            if block is not None and block != "":
                if e["action"] == "decided":
                    fields = e["changes"]
                    return {"block_id": block, "agent": fields["owner_agent"][1],
                            "pane_name": fields["owner_pane_name"][1], "pane_program": fields["owner_program"][1]}
                owner = {"block_id": block, "agent": first(e.get("agent"), ""), "pane_name": first(e.get("pane_name"), "")}
                if e.get("pane_program"):
                    owner["pane_program"] = e["pane_program"]
                return owner
            if stop_at_release:
                return None
    return None


def describe(db, event, changes):
    action, kind = event.get("action"), event.get("kind")

    def field(key, side=2):
        change = changes.get(key)
        if change:
            return change[side - 1]
        return None

    def text(value):
        return value is not None and value != ""

    edit = action in ("created", "updated")
    if edit and kind == "comment":
        return "comment", "Left a comment" if action == "created" else "Edited a comment", field("description")
    if action == "claimed":
        return "claim", "Claimed task", None
    if action == "assigned member":
        member = field("member")
        join = db.events.get(member) or {}
        name = join.get("pane_name") or join.get("agent") or ("Member #" + lua_string(member))
        if field("role") == "remove":
            return "release", "Removed team member", name
        return "handoff", "Assigned " + (field("role") or "member"), name
    if action == "decided":
        detail = "Queued for lead" if field("lead_only") else "Returned to queue"
        if field("status") == "in progress":
            detail = "Assigned to " + (field("owner_agent") or "lead")
        return "handoff", "Decision recorded", detail
    if action in ("assigned task", "assigned lane lead"):
        return assignment.describe(changes)
    if action == "merged":
        source = field("merged", 1)
        what = ("lane" if kind == "lane" else "project") + " #" + lua_string(source)
        label = "Merged " + what + (" “" + field("from_title", 1) + "”" if text(field("from_title", 1)) else "")
        counts = ["%s %s" % (lua_string(field(key)), key) for key in ("lanes", "tasks") if field(key) is not None]
        return "work", label, ", ".join(counts) or None
    if action == "compacted":
        counts = ["%s %s" % (lua_string(field(key, 1) - field(key)), key)
                  for key in ("comments", "events", "artifacts", "links") if field(key, 1) is not None]
        return "work", "Compacted project", ("Removed " + ", ".join(counts)) if counts else None
    if action == "blocked by user":
        return "dependency", "Blocked by user", None
    if action == timeouts.RESET:
        previous = field("owner_pane_name", 1) or field("owner_agent", 1)
        return ("release", "Returned to todo at the time limit", ("Released the claim of " + previous) if text(previous) else None) \
            if field("status") == "todo" else ("dependency", "Needs decision after the time limit", field("decision_request"))
    if action == timeouts.WARNING:
        detail = "Alert for %s · limit %s" % (field("told"), timeouts.duration((field("limit_minutes") or 0) * 60))
        if text(field("unreached")):
            detail += " · notice to %s not delivered" % field("unreached")
        return "coordination", "Time limit passed" if field("timeout_stage") == "owner" else "Time limit escalated", detail
    if action == timeouts.MISSED:
        return "coordination", "Time limit notice not delivered", field("told")
    if action in ("updated", timeouts.CHANGED) and any(key in changes for key in timeouts.NAMES) and "title" not in changes:
        return "work", "Changed time limits", " · ".join(
            "%s %s" % (state.capitalize(), timeouts.duration(field(key) * 60) if field(key)
                       else "inherited" if kind == "lane" else "default")
            for state, key in timeouts.FIELDS.items() if key in changes)
    if field("status") == "needs decision":
        return "dependency", "Needs decision", field("decision_request")
    if edit and kind == "task":
        state, previous, current = field("status"), field("owner_block", 1), field("owner_block")
        if state in ("todo", "backlog") and text(previous) and not text(current):
            return "release", "Returned to " + state, "Released the task claim"
        label = STATUS_LABELS.get(state)
        if label:
            replacement = field("superseded_by")
            return label[0], label[1], ("Replacement task #" + lua_string(replacement)) if replacement is not None else None
        if action == "updated" and text(state):
            return "work", "Moved to " + lua_string(state), None
    capitalized = action[:1].upper() + action[1:]
    if action in REMINDERS:
        return "coordination", capitalized, field("description")
    if action == "coordinator":
        previous, current = field("coordinator_agent", 1), field("coordinator_agent")
        if text(current):
            if text(previous) and not _same(field("coordinator_block_id", 1), field("coordinator_block_id")):
                return "handoff", "Took over coordination", previous + " → " + current
            return "coordination", "Coordinating project", current
        return "release", "Released coordination", previous
    if action in ("depend", "undepend"):
        other = first(field("requires"), field("requires", 1))
        detail = ("#" + lua_string(other) + "  " + title_at(db, other, event["id"])) if other is not None else None
        return "dependency", "Linked prerequisite" if action == "depend" else "Removed prerequisite", detail
    if action in ARTIFACTS:
        title, location = field("title"), first(field("location"), field("location", 1))
        detail = location
        if text(title):
            detail = (title + " · " + location) if text(location) else title
        if not text(detail):
            detail = field("description")
        if not text(detail):
            detail = "Artifact #" + lua_string(first(field("artifact"), "None"))
        return "artifact", ARTIFACTS[action], detail
    if action in ("scope", "unscope"):
        side = 2 if action == "scope" else 1
        return ("file", "Declared file scope" if side == 2 else "Removed file scope",
                lua_string(first(field("repo", side), "")) + " / " + lua_string(first(field("path", side), "")))
    if action == "prioritized":
        return ("work", "Changed priority",
                lua_string(first(field("priority", 1), "None")) + " → " + lua_string(first(field("priority"), "None")))
    if action == "updated" and changes.get("title"):
        return "work", "Renamed " + lua_string(kind), field("title", 1)
    return "work", WORK.get(action, capitalized) + " " + lua_string(kind), None


def _same(a, b):
    from .values import same
    return same(a, b)


def visible(event):
    return event.get("action") != "state" and (event.get("action") != "deleted" or event.get("kind") == "project")


def contribution(t, row, *, details=False):
    e = event_row(row)
    subject_id = row.get("item")
    if e.get("kind") == "comment":
        subject_id = first(row.get("parent"), first((t.db.items.get(row.get("item")) or {}).get("parent"),
                                                    row.get("item")))
    subject = t.db.items.get(subject_id)
    e["subject_id"], e["subject_kind"] = subject_id, subject["kind"] if subject else row.get("kind")
    e["archived"] = first(subject.get("deleted"), 0) if subject else 1
    changes = e.pop("changes", None) or {}
    category, summary, detail = describe(t.db, e, changes)
    if category == "claim" and changes.get("owner_block") and changes["owner_block"][1] == e.get("block_id"):
        previous = owner_at(t.db, e.get("item"), e["id"] - 1, False)
        if previous and previous["block_id"] != e.get("block_id"):
            e["previous_owner"], category, summary = previous, "handoff", "Took over task"
    elif category in ("review", "finish"):
        owner = owner_at(t.db, e.get("item"), e["id"], True)
        if owner and owner["block_id"] != e.get("block_id"):
            e["task_owner"] = owner
    e["category"], e["summary"] = category, summary
    if details and category == "comment":
        # Use the message as written at this event, including lists and paragraph breaks.
        body, truncated = prefix(detail or "", 240)
        e["detail"] = body + ("…" if truncated else "")
    else:
        e["detail"] = excerpt(detail)
    if details and changes.get("status"):
        e["status"] = changes["status"][1]
    e["subject_title"] = title_at(t.db, subject_id, e["id"])
    return e


def project_feeds(t, rows):
    """Collect the latest contributions for this page in one reverse pass."""
    pending = {}
    for row in rows:
        if row["kind"] == "project":
            row["feed"] = []
            pending[row["id"]] = row["feed"]
    if not pending:
        return
    for event in reversed(events(t.db)):
        feed = pending.get(event.get("project"))
        if feed is None or not visible(event):
            continue
        entry = contribution(t, event)
        message = {k: entry.get(k) for k in ("id", "at", "category", "summary", "subject_id",
                                             "agent", "pane_name", "block_id")}
        if entry.get("pane_program"):
            message["pane_program"] = entry["pane_program"]
        message["text"] = entry["detail"] if entry["category"] == "comment" else entry["subject_title"]
        feed.insert(0, message)
        if len(feed) == 4:
            del pending[event["project"]]
            if not pending:
                break


def page(t, args, after=None):
    actor = None
    if args.get("actor_event") is not None:
        anchor = t.db.events.get(number(args["actor_event"], "actor_event"))
        if not anchor or not t.live_project(anchor):
            fail("No matching agent event")
        actor = anchor.get("block_id")
    rows = [e for e in t.scoped_events(args)
            if visible(e)
            and (after is None or e["id"] > after) and (actor is None or e.get("block_id") == actor)]
    result = t.page(rows, args, True)
    result["items"] = [contribution(t, row) for row in result["items"]]
    return result
