"""Optional project rules for cooperative agents. All decisions use the board lock."""
from . import assignment, coordination, scheduling, timeouts
from .values import clean, events, fail, number, pair, trim, version

OPTIONS = {
    "team": "project wip version", "join": "project",
    "assign": "project member role lane version", "recover": "project version description",
    "ask": "id description", "answer": "id description", "review": "id version description",
}


def policy(t, project):
    return next((row for row in t.db.state.get("teams", []) if row["project"] == project), None)


def lead(t, group):
    return coordination.coordinator(t, group["project"]) or {}


def require_lead(t, group, lane=None):
    """The project lead, or for work of one lane the agent it delegated that lane to. A person at the interactive board
    (the viewer's own actions) needs neither."""
    if t.viewer:
        return
    if lead(t, group).get("block_id") != t.block and not (lane and assignment.lead_of_lane(t, lane)):
        fail("Only the team lead can do that. Check the project brief")


def member(t, group):
    if lead(t, group).get("block_id") == t.block:
        return {"role": "lead", "block_id": t.block}
    return next((m for m in group["members"] if m["block_id"] == t.block), {})


def active(t, group):
    return [task for task in t.db.items.values() if task.get("kind") == "task"
            and task.get("project") == group["project"] and scheduling.holding(task)]


def in_lane(actor, lane):
    return not actor.get("lane") or actor["lane"] == lane


def capacity(t, group, lane=None, public=False):
    """The viewer shows dispatchable work. API callers see their own eligibility."""
    tasks = active(t, group)
    if not public:
        actor = member(t, group)
        if not actor:
            return "Join the team and ask the lead for an assignment"
        if actor["role"] not in ("lead", "builder"):
            if actor["role"] == "pending":
                return "Waiting for the lead to assign your role"
            return "Review submissions in place. Only builders and the lead claim tasks"
        if lane and not in_lane(actor, lane):
            return "Assigned to lane #%d" % actor["lane"]
        for task in tasks:
            if task["owner_block"] == t.block:
                return "Already holding task #%d" % task["id"]
    if len(tasks) >= group["wip"]:
        return "Project WIP limit reached (%d). Check active tasks in the brief" % group["wip"]


def reviews(group, task):
    return [r for r in group["reviews"] if r["task"] == task["id"] and r["version"] == task["version"]]


def missing_reviews(group, task):
    recorded = reviews(group, task)
    missing = [] if any(r["role"] == "reviewer" for r in recorded) else ["reviewer"]
    if any(m["role"] == "ux" and in_lane(m, task["lane"]) for m in group["members"]):
        if not any(r["role"] == "ux" for r in recorded):
            missing.append("ux")
    return missing


def snapshot(t, group):
    work = []
    lanes = [{"lane": lane["id"], "title": lane["title"], "lead": lane["lead"]}
             for lane in sorted(t.rows("lane", {"project": group["project"]}), key=lambda row: row["id"])
             if lane.get("lead")]
    for task in active(t, group):
        row = {k: task.get(k) for k in ("id", "title", "lane", "owner_block", "owner_pane_name",
                                         "status", "effective_status", "version", "ttl", "return_limit", "user_hold")}
        row["reviews"] = reviews(group, task)
        if task["status"] == "in review":
            row["missing_reviews"] = missing_reviews(group, task)
        row["artifacts"], row["prior_artifacts"] = evidence(t, task)
        row["last_event"] = task["version"]
        work.append(row)
    by_id = {r["id"]: r for r in work}
    for event in reversed(events(t.db)):
        if not by_id:
            break
        if event["action"] in timeouts.CLOCK:
            continue
        row = by_id.pop(event.get("parent") if event["kind"] == "comment" else event["item"], None)
        if row:
            row["last_event"], row["at"] = event["id"], event["at"]
    pending = t.rows("task", {"project": group["project"], "status": "needs decision"})
    escalated = {r.get("decision_question") for r in pending}
    actions = [{"action": "answer", "id": q["id"], "task": q["task"]}
               for q in group["questions"] if q["id"] not in escalated]
    actions.extend({"action": "await decision" if r.get("assignee") else "await user decision",
                    "task": r["id"]} for r in pending)
    holds = t.rows("task", {"project": group["project"], "status": "blocked", "user_hold": True})
    actions.extend({"action": "await user release", "task": r["id"]} for r in holds)
    actions.extend({"action": "assign", "member": m["member"]} for m in group["members"] if m["role"] == "pending")
    registered = {m["block_id"] for m in group["members"] if m["role"] == "builder"}
    registered.add(lead(t, group).get("block_id"))
    for row in work:
        if row["owner_block"] not in registered:
            actions.append({"action": "check orphaned claim", "task": row["id"]})
        if row["status"] == "needs decision" or row.get("user_hold"):
            continue
        state = row["effective_status"]
        if state == "in review":
            action = "review" if row["missing_reviews"] else "decide"
        elif state == "integrating":
            action = "verify"
        elif state in ("blocked", "unmet prerequisites"):
            action = "unblock"
        else:
            action = "check progress"
        actions.append({"action": action, "task": row["id"]})
    if len(work) < group["wip"]:
        ready = scheduling.ready_rows(t, {"project": group["project"]}, group["wip"] - len(work), public=True)
        actions.extend({"action": "lead claim" if r.get("lead_only") else "dispatch",
                        "task": r["id"], "lane": r["lane"]} for r in ready)
    if not actions:
        state = t.db.items[group["project"]]["effective_status"]
        actions.append({"action": "finish" if state == "done" else "check backlog, prerequisites and conflicts"})
    return {"wip": group["wip"], "used": len(work), "lead": lead(t, group), "members": group["members"],
            "questions": group["questions"], "active": work, "role": member(t, group).get("role", "observer"),
            "lane_leads": lanes, "decisions": pending,
            "lead_queue": t.rows("task", {"project": group["project"], "lead_only": True}), "next": actions}


def configure(t, project, group, args):
    limit = number(args.get("wip"), "wip")
    current = coordination.coordinator(t, project["id"])
    if current and current["block_id"] != t.block:
        fail("Only the current coordinator can start or configure the team")
    if group is None:
        group = {"project": project["id"], "members": [], "questions": [], "reviews": []}
        if active(t, group):
            fail("Finish or return existing claims before starting team mode")
        t.db.state.setdefault("teams", []).append(group)
        from . import decisions
        for task in t.rows("task", {"project": project["id"]}):
            if "ttl" not in task and task["status"] not in ("done", "cancelled", "superseded"):
                t.change(task, decisions.budget(decisions.DEFAULT_TTL), "set return limit")
        t.refresh([project["id"]])
    if limit < len(active(t, group)):
        fail("WIP cannot be lower than the number of active tasks")
    coordination.assign_coordinator(t, {"id": project["id"]}, True)
    if group.get("wip") != limit:
        t.log(project, "set team limit", {"wip": pair(group.get("wip"), limit)})
        group["wip"] = limit
    return group


def register(t, project, group):
    if not lead(t, group):
        fail("The team has finished. The next lead must reopen it first")
    current = member(t, group)
    if current.get("role") == "lead":
        fail("Already leading this project")
    coordination.set_watch(t, project["id"], True)
    if not current:
        current = {"block_id": t.block, "role": "pending", "pane_name": t.pane_name}
        current["member"] = t.log(project, "joined team", {"role": pair(None, "pending")})
        group["members"].append(current)
    elif current["pane_name"] != t.pane_name:
        t.log(project, "renamed member", {"pane_name": pair(current["pane_name"], t.pane_name)})
        current["pane_name"] = t.pane_name
    return current


def assign(t, project, group, args):
    key = number(args.get("member"), "member")
    row = next((r for r in group["members"] if r["member"] == key), None)
    role, lane = args.get("role"), args.get("lane")
    if lead(t, group).get("block_id") != t.block:
        # A lane lead staffs its own lane: it takes pending members into it and releases the ones restricted to it.
        target = (row or {}).get("lane") if role == "remove" else lane
        if not (target and assignment.lead_of_lane(t, target) and (
                role == "remove" or not row or row["role"] == "pending" or row.get("lane") == target)):
            require_lead(t, group)
    if not row:
        fail("Unknown member. Have the pane join first and read its member number from the brief")
    if role not in ("builder", "reviewer", "ux", "remove"):
        fail("Choose builder, reviewer, ux or remove")
    if lane is not None and (role == "remove" or t.item(lane, {"lane"})["project"] != project["id"]):
        fail("Choose a lane in this project for the assignment")
    if row["role"] == role and row.get("lane") == lane:
        return row
    if any(task["owner_block"] == row["block_id"] for task in active(t, group)):
        fail("Finish or return this member's claim before reassignment")
    t.log(project, "assigned member", {"member": pair(key, key), "role": pair(row["role"], role),
                                       "lane": pair(row.get("lane"), lane)})
    if role == "remove":
        group["members"].remove(row)
        return {"member": key, "removed": True}
    row["role"] = role
    row.pop("lane", None)
    if lane:
        row["lane"] = lane
    return row


def message(args):
    value = trim(clean(args.get("description"), "description"))
    if not value:
        fail("Include a nonempty description")
    return value


def comment(t, task, text, *, decision_answers=None, mesh_reply=None):
    return t.create({"kind": "comment", "parent": task["id"], "description": text},
                    decision_answers=decision_answers, mesh_reply=mesh_reply)


def collaborate(t, op, args):
    item = t.item(args.get("id"), {"comment"} if op == "answer" else {"task"})
    group = policy(t, item["project"])
    if not group:
        fail("Start team mode on this project first")
    text = message(args)
    if op == "answer":
        question = next((q for q in group["questions"] if q["id"] == item["id"]), None)
        require_lead(t, group, question and t.db.items[question["task"]].get("lane"))
        if not question:
            fail("No open question with that comment ID")
        task = t.item(question["task"])
        if task["status"] == "needs decision" and task.get("decision_question") == item["id"]:
            fail("This question is awaiting a user decision")
        group["questions"].remove(question)
        return comment(t, t.item(question["task"]), "Decision on #%d: %s" % (item["id"], text))
    actor = member(t, group)
    if actor.get("role") in (None, "pending") or not in_lane(actor, item["lane"]):
        fail("Ask the lead for an assignment in this lane")
    if op == "ask":
        if not scheduling.holding(item) or item["status"] == "integrating":
            fail("Ask on an active task before integration")
        note = comment(t, item, "Question for lead: " + text)
        group["questions"].append({"id": note["id"], "task": item["id"], "description": text,
                                   "block_id": t.block, "pane_name": t.pane_name})
        return note
    contributed = any(e["block_id"] == t.block and e["action"] in ("attached", "artifact updated")
                      for e in events(t.db, item["id"]))
    if actor["role"] not in ("reviewer", "ux") or t.block == item["owner_block"] or contributed:
        fail("An independent reviewer in this lane must review the task")
    number(args.get("version"), "version")
    version(item, args)
    if item["effective_status"] != "in review":
        fail("Review only a submission that is in review")
    if any(r["block_id"] == t.block and r["role"] != actor["role"] for r in reviews(group, item)):
        fail("Use separate panes for correctness and UX review")
    title = "UX review" if actor["role"] == "ux" else "Review"
    note = comment(t, item, "%s of task version %d: %s" % (title, item["version"], text))
    group["reviews"].append({"task": item["id"], "version": item["version"], "role": actor["role"],
                             "block_id": t.block, "comment": note["id"]})
    return note


def run(t, op, args):
    if op in ("ask", "answer", "review"):
        return collaborate(t, op, args)
    project = t.item(args.get("project"), {"project"})
    version(project, args)
    group = policy(t, project["id"])
    if op == "team":
        group = configure(t, project, group, args)
    elif not group:
        fail("Start team mode on this project first")
    elif op == "join":
        return register(t, project, group)
    elif op == "assign":
        return assign(t, project, group, args)
    elif op == "recover":
        number(args.get("version"), "version")
        if member(t, group) or not lead(t, group):
            fail("Recovery requires a replacement lead pane outside the current team")
        reason = message(args)
        coordination.assign_coordinator(t, {"id": project["id"], "version": args["version"]}, True)
        comment(t, project, "Lead recovery: " + reason)
    return snapshot(t, group)


def evidence(t, item):
    """Separate the current claim or rework from historical handoffs."""
    fresh = set()
    for event in reversed(events(t.db, item["id"])):
        old, new = event["changes"].get("status", (None, None))
        if event["action"] in ("claimed", "decided") or (old in ("in review", "integrating") and new != "integrating"):
            break
        if event["action"] in ("attached", "artifact updated"):
            fresh.add(event["changes"]["artifact"][1])
    current, previous = [], []
    for artifact in t.db.state.get("artifacts", []):
        if artifact["item"] == item["id"] and not coordination.removed(artifact):
            target = current if artifact["id"] in fresh else previous
            target.append(artifact["location"])
    return current, previous


def transition(t, group, item, args, is_lead, delegated=False):
    old, state = item["status"], args.get("status")
    if delegated and not is_lead and (old == "integrating" or state in ("integrating", "done")):
        fail("Only the project lead integrates reviewed work and closes it")
    if not (is_lead or delegated):
        if (item["owner_block"] != t.block or not scheduling.holding(item)
                or member(t, group).get("role") != "builder"):
            fail("Only the current owner or lead may change this task")
        if set(args) - {"id", "status", "version"} or old == "integrating" or state not in (
                "blocked", "in progress", "in review", "todo"):
            fail("Only the lead may plan, integrate or close work")
    if state is None:
        return
    if state in ("todo", "backlog", "cancelled", "superseded", "superseeded"):
        return
    if state == "blocked" and not scheduling.holding(item):
        return
    if not scheduling.holding(item):
        fail("Use claim to start a team task")
    if state in ("blocked", "in progress"):
        return
    if item["effective_status"] == "unmet prerequisites":
        fail("Resolve the unmet prerequisites first")
    if set(args) - {"id", "status", "version"}:
        fail("Submit and integrate separately from task edits")
    if state == "in review":
        if old != "in progress" or not evidence(t, item)[0]:
            fail("Attach a deliverable during this claim and submit from in progress")
    elif state == "integrating":
        merging = next((r for r in active(t, group) if r["status"] == "integrating"), None)
        if merging:
            fail("Finish integration of task #%d or return it for rework first" % merging["id"])
        missing = missing_reviews(group, item)
        if old != "in review" or missing:
            fail("Submit for independent review of the current version. Missing: " + ", ".join(missing))
        if any(q["task"] == item["id"] for q in group["questions"]):
            fail("Answer the open questions before integration")
    elif state == "done":
        last = t.db.events.get(item["version"]) or {"changes": {}}
        if old != "integrating" or last["changes"].get("effective_status") != ["in review", "integrating"]:
            fail("Integrate the reviewed version first. Return changed work to in progress")


def guard(t, op, args):
    """Apply team rules also to ordinary tracker writes, including bulk operations."""
    if op in ("watch", "unwatch", "ack", "claim", "attachment_part"):
        return
    if op == "create":
        if args.get("kind") == "project":
            return
        item = t.item(args.get("parent"))
    elif op == "remind":
        item = t.item(args.get("project"), {"project"})
    elif op == "cancel_reminder":
        row = next((r for r in t.db.state["reminders"] if r["id"] == args.get("id")), None)
        if not row:
            return
        item = t.item(row["project"])
    else:
        item = t.item(args.get("id"))
    group = policy(t, item["project"])
    if not group:
        return
    is_lead = lead(t, group).get("block_id") == t.block
    # The lane lead acts as the lead for the tasks of its lane, not for the lane or project itself.
    own = item.get("lane") is not None and assignment.lead_of_lane(t, item["lane"])
    delegated = not is_lead and own and (item["kind"] == "task" or (
        item["kind"] == "lane" and (op == "cancel" or (op == "create" and args.get("kind") == "task"))))
    if op == "create":
        if args.get("kind") == "comment":
            return
        if args.get("kind") == "task" and args.get("status", "backlog") not in (
                "backlog", "todo", "blocked", "needs decision"):
            fail("Create planned work and use claim to start it")
    if op == "update":
        if item["kind"] == "comment":
            fail("Team comments are append-only. Post a follow-up")
        if item["kind"] == "task":
            return transition(t, group, item, args, is_lead, delegated)
    if op in ("attach", "detach", "attach_image") and item["kind"] == "task":
        if item["status"] not in ("in progress", "blocked") or not item["owner_block"]:
            fail("Return work to in progress before changing deliverables")
        if item["owner_block"] == t.block and member(t, group).get("role") == "builder":
            return
    if not delegated:
        require_lead(t, group)
    if op == "uncoordinate":
        if item["effective_status"] != "done" or group["questions"]:
            fail("Finish the team project and resolve its questions before releasing the lead")
        group["members"].clear()
    if op == "coordinate":
        fail("Use team to refresh the lead or recover from a replacement pane")
