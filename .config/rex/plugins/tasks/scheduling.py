"""Ready work and repo-relative scope reservations inside a Tracker transaction."""
import re

from itertools import islice

from task_values import fail, number, page_size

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


def holding(item):
    return not item["deleted"] and (item["status"] in {"in progress", "in review", "integrating"}
                                   or (item["status"] == "blocked" and bool(item["owner_block"])))


def overlaps(a, b):
    return a == b or "." in (a, b) or a.startswith(b + "/") or b.startswith(a + "/")


def conflict_rows(tracker, task):
    scopes = tracker.db.state["task_scopes"]
    wanted = [s for s in scopes if s["task"] == task]
    for scope in scopes:
        item = tracker.db.items[scope["task"]]
        if item["id"] == task or not holding(item):
            continue
        if any(scope["repo"] == w["repo"] and overlaps(scope["path"], w["path"]) for w in wanted):
            yield dict(scope, project=item["project"], lane=item["lane"], status=item["status"], title=item["title"],
                       owner_block=item["owner_block"] or item["block_id"],
                       owner_agent=item["owner_agent"] or item["agent"],
                       owner_pane_name=item["owner_pane_name"] if item["owner_block"] else item["pane_name"])


def check_reservation(tracker, item):
    if holding(item):
        blocker = next(conflict_rows(tracker, item["id"]), None)
        if blocker:
            fail(f"File scope conflict with #{blocker['task']} at {blocker['repo']}:{blocker['path']}"
                 f" held by {blocker['owner_agent']} ({blocker['owner_block']})")


def priority_event(event):
    return event["kind"] == "task" and (event["action"] in {"created", "prioritized"}
                                        or event["action"] == "updated" and "priority" in event["changes"])


def ready_rows(tracker, args, limit):
    filters = {k: tracker.item(args[k], {k})["id"] for k in ("project", "lane") if k in args}
    if "lane" in filters and "project" in filters and tracker.db.items[filters["lane"]]["project"] != filters["project"]:
        fail("Lane belongs to another project")
    boundary = None
    if "cursor" in args:
        event = tracker.db.events.get(number(args["cursor"], "cursor"))
        if not event or not priority_event(event) or any(
                event[k] != v for k, v in filters.items()):
            fail("Cursor does not belong to this queue")
        boundary = (-event["changes"].get("priority", (None, 0))[1], event["item"])
    rows = sorted(tracker.rows("task", effective_status="todo", **filters), key=lambda r: (-r["priority"], r["id"]))
    return list(islice((r for r in rows if (boundary is None or (-r["priority"], r["id"]) > boundary)
                        and not next(conflict_rows(tracker, r["id"]), None)), limit))


def ready_page(tracker, args):
    limit = page_size(args)
    revision = tracker.db.revision
    if "revision" in args and (type(args["revision"]) is not int or args["revision"] != revision):
        fail("Queue revision changed. Restart at the first page")
    rows = ready_rows(tracker, args, limit + 1)
    page = {"items": [dict(r) for r in rows[:limit]], "count": min(len(rows), limit), "revision": revision}
    if len(rows) > limit:
        page["next_cursor"] = next(e["id"] for e in reversed(tracker.db.events.values())
                                   if e["item"] == rows[limit - 1]["id"] and priority_event(e))
    return page


def change_scope(tracker, op, item, args):
    repo, path = scope_key(args)
    scopes = tracker.db.state["task_scopes"]
    old = next((s for s in scopes if (s["task"], s["repo"], s["path"]) == (item["id"], repo, path)), None)
    if (op == "scope") == (old is not None):
        return
    if op == "scope":
        key = max(tracker.db.state.get("scope_floor", 0), max((s["id"] for s in scopes), default=0)) + 1
        tracker.db.state["scope_floor"] = key
        scopes.append(dict(id=key, task=item["id"], repo=repo, path=path))
        check_reservation(tracker, item)
        changes = {"repo": [None, repo], "path": [None, path]}
    else:
        scopes.remove(old)
        changes = {"repo": [repo, None], "path": [path, None]}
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
        return tracker.page((s for s in tracker.db.state["task_scopes"] if s["task"] == item["id"]), args)
    if op == "conflicts":
        return tracker.page(conflict_rows(tracker, item["id"]), args)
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
