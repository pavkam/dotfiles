"""Bound rework, ask for a decision and return it to the current lead."""
from . import assignment, coordination, inquiries, questions, scheduling, team
from .values import events, fail, is_int, number, version

PENDING = "needs decision"
DEFAULT_TTL = 3
EXHAUSTED = "Return limit reached (%d). How should the lead proceed?"
OVERDUE = "Time limit passed while %s, which used the last return (%d). How should the lead proceed?"
OPTIONS = {
    "ttl": "id ttl version", "request_decision": "id version questions question assignee",
    "block": "id version", "decide": "id version description answers recipient_version",
}


def budget(limit, used=0):
    number(limit, "ttl")
    if limit <= used:
        fail("The limit must exceed the returns already used")
    return {"return_limit": limit, "ttl": limit - used}


def initialize(t, row, args):
    if "questions" in args and row["status"] != PENDING:
        fail("Questions require a task with status needs decision")
    if row["kind"] != "task":
        if "ttl" in args:
            fail("ttl applies only to tasks")
        return
    if "ttl" in args or team.policy(t, row["project"]):
        row.update(budget(args.get("ttl", DEFAULT_TTL)))
    if row["status"] == PENDING:
        row.update(questions.request(args.get("questions")))


def transition(item, values, overdue=False):
    """A pause remembers the review phase. Charge only a backwards handoff."""
    state, old = values.get("status"), item["status"]
    if not state or state == old:
        return
    if state == PENDING:
        fail("Use project escalate with --text PROMPT or --questions JSON")
    if state in ("cancelled", "superseded"):
        values.update(user_hold=None, lead_only=None, resume_from=None, decision_request=None,
                      decision_questions=None, decision_question=None)
        return
    if old in ("cancelled", "superseded") and item.get("ttl") == 0:
        values.update(status=PENDING, decision_request=EXHAUSTED % item["return_limit"],
                      owner_block="", owner_agent="", owner_pane_name="")
        return
    if old == PENDING or item.get("user_hold") or item.get("ttl") == 0:
        fail("A user decision is required. Open Decide on the board")
    if item.get("lead_only"):
        fail("The current lead must claim this decision first")
    if "ttl" not in item:
        return
    origin = item.get("resume_from", old)
    if state == "blocked" and origin in ("in review", "integrating"):
        values["resume_from"] = origin
        return
    values["resume_from"] = None
    returned = (scheduling.holding(item) and state in ("backlog", "todo")
                or origin in ("in review", "integrating") and state == "in progress"
                or origin == "integrating" and state == "in review")
    if returned:
        values["ttl"] = item["ttl"] - 1
        if not values["ttl"]:
            limit = item["return_limit"]
            values.update(status=PENDING, decision_request=OVERDUE % (old, limit) if overdue else EXHAUSTED % limit)


def destination(t, item):
    """Work out the handoff under the board lock, excluding the existing claim."""
    project = item["project"]
    lead = coordination.coordinator(t, project)
    if not lead:
        return None, "general queue"
    group = team.policy(t, project)
    if group:
        others = [row for row in team.active(t, group) if row["id"] != item["id"]]
        if len(others) >= group["wip"] or any(row["owner_block"] == lead["block_id"] for row in others):
            return lead, "lead queue"
    if item["effective_status"] == "unmet prerequisites" or scheduling.conflicts(t, item["id"], True):
        return lead, "lead queue"
    return lead, "lead"


def recipient_version(db, item):
    # A host may qualify a block ID in transit. Pin the coordinator event instead.
    return next((e["id"] for e in reversed(events(db, item["project"])) if e["action"] == "coordinator"), 0)


def context(t, item):
    if item["kind"] != "task" or item["status"] not in (PENDING, "blocked"):
        return
    lead, target = destination(t, item)
    item.update(recipient_version=recipient_version(t.db, item), destination=target, coordinator=lead,
                project_title=t.db.items[item["project"]]["title"],
                lane_title=t.db.items[item["lane"]]["title"])


def request(t, item, group, args):
    if item["status"] == PENDING or item.get("user_hold"):
        fail("A user decision is already pending")
    if item.get("lead_only"):
        fail("Claim the previous decision first")
    form = questions.request(args.get("questions"))
    question = args.get("question")
    if question is not None:
        number(question, "question")
        if not group or not any(q["task"] == item["id"] and q["id"] == question for q in group["questions"]):
            fail("Choose an open question on this task")
    # An escalation asks the user by default, even when a builder was assigned the work.
    target = assignment.fields(t, dict(item, status=PENDING), args["assignee"]) if "assignee" in args else assignment.CLEAR
    t.change(item, {"status": PENDING, **form, **target, "decision_question": question}, "requested decision")


def resolve(t, item, group, args, *, mesh_reply=None):
    """Both the viewer and a verified Mesh reply use the same handoff, limits and question link."""
    asked = inquiries.entered(t.db, item)
    context(t, item)
    if "destination" not in item:
        fail("This task no longer needs a decision")
    if not is_int(args.get("recipient_version")) or args["recipient_version"] != item["recipient_version"]:
        fail("The lead changed. Refresh the question before saving")
    answers = None
    if mesh_reply:
        written = mesh_reply["text"]
        form = item.get("decision_questions") or []
        answers = questions.read(form, written)
        if answers:
            answers, text = questions.answers(form, answers)
        else:
            # Grouped questions take one written reply. Keep the prompts beside the answer.
            text = "%s\n\n%s" % (item.get("decision_request") or "", written.strip())
    elif "decision_questions" in item:
        if "description" in args:
            fail("Use the structured answers for this decision")
        answers, text = questions.answers(item["decision_questions"], args.get("answers"))
    else:
        # Already pending on older boards, blocked by the user, or out of returns.
        if "answers" in args:
            fail("This decision needs a written response")
        text = team.message(args)
    lead, target = item["coordinator"], item["destination"]
    question = item.get("decision_question")
    if question:
        group["questions"] = [q for q in group["questions"] if q["id"] != question]
    title = "User decision" if not mesh_reply or mesh_reply["endpoint"] == "cockpit:me" else "Decision from " + t.pane_name
    if question:
        title += " on #%d" % question
    note = team.comment(t, item, title + (":\n" if answers or mesh_reply else ": ") + text,
                        decision_answers=answers, mesh_reply=mesh_reply)
    values = dict(assignment.CLEAR, status="todo", owner_block="", owner_agent="", owner_pane_name="",
                  decision_request=None, decision_questions=None, decision_question=None, user_hold=None, resume_from=None,
                  lead_only=True if target == "lead queue" else None)
    if item.get("ttl") == 0:
        values["ttl"] = item["return_limit"]
    if target == "lead":
        values.update(status="in progress", owner_block=lead["block_id"], owner_agent=lead["agent"],
                      owner_pane_name=lead["pane_name"], owner_program=lead.get("pane_program", ""))
    t.change(item, values, "decided")
    inquiries.notify(t, item, note, asked, title)
    return note


def run(t, op, args):
    from .engine import CLOSED
    item = t.item(args.get("id"), {"task"})
    number(args.get("version"), "version")
    version(item, args)
    if item["status"] in CLOSED:
        fail("This task is closed")
    group = team.policy(t, item["project"])
    if op in ("block", "decide"):
        if not t.viewer:
            fail("Use Block or Decide in the interactive board")
        if op == "block":
            if item["status"] in ("blocked", PENDING):
                fail("Already blocked")
            t.change(item, {"status": "blocked", "user_hold": True, "lead_only": None}, "blocked by user")
        else:
            resolve(t, item, group, args)
    else:
        if group:
            team.require_lead(t, group)
        if op == "ttl":
            if item["status"] == PENDING or item.get("ttl") == 0:
                fail("Resolve the pending decision first")
            used = item.get("return_limit", 0) - item.get("ttl", 0)
            t.change(item, budget(args.get("ttl"), used), "set return limit")
        else:
            request(t, item, group, args)
    t.refresh([item["id"]])
    return t.item(item["id"])
