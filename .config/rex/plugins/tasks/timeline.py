"""A contribution timeline projected from the immutable task audit."""

from task_values import fail, number


def excerpt(value, limit=200):
    text = " ".join(str(value or "").split())
    return text if len(text) <= limit else text[:limit - 1].rstrip() + "…"


def title_at(db, item, event):
    for row in reversed(db.events.values()):
        if row["item"] == item and row["id"] <= event and "title" in row["changes"] and row["action"] in {"created", "updated"}:
            return excerpt(row["changes"]["title"][1])
    return ""


def recorded_owner(db, item, through, include_released):
    for row in reversed(db.events.values()):
        if row["item"] == item and row["id"] <= through and "owner_block" in row["changes"]:
            block = row["changes"]["owner_block"][1]
            if block:
                return dict(block_id=block, agent=row["agent"], pane_name=row["pane_name"])
            if include_released:
                break
    return None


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
    actor = None
    if "actor_event" in args:
        anchor = tracker.db.events.get(number(args["actor_event"], "actor_event"))
        if not anchor:
            fail("No matching agent event")
        actor = anchor["block_id"]
    rows = (e for e in tracker.scoped_events(args) if e["action"] != "state"
            and (e["action"] != "deleted" or e["kind"] == "project")
            and (after is None or e["id"] > after) and (actor is None or e["block_id"] == actor))
    result = tracker.page(rows, args, newest=True)
    for event in result["items"]:
        subject = tracker.db.items[event["parent"] if event["kind"] == "comment" else event["item"]]
        event.update(subject_id=subject["id"], subject_kind=subject["kind"], archived=subject["deleted"])
        changes = event.pop("changes")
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
