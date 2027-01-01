"""Ready work and repo-relative reservations on the board that owns the claim."""
import re

from .values import copy, events, fail, first, has_control, is_int, number, ordered, page_size, version

ACTIVE = {"in progress", "in review", "integrating"}


def scope_key(args):
    repo, path = args.get("repo"), args.get("path")
    bad_repo = "repo must be a repository name or a slash-separated repository label"
    if not isinstance(repo, str) or repo == "":
        fail(bad_repo)
    for part in repo.split("/"):
        if not re.fullmatch(r"[A-Za-z0-9_.-]+", part) or part in (".", ".."):
            fail(bad_repo)
    if not isinstance(path, str) or path == "" or path.startswith("/") or "\\" in path:
        fail("path must be a repo-relative POSIX path or '.' for the repo root")
    if has_control(path):
        fail("path must be a single repo-relative POSIX path")
    parts = []
    for part in [p for p in path.split("/") if p]:
        if part == "..":
            fail("path cannot contain '..'")
        if part != ".":
            parts.append(part)
    path = "/".join(parts) if parts else "."
    if re.match(r"[A-Za-z]:", path) or path == "~" or path.startswith("~/"):
        fail("path must be repo-relative")
    return repo.lower(), path


def holding(item):
    return bool(item) and first(item.get("deleted"), 0) == 0 and (
        item.get("status") in ACTIVE or (item.get("status") in ("blocked", "needs decision")
                                         and first(item.get("owner_block"), "") != ""))


def overlaps(a, b):
    return a == b or a == "." or b == "." or a.startswith(b + "/") or b.startswith(a + "/")


def conflicts(t, task, first_only=False):
    scopes = t.db.state["task_scopes"]
    wanted = [scope for scope in scopes if scope.get("task") == task]
    result = []
    if not wanted:
        return result
    for scope in scopes:
        item = t.db.items.get(scope.get("task"))
        if scope.get("task") != task and holding(item):
            for w in wanted:
                if scope.get("repo") == w.get("repo") and overlaps(scope["path"], w["path"]):
                    row = copy(scope)
                    row["project"], row["lane"], row["status"], row["title"] = (
                        item.get("project"), item.get("lane"), item.get("status"), item.get("title"))
                    has_owner = first(item.get("owner_block"), "") != ""
                    row["owner_block"] = item.get("owner_block") if has_owner else item.get("block_id")
                    row["owner_agent"] = (item.get("owner_agent") if first(item.get("owner_agent"), "") != ""
                                          else item.get("agent"))
                    row["owner_program"] = item.get("owner_program" if has_owner else "pane_program", "")
                    row["owner_pane_name"] = (first(item.get("owner_pane_name"), "") if has_owner
                                              else first(item.get("pane_name"), ""))
                    result.append({k: v for k, v in row.items() if v is not None})
                    if first_only:
                        return result
                    break
    return result


def check_reservation(t, item):
    if not holding(item):
        return
    found = conflicts(t, item["id"], True)
    if found:
        blocker = found[0]
        fail("File scope conflict with #%s at %s:%s held by %s (%s)" % (
            blocker.get("task"), blocker.get("repo"), blocker.get("path"), blocker.get("owner_agent"),
            blocker.get("owner_block")))


def priority_event(event):
    return event.get("kind") == "task" and (
        event.get("action") in ("created", "prioritized")
        or (event.get("action") == "updated" and (event.get("changes") or {}).get("priority") is not None))


def ready_rows(t, args, limit, public=False, given=False):
    """What can be claimed now. Tasks given to others count only with given, which the viewer shows."""
    from . import assignment, team
    filters = {"effective_status": "todo"}
    if args.get("task") is not None:
        filters["id"] = args["task"]
    for key in ("project", "lane"):
        if args.get(key) is not None:
            filters[key] = t.item(args[key], {key})["id"]
    if "project" in filters and "lane" in filters and t.db.items[filters["lane"]].get("project") != filters["project"]:
        fail("Lane belongs to another project")
    priority = boundary = None
    if args.get("cursor") is not None:
        e = t.db.events.get(number(args["cursor"], "cursor"))
        if (not e or not priority_event(e) or ("project" in filters and e.get("project") != filters["project"])
                or ("lane" in filters and e.get("lane") != filters["lane"])):
            fail("Cursor does not belong to this queue")
        change = (e.get("changes") or {}).get("priority") or [None, None]
        priority, boundary = first(change[1], 0), e.get("item")
    candidates = ordered(t.rows("task", filters), lambda a, b: (
        a["priority"] > b["priority"] if a["priority"] != b["priority"] else a["id"] < b["id"]))
    rows, eligibility = [], {}
    for row in candidates:
        key = (row["project"], row["lane"])
        if key not in eligibility:
            group = team.policy(t, row["project"])
            eligibility[key] = not group or not team.capacity(t, group, row["lane"], public)
        if not eligibility[key]:
            continue
        if row.get("assignee") and not given and not assignment.mine(t, row, public=public):
            continue
        if row.get("lead_only"):
            from .coordination import coordinator
            lead = coordinator(t, row["project"])
            if not lead or (not public and lead["block_id"] != t.block):
                continue
            group = team.policy(t, row["project"])
            if group and any(r["owner_block"] == lead["block_id"] for r in team.active(t, group)):
                continue
        if ((boundary is None or row["priority"] < priority
             or (row["priority"] == priority and row["id"] > boundary))
                and not conflicts(t, row["id"], True)):
            rows.append(row)
            if len(rows) == limit:
                break
    return rows


def ready_page(t, args, public=True):
    limit, revision = page_size(args), t.db.revision
    if args.get("revision") is not None and (not is_int(args["revision"]) or args["revision"] != revision):
        fail("Queue revision changed. Restart at the first page")
    rows = ready_rows(t, args, limit + 1, public, given=public)
    page = {"items": rows, "count": min(limit, len(rows)), "revision": revision}
    if len(rows) > limit:
        rows.pop()
        for event in reversed(events(t.db, rows[limit - 1]["id"])):
            if priority_event(event):
                page["next_cursor"] = event["id"]
                break
        if "next_cursor" not in page:
            fail("No priority history for queue cursor")
    return page


def change_scope(t, op, item, args):
    repo, path = scope_key(args)
    scopes = t.db.state["task_scopes"]
    found = None
    last = t.db.state.get("scope_floor") or 0
    for index, scope in enumerate(scopes):
        last = max(last, scope["id"])
        if scope.get("repo") == repo and scope.get("path") == path and scope.get("task") == item["id"]:
            found = index
    if op == "scope":
        if found is not None:
            return
        from .values import next_id
        scope_id = next_id(last)
        scopes.append({"id": scope_id, "task": item["id"], "repo": repo, "path": path})
        check_reservation(t, item)
        t.db.state["scope_floor"] = scope_id
        t.log(item, op, {"repo": [None, repo], "path": [None, path]})
    elif found is not None:
        del scopes[found]
        t.log(item, op, {"repo": [repo, None], "path": [path, None]})


def run(t, op, args):
    if op in ("queue", "claim"):
        if args.get("project") is None:
            fail("Specify the project")
        from . import assignment, team
        if args.get("task") is not None and not assignment.mine(t, t.item(args["task"], {"task"})):
            fail("Task #%d is not given to you. Claim without it for the next task" % args["task"])
        found = ready_page(t, args, False) if op == "queue" else {"items": ready_rows(t, args, 1)}
        group = team.policy(t, args["project"])
        if not found["items"] and group:
            reason = team.capacity(t, group, args.get("lane"))
            found["reason"] = reason or "No eligible work here. Check prerequisites, file conflicts and lane assignments"
        if op == "queue":
            return found
        if not found["items"]:
            if args.get("task") is not None:
                found.setdefault("reason", "Task #%d is not ready. Check its status, prerequisites and file conflicts" % args["task"])
            return {"claimed": False, **({"reason": found["reason"]} if "reason" in found else {})}
        task = found["items"][0]
        t.change(task, {"status": "in progress", "owner_block": t.block, "owner_agent": t.agent,
                        "owner_pane_name": t.pane_name, "lead_only": None}, "claimed")
        t.refresh([task["id"]])
        from . import timeouts
        return {"claimed": True, "task": timeouts.annotate(t.db, t.item(task["id"]))}
    item = t.item(args.get("id"), {"task"})
    if op == "scopes":
        return t.page([s for s in t.db.state["task_scopes"] if s.get("task") == item["id"]], args)
    if op == "conflicts":
        return t.page(conflicts(t, item["id"]), args)
    version(item, args)
    if op == "prioritize":
        priority = args.get("priority")
        if not is_int(priority) or not -2147483648 <= priority <= 2147483647:
            fail("priority must be a signed 32-bit integer")
        t.change(item, {"priority": priority}, "prioritized")
    elif op in ("scope", "unscope"):
        change_scope(t, op, item, args)
    else:
        fail("Unknown scheduling operation")
    return t.item(item["id"])
