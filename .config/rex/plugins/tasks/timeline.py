"""A contribution timeline projected from the immutable task audit."""
import json

from task_values import fail, number


def excerpt(value, limit=200):
    text = " ".join(str(value or "").split())
    return text if len(text) <= limit else text[:limit - 1].rstrip() + "…"


def title_at(db, item, event):
    row = db.execute("""
        SELECT json_extract(changes,'$.title[1]') FROM events
        WHERE item=? AND id<=? AND action IN ('created','updated')
        AND json_type(changes,'$.title')='array' ORDER BY id DESC LIMIT 1""", (item, event)).fetchone()
    return excerpt(row[0]) if row else ""


def recorded_owner(db, item, through, include_released):
    # Assignments always record the actor taking the claim. A release writes an empty block.
    query = """SELECT agent, pane_name, json_extract(changes,'$.owner_block[1]') AS block_id FROM events
        WHERE item=? AND id<=? AND json_type(changes,'$.owner_block')='array'"""
    if not include_released:
        query += " AND json_extract(changes,'$.owner_block[1]')<>''"
    row = db.execute(query + " ORDER BY id DESC LIMIT 1", (item, through)).fetchone()
    return dict(row) if row and row["block_id"] else None


STATUS = {
    "in progress": ("claim", "Started work"), "in review": ("review", "Moved to review"),
    "integrating": ("review", "Started integration"), "done": ("finish", "Completed task"),
    "blocked": ("dependency", "Marked blocked"), "cancelled": ("release", "Cancelled task"),
    "superseded": ("release", "Superseded task"),
}


def describe(db, event, changes):
    action, kind = event["action"], event["kind"]

    def field(key, side=1):
        return changes.get(key, (None, None))[side]

    if action in {"created", "updated"} and kind == "comment":
        return "comment", "Left a comment" if action == "created" else "Edited a comment", field("description")
    if action == "claimed":
        return "claim", "Claimed task", ""
    if kind == "task" and action in {"created", "updated"}:
        status = field("status")
        if status in {"todo", "backlog"} and field("owner_block", 0) and not field("owner_block"):
            return "release", "Returned to " + status, "Released the task claim"
        if status in STATUS:
            group, label = STATUS[status]
            replacement = field("superseded_by")
            return group, label, f"Replacement task #{replacement}" if replacement else ""
        if action == "updated" and status:
            return "work", "Moved to " + status, ""
    if action in {"delivery reminder", "reminder scheduled", "reminder cancelled"}:
        return "coordination", action.capitalize(), field("description") or ""
    if action == "coordinator":
        previous, current = field("coordinator_agent", 0), field("coordinator_agent")
        if previous and current and field("coordinator_block_id", 0) != field("coordinator_block_id"):
            return "handoff", "Took over coordination", f"{previous} → {current}"
        if current:
            return "coordination", "Coordinating project", current
        return "release", "Released coordination", previous
    if action in {"depend", "undepend"}:
        other = field("requires") or field("requires", 0)
        return "dependency", "Linked prerequisite" if action == "depend" else "Removed prerequisite", (
            f"#{other}  {title_at(db, other, event['id'])}")
    if action in {"attached", "artifact updated", "detached"}:
        label = {"attached": "Shared artifact", "artifact updated": "Updated artifact", "detached": "Removed artifact"}
        detail = " · ".join(v for v in (field("title"), field("location") or field("location", 0)) if v)
        return "artifact", label[action], detail or field("description") or f"Artifact #{field('artifact')}"
    if action in {"scope", "unscope"}:
        side = 1 if action == "scope" else 0
        return "file", "Declared file scope" if side else "Removed file scope", f"{field('repo', side)} / {field('path', side)}"
    if action == "prioritized":
        return "work", "Changed priority", f"{field('priority', 0)} → {field('priority')}"
    if action == "updated" and "title" in changes:
        return "work", "Renamed " + kind, field("title", 0)
    label = {"created": "Created", "updated": "Edited", "deleted": "Archived"}.get(action, action.capitalize())
    return "work", label + " " + kind, ""


def page(tracker, args, after=None):
    where, params = tracker.event_scope(args)
    if after is not None:
        where += " AND e.id>?"
        params.append(after)
    if "actor_event" in args:
        anchor = tracker.db.execute("SELECT block_id FROM events WHERE id=?",
                                    (number(args["actor_event"], "actor_event"),)).fetchone()
        if not anchor:
            fail("No matching agent event")
        where += " AND e.block_id=?"
        params.append(anchor[0])
    query = """SELECT e.*, s.id AS subject_id, s.kind AS subject_kind, s.deleted AS archived
        FROM events e JOIN items s ON s.id=CASE WHEN e.kind='comment' THEN e.parent ELSE e.item END
        WHERE e.action<>'state' AND (e.action<>'deleted' OR e.kind='project')""" + where
    result = tracker.page(query, params, "e.id", args, newest=True)
    for event in result["items"]:
        changes = json.loads(event.pop("changes"))
        category, summary, detail = describe(tracker.db, event, changes)
        if category == "claim" and changes.get("owner_block", [None, None])[1] == event["block_id"]:
            owner = recorded_owner(tracker.db, event["item"], event["id"] - 1, include_released=False)
            if owner and owner["block_id"] != event["block_id"]:
                event["previous_owner"] = owner
                category, summary = "handoff", "Took over task"
        elif category in {"review", "finish"}:
            owner = recorded_owner(tracker.db, event["item"], event["id"], include_released=True)
            if owner and owner["block_id"] != event["block_id"]:
                event["task_owner"] = owner
        event.update(category=category, summary=summary, detail=excerpt(detail),
                     subject_title=title_at(tracker.db, event["subject_id"], event["id"]))
    return result
