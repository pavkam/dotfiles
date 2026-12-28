"""How project prints for people. --human shows these views, and every other reply the generic rendering."""
import sys

from .. import _output as output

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
    if row.get("board"):
        tail.append("on " + row["board"])
    if row.get("priority"):
        tail.append(f"priority {row['priority']}")
    if row.get("total"):
        tail.append(f"{row.get('completed', 0)}/{row['total']} done")
    if row.get("version") is not None:
        tail.append(f"v{row['version']}")
    line = " ".join(p for p in parts if p)
    return line + (f"  {output.paint(', '.join(map(str, tail)), 'muted')}" if tail else "") + extra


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
    for member in team.get("members") or []:
        rows.append(f"{output.paint('member ' + str(member.get('member', '')), 'label')} {tint(member.get('pane_name', ''))} "
                    f"{member.get('role', '')} {output.paint(member.get('address', ''), 'muted')}")
    if reply.get("coordinator"):
        rows.append(f"{output.paint('coordinator', 'label')} {tint(reply['coordinator'].get('pane_name', ''))}")
    text = "\n" + "\n".join(rows) if rows else ""
    for title, key, each in (("Waiting for the user", "decisions", decision), ("Questions", "questions", question),
                             ("Active", "active", work), ("Lead queue", "lead_queue", item), ("Next", "next", step)):
        text += section(title, team.get(key), each)
    return text


def detail(reply):
    head = item(reply["item"])
    body = paragraph(reply["item"]["description"]) if reply["item"].get("description") else ""
    out = [head] + ([body] if body else [])
    if reply["item"].get("decision_request"):
        out.append(f"{output.paint('Waiting for the user', 'warn')}\n{paragraph(reply['item']['decision_request'])}")
    lines = ((("lanes", "Lanes"), item), (("tasks", "Tasks"), item), (("needs", "Needs"), item))
    for (key, title), each in lines:
        out.append(section(title, reply.get(key), each))
    out.append(section("Paths", [f"{p.get('repo', '')}:{p.get('path', '')}" if isinstance(p, dict) else p
                                 for p in reply.get("paths") or []], tint))
    out.append(section("Conflicts", reply.get("conflicts"), lambda c: item(c) if is_item(c) else tint(str(c))))
    out.append(section("Artifacts", reply.get("artifacts"), lambda a: f"{output.paint(a.get('kind', ''), 'label')} {tint(a.get('location', ''))}"
                       + (f"  {output.clean(a['description'])}" if a.get("description") else "")))
    out.append(people(reply))
    out.append(section("Comments", reply.get("comments"), comment))
    return "\n".join(p for p in out if p)


def view(op, data):
    """Styled text for the commands with a purpose-built view, None for the generic rendering."""
    if op == "api":
        return None
    if isinstance(data, list) and all(is_item(r) or isinstance(r, dict) and "error" in r for r in data):
        # A computer that could not answer comes with its problem.
        return "\n".join(item(r) if is_item(r) else f"{output.paint('board', 'label')} {tint(r.get('board', ''))} "
                         f"{output.paint(r['error'], 'error')}" for r in data) if data else output.paint("Nothing to show.", "muted")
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
        if data.get("decision_request"):
            text += f"\n{output.paint('Waiting for the user', 'warn')}\n{paragraph(data['decision_request'])}"
        return text + extra
    return None


def show(op, data, human, error=False):
    """Print one reply as JSON, or in the view of its command."""
    text = view(op, data) if human and not error else None
    if human and error:
        text = output.paint(f"project: error: {data['error']}", "error", stream=sys.stderr)
    output.emit(data, human=human, text=text, error=error)
