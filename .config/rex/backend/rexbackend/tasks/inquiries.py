"""Nonblocking task assignments and decisions, delivered by the board clock.

A request lives on its board. The peer only supplies the original message ID, the verified
mailbox and the answer. Save the recipient before sending, so even an immediate reply can
be checked without trusting a name, a path or a task number from a message.
"""
import os
import re
import time

from ..mesh import content, hostname, message_text, new_id, token
from . import assignment, coordination, jsonx, questions, system
from .values import Failure, collapse, events, prefix

PENDING = "needs decision"
RETRY, SLOWEST, RETRIES = 30, 600, 150
RECEIPTS = 256
GONE = "This task no longer awaits that reply. Nothing was changed."


class Refused(Failure):
    """Only an explicit stale or unauthorized reply may be discarded."""


def entered(db, item):
    """Who asked for this decision or assigned this task."""
    for event in reversed(events(db, item["id"])):
        changes = event.get("changes") or {}
        if event["action"] == "assigned task" or event["action"] == "created" or (
                changes.get("status", [None, None])[1] == PENDING):
            return event


def tapped(form):
    """One tap can choose exactly one label. Other forms take one written reply."""
    if len(form) == 1 and form[0]["type"] == "single":
        options = form[0]["options"]
        if 2 <= len(options) <= 6 and all(option.isprintable() and len(option) <= 100 for option in options):
            return options


def plain(value):
    return "".join(c for c in content.plain(value).replace("\r\n", "\n") if c.isprintable() or c in "\n\t\u200d")


def clip(value, units, suffix="…"):
    """Cockpit measures both the preview and details in UTF-16 code units."""
    data = value.encode("utf-16-le")
    if len(data) <= units * 2:
        return value
    return data[:units * 2 - len(suffix.encode("utf-16-le"))].decode("utf-16-le", "ignore").rstrip() + suffix


def compose(db, item):
    """Keep the phone preview short. The complete form and task context travel in the details."""
    project = db.items[item["project"]]
    home = hostname()
    key = f"{item['id']}@{home}"
    head = "%s · #%s %s" % (prefix(collapse(project["title"]), 60)[0], key, prefix(collapse(item["title"]), 90)[0])
    payload = {"type": "question"}
    lines = []
    if item["status"] == PENDING:
        form = item.get("decision_questions") or []
        choices = tapped(form)
        if choices:
            payload["choices"] = choices
        for i, question in enumerate(form, 1):
            lines.append(questions.numbered(form, i))
            if question["type"] != "text" and not choices:
                lines.extend("  %d. %s" % row for row in enumerate(question["options"], 1))
                lines.append("Choose one." if question["type"] == "single" else "Choose one or more, as in 1, 2.")
            if question.get("allow_other"):
                lines.append("You can also write your own answer.")
        if not form:
            lines.append(item.get("decision_request") or "How should the lead proceed?")
        if len(form) > 1:
            lines.append("Answer all questions in one written reply.")
    elif assignment.block(item):
        lines.append(f"Assigned to you. Read project show {key}. When ready, claim with "
                     f"project claim {item['project']}@{home} --task {key}. Reply here to comment on the task.")
    else:
        lines.append("Assigned to you. Reply here with a question or the result.")
    prompt = plain("\n".join(lines))
    full = plain(head) + "\n" + prompt
    body = clip(full, 300)
    details = plain(item.get("description") or "").strip()
    if body != full:
        details = (prompt + "\n\n" + details).strip()
    if details:
        # A description may contain literal file placeholders, not actual Mesh attachments.
        details = re.sub(content.PLACE, "! ", details)
        payload["details"] = clip(details, content.DETAILS, "…\nRead the rest on the board.")
    return body, payload


def schedule(db):
    """One live route per task. A new decision version always invalidates the previous route."""
    from . import decisions, engine
    known = {row["task"]: row for row in db.state.get("inquiries") or []}
    found = []
    for item in db.items.values():
        decision = item.get("status") == PENDING
        if (item.get("kind") != "task" or item.get("deleted") or item.get("status") in engine.CLOSED
                or not (decision or item.get("assignee_id"))):
            continue
        event = entered(db, item)
        if not event:
            continue
        key = item["id"]
        version = item["version"] if decision else event["id"]
        recipient = decisions.recipient_version(db, item) if decision else None
        row = known.get(key)
        if not row or (row.get("version"), row.get("recipient_version"), row.get("decision")) != (version, recipient, decision):
            row = dict(id=new_id(), task=key, event=event["id"], version=version, decision=decision,
                       recipient_version=recipient)
            if item.get("assignee_id"):
                row["target"] = {key: item[key] for key in assignment.FIELDS}
            # Do not send all the decisions that predate the first run with Mesh mail.
            if key not in known and version <= db.previous_revision:
                row["status"] = "old"
            else:
                message, payload = compose(db, item)
                row.update(status="pending", due=0, message=message, payload=payload)
        found.append(row)
    if found or known:
        db.state["inquiries"] = sorted(found, key=lambda row: row["task"])


def deadlines(state):
    return [row["due"] for row in state.get("inquiries") or [] if row["status"] == "pending"]


def claim(db):
    now = int(time.time())
    for row in db.state.get("inquiries") or []:
        if row["status"] == "pending" and row["due"] <= now:
            attempts = row["attempts"] = row.get("attempts", 0) + 1
            row["due"] = now + min(SLOWEST, RETRY * 2 ** min(attempts - 1, 10))
            return {"inquiry": row["id"], "target": row.get("target"),
                    "message": row["message"], "payload": row["payload"]}


def lookup(db, ident):
    return coordination.find(db.state.get("inquiries") or [], "id", ident)[0]


def send(path, delivery):
    """The implicit recipient can be offline at escalation. Bind it under the lock before the first send."""
    from . import files, remote
    target = delivery["target"]
    if not target:
        target = assignment.resolve("human")

        def pin(db):
            row = lookup(db, delivery["inquiry"])
            if row and row["status"] == "pending":
                return row.setdefault("target", target)
        target = files.transaction(path, True, pin)
        if not target:
            return False
    return remote.inquire(target, delivery["inquiry"], delivery["message"], delivery["payload"])


def settle(db, delivery, received):
    row = lookup(db, delivery["inquiry"])
    if not row or row["status"] != "pending":
        return
    if received:
        row["status"] = "sent"
    elif row.get("attempts", 0) >= RETRIES:
        row["status"] = "missed"
    else:
        return
    discard_payload(row)


def discard_payload(row):
    for key in ("message", "payload", "due", "attempts"):
        row.pop(key, None)


def holder(ident):
    """Find a board from local records only. Recheck under its lock before writing."""
    from . import boards
    for root in boards.roots():
        path = root.rstrip("/") + "/.tasks"
        state = path + "/.board.json"
        if system.is_link(path) or system.is_link(state) or not os.path.isfile(state):
            continue
        raw = system.read(state)
        if raw and ident.encode() in raw:
            data = jsonx.decode(raw)
            if any(row["id"] == ident for key in ("inquiries", "inquiry_receipts") for row in data.get(key) or []):
                return path


def notify(t, item, note, asked, title, *, assignment_reply=False):
    """The current lead hears the result, or the asker when working alone."""
    asker = (asked or {}).get("block_id") or ""
    if coordination.coordinator(t, item["project"]) or system.block(asker.partition("@")[0]):
        t.db.state.setdefault("lead_notices", []).append(
            {"project": item["project"], "task": item["id"], "comment": note["id"],
             "title": title, "block_id": asker, "reply": assignment_reply})


def answer(origin, envelope):
    """Record a verified answer once, even when it overtakes the delivery receipt."""
    from . import decisions, engine, files, reminders, team
    ident, by = token(envelope.get("id")), token(envelope.get("by"))
    text = message_text(envelope.get("message"))
    path = holder(ident)
    if not path:
        raise Refused(GONE)

    def write(db):
        # A receipt can get lost after the handoff closed the question. Return the prior
        # result only for the exact sender and reply. Never run the handoff again.
        receipts = db.state.setdefault("inquiry_receipts", [])
        receipt, _ = coordination.find(receipts, "id", ident)
        if receipt:
            note = db.items.get(receipt["comment"]) or {}
            saved = note.get("mesh_reply") or {}
            if (saved.get("message_id"), saved.get("assignee_id"), saved.get("host"), saved.get("text")) == (
                    ident, by, origin, text):
                return {"task": note["parent"], "comment": note["id"], "repeated": True}
            raise Refused(GONE)
        row = lookup(db, ident)
        item = db.items.get(row["task"]) if row else None
        if not item or item.get("deleted") or item["status"] in engine.CLOSED:
            raise Refused(GONE)
        event = entered(db, item)
        if not event or event["id"] != row["event"] or row["decision"] != (item["status"] == PENDING):
            raise Refused(GONE)
        if row["decision"] and row["version"] != item["version"]:
            raise Refused(GONE)
        target = row.get("target")
        if not target or (target["assignee_id"], target["assignee_host"]) != (by, origin):
            raise Refused("This question went to another mailbox. Nothing was changed.")
        if item.get("assignee_id") and any(target[field] != item.get(field) for field in assignment.FIELDS):
            raise Refused(GONE)
        if row["status"] in ("old", "answered") or (row["status"] == "pending" and not row.get("attempts")):
            raise Refused(GONE)
        address, endpoint = target["assignee"], target["assignee_endpoint"]
        name = assignment.name(address)
        t = engine.new(db, assignment.block(target) or endpoint + "@" + origin, name, name)
        reply = {"message_id": ident, "assignee_id": by, "host": origin, "address": address, "endpoint": endpoint,
                 "version": row["version"], "text": text}
        item = t.item(item["id"], {"task"})
        if row["decision"]:
            if row["recipient_version"] != decisions.recipient_version(db, item):
                raise Refused(GONE)
            note = decisions.resolve(t, item, team.policy(t, item["project"]),
                                     {"recipient_version": row["recipient_version"]}, mesh_reply=reply)
            t.refresh([item["id"]])
        else:
            note = team.comment(t, item, text, mesh_reply=reply)
            row["status"] = "answered"
            discard_payload(row)
            notify(t, item, note, event, "Assignment reply", assignment_reply=True)
        receipts.append({"id": ident, "comment": note["id"]})
        del receipts[:-RECEIPTS]
        return {"task": item["id"], "comment": note["id"]}
    result = files.transaction(path, True, write)
    reminders.ensure_clock(path, True)
    return result
