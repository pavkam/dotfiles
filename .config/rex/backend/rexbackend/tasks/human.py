"""How project prints for people. --human shows these views, and every other reply the generic rendering."""
import sys
import time

from .. import _output as output
from . import assignment, scheduling, timeouts
from .reminders import timestamp

STATUS = {"done": "ok", "in progress": "warn", "in review": "warn", "integrating": "warn", "blocked": "error",
          "needs decision": "error", "unmet prerequisites": "muted", "cancelled": "muted", "superseded": "muted",
          "backlog": "muted", "open": "value", "todo": "value"}


def tint(value, role="value"):
    return output.paint(value, role)


def paragraph(text, pad="  "):
    """Text of several lines, each one cleaned on its own."""
    return "\n".join(pad + output.clean(line) for line in str(text).splitlines() if line.strip())


def is_item(value):
    return isinstance(value, dict) and "id" in value and "kind" in value and ("title" in value or value["kind"] == "comment")


def item(row, extra=""):
    """One line: kind and ID, status, title, then who has it and where it is."""
    state = row.get("effective_status") or row.get("status") or ""
    head = f"{output.paint(str(row['kind']) + ' #' + str(row['id']), 'label')}"
    parts = [head, output.paint(state, STATUS.get(state, "value")) if state else "", output.paint(row.get("title", ""), "heading")]
    tail = []
    if row.get("owner_pane_name") or row.get("owner_agent"):
        tail.append("by " + (row.get("owner_pane_name") or row.get("owner_agent")))
    if row.get("assignee") and (row.get("status") == "needs decision" or not row.get("owner_block")):
        tail.append("for " + assignment.name(row["assignee"]))
    if row.get("kind") == "lane" and row.get("lead"):
        tail.append("lead " + assignment.name(row["lead"]))
    if row.get("board"):
        tail.append("on " + row["board"])
    if row.get("priority"):
        tail.append(f"priority {row['priority']}")
    if row.get("total"):
        tail.append(f"{row.get('completed', 0)}/{row['total']} done")
    if row.get("version") is not None:
        tail.append(f"v{row['version']}")
    if row.get("limit_minutes"):
        extra = spent(row) + extra
    line = " ".join(p for p in parts if p)
    return line + (f"  {output.paint(', '.join(map(str, tail)), 'muted')}" if tail else "") + extra


def spent(row, now=None):
    """How long a task has been in its status, of how long it may, and what the board does next."""
    since, limit = timestamp(row.get("status_since")), row["limit_minutes"] * 60
    now = time.time() if now is None else now
    stage, due = row.get("timeout_stage"), row.get("timeout_due")
    text = f"{timeouts.duration(int(now) - since)} of {timeouts.duration(limit)}" if since else f"limit {timeouts.duration(limit)}"
    if stage:
        last = row.get("ttl") == 1 and scheduling.holding(row)  # The last return asks the user instead.
        then = ("lead alert" if row.get("timeout_lead_next") else "next alert") if stage == "owner" else "needs decision" if last else "reopens"
        text += (", alert missed, " if row.get("timeout_missed") else ", ") + then + (
            f" in {timeouts.left(due, now)}" if due else "")
    late = since and now - since >= limit
    near = since and now - since >= limit * 0.8
    return "  " + output.paint(text, "error" if stage or late else "warn" if near else "muted")


def limits(row):
    """The limits of a project or lane. The ones it sets itself stand out."""
    unset = " (inherited)" if row["kind"] == "lane" else " (default)"
    parts = [f"{output.clean(state)} " + output.paint(timeouts.duration(row["time_limits"][key] * 60)
                                                      + ("" if row.get(key) else unset), "value" if row.get(key) else "muted")
             for state, key in timeouts.FIELDS.items() if key in row["time_limits"]]
    return f"{output.paint('time limits', 'label')} " + " · ".join(parts)


def comment(row):
    who = row.get("pane_name") or row.get("agent") or ""
    head = f"{output.paint('comment #' + str(row.get('id', '')), 'label')} {tint(who)} {output.paint(row.get('at', ''), 'muted')}"
    return head.rstrip() + "\n" + paragraph(row.get("description") or row.get("title") or "", "    ")


def event(row):
    who = row.get("pane_name") or row.get("agent") or ""
    what = row.get("summary") or f"{row.get('action', '')} {row.get('kind', '')}".strip()
    subject = f" #{row['item']}" if row.get("item") is not None else ""
    line = f"{output.paint('event #' + str(row.get('id', '')), 'label')} {output.paint(row.get('at', ''), 'muted')} {tint(who)} {output.clean(what)}{output.clean(subject)}"
    return line + (f"\n{paragraph(row['detail'], '    ')}" if row.get("detail") else "")


def section(title, rows, each):
    if not rows:
        return ""
    return f"\n{output.paint(title, 'heading')}\n" + "\n".join(each(r) if isinstance(r, dict) else tint(r) for r in rows)


def told(rows):
    if not rows:
        return ""
    def each(row):
        role = {"acknowledged": "ok", "read": "ok", "received": "warn", "pending": "warn"}.get(row.get("status"), "error")
        line = f"  {output.paint('told', 'label')} {tint(row.get('to', ''))} {output.paint(row.get('status', ''), role)}"
        return line + (f" {output.clean(row['reason'])}" if row.get("reason") else "")
    return "\n" + "\n".join(each(r) for r in rows)


def question(row):
    return (f"{output.paint('question #' + str(row.get('id', '')), 'label')} on task #{row.get('task', row.get('parent', ''))} "
            f"{tint(row.get('pane_name', ''))}\n{paragraph(row.get('description') or row.get('title') or '', '    ')}")


def decision(row):
    return item(row) + ("\n" + paragraph(row["decision_request"], "    ") if row.get("decision_request") else "")


def step(row):
    parts = [row.get("action", "")] + ([f"task #{row['task']}"] if row.get("task") is not None else []) \
        + ([f"member {row['member']}"] if row.get("member") is not None else []) \
        + ([f"lane #{row['lane']}"] if row.get("lane") is not None else [])
    return f"{output.paint('next', 'label')} {output.clean(' '.join(map(str, parts)))}"


def work(row):
    extra = f"  {output.paint('needs review: ' + ', '.join(row['missing_reviews']), 'warn')}" if row.get("missing_reviews") else ""
    return item({"kind": "task", **row}, extra)


def people(reply):
    """The team of a project: who leads and works, what waits for a decision and what to do next."""
    team = reply.get("team") or {}
    rows = []
    if team.get("wip") is not None:
        rows.append(f"{output.paint('team', 'label')} {team.get('used', 0)}/{team['wip']} tasks in progress"
                    + (f", you are {output.clean(team['role'])}" if team.get("role") else ""))
    if team.get("lead"):
        rows.append(f"{output.paint('lead', 'label')} {tint(team['lead'].get('pane_name', ''))} "
                    f"{output.paint(team['lead'].get('address', ''), 'muted')}")
    for lane in team.get("lane_leads") or []:
        rows.append(f"{output.paint('lane lead', 'label')} {tint(assignment.name(lane.get('lead', '')))} "
                    f"{output.paint('lane #' + str(lane.get('lane', '')) + ' ' + lane.get('title', ''), 'muted')}")
    for member in team.get("members") or []:
        rows.append(f"{output.paint('member ' + str(member.get('member', '')), 'label')} {tint(member.get('pane_name', ''))} "
                    f"{member.get('role', '')} {output.paint(member.get('address', ''), 'muted')}")
    if reply.get("coordinator"):
        rows.append(f"{output.paint('coordinator', 'label')} {tint(reply['coordinator'].get('pane_name', ''))}")
    text = "\n" + "\n".join(rows) if rows else ""
    pending = "Pending decisions" if any(r.get("assignee") for r in team.get("decisions") or []) else "Waiting for the user"
    for title, key, each in ((pending, "decisions", decision), ("Questions", "questions", question),
                             ("Active", "active", work), ("Lead queue", "lead_queue", item), ("Next", "next", step)):
        text += section(title, team.get(key), each)
    return text


def waiting(row):
    who = assignment.name(row.get("assignee")) or "the user"
    return output.paint("Waiting for " + who, "warn") + "\n" + paragraph(row["decision_request"])


def detail(reply):
    head = item(reply["item"])
    body = paragraph(reply["item"]["description"]) if reply["item"].get("description") else ""
    out = [head] + ([body] if body else []) + ([limits(reply["item"])] if reply["item"].get("time_limits") else [])
    if reply["item"].get("decision_request"):
        out.append(waiting(reply["item"]))
    lines = ((("lanes", "Lanes"), item), (("tasks", "Tasks"), item), (("needs", "Needs"), item))
    for (key, title), each in lines:
        out.append(section(title, reply.get(key), each))
    out.append(section("Paths", [f"{p.get('repo', '')}:{p.get('path', '')}" if isinstance(p, dict) else p
                                 for p in reply.get("paths") or []], tint))
    out.append(section("Conflicts", reply.get("conflicts"), lambda c: item(c) if is_item(c) else tint(str(c))))
    out.append(section("Artifacts", reply.get("artifacts"), lambda a: f"{output.paint(a.get('kind', ''), 'label')} "
                       + (f"{tint(a.get('title', ''))} {output.clean(picture(a))} #{a['id']}" if a.get("attachment")
                          else tint(a.get('location', '')))
                       + (f"  {output.clean(a['description'])}" if a.get("description") else "")))
    out.append(people(reply))
    out.append(section("Comments", reply.get("comments"), comment))
    return "\n".join(p for p in out if p)


def size(count):
    """Bytes as people read them."""
    if count < 1024:
        return f"{count} bytes"
    return f"{count / 1024:.1f} KiB" if count < 1024 ** 2 else f"{count / 1024 ** 2:.1f} MiB"


def picture(row):
    """What an image artifact is: its stored name, size and, when known, its pixels."""
    info = row.get("attachment") or {}
    pixels = f", {info['width']}x{info['height']}" if info.get("width") else ""
    return f"{info.get('name', '')} ({size(info.get('size', 0))}{pixels})" + (" MISSING" if info.get("missing") else "")


def attached(rows):
    return "\n".join(f"{output.paint('attached', 'ok')} image #{r['id']} {tint(r.get('title', ''))} to #{r['item']}: "
                     f"{output.clean(picture(r))}" for r in rows)


def merged(data):
    """What a merge moved, one line per source, then the target."""
    lines = []
    for row in data["merged"]:
        if "project" in row:
            lines.append(f"{output.paint('merged', 'ok')} project #{row['from']} into #{row['project']}: "
                         f"{row['lanes']} lanes, {row['tasks']} tasks")
        else:
            lines.append(f"{output.paint('merged', 'ok')} lane #{row['from']} into #{row['lane']}: {row['tasks']} tasks")
    return "\n".join(lines + [item(data["item"])])


def compacted(data):
    """What a compaction keeps and what it throws away."""
    body, removed = data["compacted"], data["compacted"]["removed"]
    head = "Would compact" if data.get("dry_run") else "Compacted"
    note = " (dry run, nothing changed)" if data.get("dry_run") else ""
    kept = f"{body['lanes']} lanes and {body['tasks']} tasks, with their descriptions, statuses and results"
    gone = ", ".join(f"{removed.get(key, 0)} {label}" for key, label in (
        ("comments", "comments"), ("events", "events"), ("artifacts", "detached artifacts"),
        ("links", "dependencies"), ("other", "watches, reminders and other records")))
    return "\n".join((f"{output.paint(head, 'heading')} project #{body['project']}{note}",
                      f"{output.paint('kept', 'ok')} {kept}",
                      f"{output.paint('threw away' if not data.get('dry_run') else 'would throw away', 'warn')} {gone}"))


def view(op, data):
    """Styled text for the commands with a purpose-built view, None for the generic rendering."""
    if op == "api":
        return None
    if isinstance(data, list) and all(is_item(r) or isinstance(r, dict) and "error" in r for r in data):
        # A computer that could not answer comes with its problem.
        return "\n".join(item(r) if is_item(r) else f"{output.paint('board', 'label')} {tint(r.get('board', ''))} "
                         f"{output.paint(r['error'], 'error')}" for r in data) if data else output.paint("Nothing to show.", "muted")
    if op == "attach" and isinstance(data, dict) and (data.get("attachment") or "attached" in data):
        return attached(data.get("attached") or [data])
    if op == "attachment" and isinstance(data, dict) and "path" in data:
        return f"{output.paint('saved', 'ok')} {output.clean(data['path'])} ({size(data['size'])}, {output.clean(data['mime'])})"
    if op in ("merge", "merge-lanes") and isinstance(data, dict) and "merged" in data:
        return merged(data)
    if op == "compact" and isinstance(data, dict) and "compacted" in data:
        return compacted(data)
    if isinstance(data, dict) and isinstance(data.get("item"), dict) and is_item(data["item"]) and "told" not in data:
        return detail(data)
    if op == "queue" and isinstance(data, dict) and "items" in data:
        rows = [r for r in data["items"] if is_item(r)] if isinstance(data["items"], list) else []
        return "\n".join(item(r) for r in rows) if rows else output.paint("Nothing to claim.", "muted")
    if op == "wait" and isinstance(data, dict) and "count" in data:
        rows = data.get("items") or []
        head = output.paint(f"{data['count']} unread", "heading" if data["count"] else "muted")
        return head + ("\n" + "\n".join(event(r) for r in rows) if rows else "") + people(data)
    if op == "team" and isinstance(data, dict) and "team" in data:
        return people(data).lstrip("\n")
    if op == "claim" and isinstance(data, dict) and isinstance(data.get("task"), dict):
        return output.paint("Claimed", "ok") + " " + item(data["task"])
    if op == "ack" and isinstance(data, dict):
        return output.paint("Acknowledged", "ok") + (f" through event #{data['cursor']}" if "cursor" in data else "")
    if is_item(data):
        extra = told(data.get("told"))
        text = item(data) + ("\n" + paragraph(data["description"]) if data.get("kind") != "comment" and data.get("description") else "")
        if data.get("kind") == "comment":
            text = comment(data)
        if data.get("time_limits"):
            text += "\n" + limits(data)
        if data.get("decision_request"):
            text += "\n" + waiting(data)
        return text + extra
    return None


def show(op, data, human, error=False):
    """Print one reply as JSON, or in the view of its command."""
    text = view(op, data) if human and not error else None
    if human and error:
        text = output.paint(f"project: error: {data['error']}", "error", stream=sys.stderr)
    output.emit(data, human=human, text=text, error=error)
