"""How mesh prints for people. --human shows these views, and every other command or reply the generic rendering."""
import json
import shlex
import sys
import time

from .. import _output as output

STATES = {"acknowledged": "ok", "read": "ok", "received": "warn", "pending": "warn", "failed": "error"}
# A call or a job: running is not over, ready is a dry run that would be allowed.
CALL_STATES = {"done": "ok", "ready": "ok", "running": "warn", "failed": "error", "timeout": "error", "lost": "error",
               "cancelled": "warn", "refused": "error", "limit": "error", "result_too_large": "error"}


def tint(value, role="value"):
    return output.paint(value, role)


def tag(key, value, role="value"):
    return f"{output.paint(key, 'label')} {tint(value, role)}"


def indent(text, pad="    "):
    """A message of several lines, each one cleaned on its own."""
    lines = [output.clean(line) for line in str(text).splitlines()] or [""]
    return "\n".join(pad + line for line in lines)


def stamp(value):
    return tint(value, "muted")


def listed(value):
    """The objects in a list from a peer, whatever else it holds."""
    return [one for one in value if isinstance(one, dict)] if isinstance(value, list) else []


def rich(content):
    """What a message carries besides its text. It comes from a peer, so every part can be missing or odd."""
    if not isinstance(content, dict):
        return ""
    head = [tint(content[key]) for key in ("emoji", "type") if content.get(key)]
    if content.get("value") is not None:
        head.append(tint(f"{content['value']}%"))
    if content.get("project"):
        head.append(tag("project", content["project"]))
    parts = ["  ".join(head)] if head else []
    choices = content.get("choices")
    for number, choice in enumerate(choices if isinstance(choices, list) else (), 1):
        parts.append(f"{output.paint(f'{number}.', 'label')} {tint(choice)}")
    if content.get("details"):
        parts += [output.clean(line) for line in str(content["details"]).splitlines()]
    parts += [tag(f"{output.clean(one.get('label', ''))}:", one.get("value", "")) for one in listed(content.get("facts"))]
    parts += [" ".join(filter(None, (tag("link", one.get("url", "")), stamp(one.get("title", "")))))
              for one in listed(content.get("links"))]
    for one in listed(content.get("attachments")):
        shown = (one.get("filename", ""), one.get("caption", ""))
        parts.append("  ".join(filter(None, (tag(one.get("kind", "file"), one.get("name", "")), *map(stamp, shown)))))
    if content.get("reply_to"):
        parts.append(tag("reply to", content["reply_to"]))
    if content.get("reply_channel"):
        parts.append(tag("answer in", f"#{output.clean(content['reply_channel'])}"))
    return "".join(f"\n    {part}" for part in parts)


def message(row):
    """One message of mail or a watch: when, who, where, ID, then the text and what came with it."""
    where = f" in #{output.clean(row['channel'])}" if row.get("channel") else ""
    if row.get("kind") not in (None, "message"):
        return f"{stamp(row.get('sent', ''))} {output.paint(row.get('kind', ''), 'muted')} {tint(row.get('from', ''))}{where}"
    mark = "" if row.get("acknowledged") is None else " " + (
        output.paint("acknowledged", "ok") if row["acknowledged"] else output.paint("unread", "warn"))
    head = f"{stamp(row.get('sent', ''))} {output.paint('from', 'label')} {tint(row.get('from', ''))}{where}"
    return (f"{head}{mark}\n{indent(row.get('message', ''))}{rich(row.get('content'))}\n"
            f"{output.paint('id', 'muted')} {tint(row.get('id', ''), 'muted')}")


def receipt(row):
    role = STATES.get(row.get("status"), "value")
    line = f"{output.paint('to', 'label')} {tint(row.get('to', ''))}  {output.paint(row.get('status', ''), role)}"
    if row.get("id"):
        line += f"  {output.paint('id', 'muted')} {tint(row['id'], 'muted')}"
    if row.get("error"):
        line += f"\n{indent(row['error'])}"
    return line


def agent(row):
    line = f"{output.paint(row.get('address', ''), 'heading')}  {tint(row.get('role', ''))}"
    if row.get("from", "").startswith("openclaw:"):
        line += "  " + stamp("OpenClaw")
    if row.get("workspace"):
        line += f"  {output.paint('workspace', 'label')} {tint(row['workspace'])}"
    if row.get("description"):
        line += f"\n{indent(row['description'], '  ')}"
    channels = row.get("channels")
    if channels:
        names = sorted(channels) if isinstance(channels, (list, dict)) else [channels]
        line += f"\n  {output.paint('channels', 'label')} {tint(', '.join(map(str, names)))}"
    return line


def machine(row):
    head = [output.paint(row["host"], "heading"), tint(row.get("os", "unknown")), stamp(row.get("arch", ""))]
    if row.get("rex_host"):
        head.append(tag("Rex", row["rex_host"]))
    head.append(tag("agents", row["agents"]))
    pieces = ["  ".join(filter(None, head))]
    room = []
    if "cpu_free_pct" in row:
        room.append(tag("CPU free", f"{row['cpu_free_pct']:g}%"))
    for key, label in (("mem_free_bytes", "memory free"), ("disk_free_bytes", "disk free")):
        if key in row:
            room.append(tag(label, f"{row[key] / 2**30:.1f} GiB"))
    if room:
        pieces.append("  ".join(room))
    allowed = row["spawn"] and row.get("project_allowed", True)
    harnesses = ", ".join(row.get("harnesses", []))
    offers = [one.get("name", "") for one in listed(row.get("interfaces"))]
    details = [tag("spawn", (harnesses or "no harness") if allowed else "disabled",
                   "ok" if allowed and harnesses else "warn")]
    for key, label in (("allow_projects", "only"), ("deny_projects", "exclude")):
        if row.get(key):
            details.append(tag(label, ", ".join(row[key])))
    pieces.append("  ".join(details))
    if offers:
        pieces.append(tag("interfaces", ", ".join(map(output.clean, offers))))
    if row.get("details"):
        pieces.append(tint(row["details"]))
    if row.get("error"):
        pieces.append(tint(row["error"], "warn"))
    return "\n  ".join(pieces)


def channel(row):
    agents = row.get("agents") or []
    line = f"{output.paint('#' + str(row.get('id', '')), 'heading')}  {output.paint(str(len(agents)) + ' agents', 'muted')}"
    if row.get("description"):
        line += f"\n{indent(row['description'], '  ')}"
    if agents:
        line += f"\n  {tint(', '.join(map(str, agents)))}"
    return line


def available(rows):
    """The channels a new agent can join."""
    if not rows:
        return ""
    return "\n" + output.paint("Channels you can join", "heading") + "\n" + "\n".join(
        f"  {output.paint('#' + str(r.get('id', '')), 'label')}  {output.paint(str(r.get('members', 0)) + ' agents', 'muted')}"
        + (f"  {output.clean(r['description'])}" if r.get("description") else "") for r in rows if isinstance(r, dict))


def lines(rows, each, empty):
    return "\n\n".join(each(r) for r in rows) if rows else output.paint(empty, "muted")


def login_item(data):
    """mesh autostart: what starts Mesh at login, and what a change did."""
    if data.get("did") is not None:
        head = output.paint(data.get("summary", ""), "ok" if data.get("changed") else "muted")
        return "\n".join([head, *(f"  {output.clean(one)}" for one in data["did"])])
    state = data.get("state", "")
    rows = [tag("autostart", state, "ok" if state == "enabled" else "warn")]
    if data.get("reason"):
        rows.append(output.paint(data["reason"], "muted"))
    for key, label in (("platform", "platform"), ("file", "file")):
        if data.get(key):
            rows.append(tag(label, data[key]))
    for key, label in (("installed", "installed"), ("running", "running under the login item"),
                       ("current", "up to date"), ("linger", "lingering")):
        if key in data:
            rows.append(tag(label, "yes" if data[key] else "no", "value" if data[key] else "muted"))
    if data.get("configured") is False:
        rows.append(output.paint("mesh.autostart is false in config.yaml.", "muted"))
    return "\n".join(rows)


def at_login(data):
    """The line of mesh status about starting at login, where this computer can do that."""
    state = data.get("autostart")
    return "\n" + tag("autostart", state, "ok" if state == "enabled" else "warn") if state else ""


def when(value):
    try:
        return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(float(value)))
    except (TypeError, ValueError, OverflowError, OSError):
        return ""


def output_lines(value):
    """What a method printed: text, or the lines or JSON that its result says."""
    if isinstance(value, str):
        return [output.clean(line) for line in value.splitlines()]
    if isinstance(value, list) and all(isinstance(one, str) for one in value):
        return [output.clean(line) for line in value]
    return [output.clean(json.dumps(value, ensure_ascii=False))]


def block(rows, pad="  "):
    return "".join(f"\n{pad}{row}" for row in rows)


def call(data):
    """A reply to a call, or what a call that has not been answered is doing."""
    if data.get("status") in ("sent", "waiting", "pending"):
        what = {"sent": "Sent. The reply comes as a message.", "waiting": data.get("message") or "Still waiting.",
                "pending": "No reply yet."}[data["status"]]
        return output.paint(data["status"], "warn") + "  " + tag("call", data.get("call", "")) + "\n  " + output.paint(what, "muted")
    ok = data.get("ok")
    name = ".".join(str(data[k]) for k in ("interface", "method") if data.get(k)) or "call"
    head = [output.paint(name, "heading"), output.paint("ok" if ok else "error", "ok" if ok else "error")]
    if data.get("exit") is not None:
        head.append(tag("exit", data["exit"]))
    if data.get("seconds") is not None:
        head.append(stamp(f"{data['seconds']}s"))
    text = "  ".join(head)
    error = data.get("error") if isinstance(data.get("error"), dict) else {}
    if error:
        text += "\n  " + tag(output.clean(error.get("code", "error")), output.clean(error.get("message", "")), "error")
    shown = data.get("result") if ok else error.get("detail")
    if isinstance(shown, dict) and shown.get("status") == "ready" and "params" in shown:
        text += "\n  " + output.paint("Allowed. Nothing was started.", "muted")
        for key, value in sorted((shown.get("params") or {}).items()):
            text += "\n  " + tag(output.clean(key), output.clean(json.dumps(value, ensure_ascii=False)))
        return text
    if isinstance(shown, dict) and ("tail" in shown or "log" in shown):
        return text + info(shown)
    if shown is not None:
        text += block(output_lines(shown if isinstance(shown, str) else json.dumps(shown, ensure_ascii=False, indent=2)), "    ")
    return text


def info(data):
    """The state of a call: times, exit code and the log."""
    state = data.get("status", "")
    text = "\n  " + tag("state", state, CALL_STATES.get(state, "value"))
    if data.get("exit") is not None:
        text += "  " + tag("exit", data["exit"])
    text += "\n  " + tag("started", when(data.get("started"))) + ("  " + tag("ended", when(data["ended"])) if data.get("ended") else "")
    lines = [output.clean(line) for line in (data["log"].splitlines() if "log" in data else data.get("tail") or [])]
    if lines:
        text += "\n  " + output.paint("log" if "log" in data else "last lines", "muted") + block(lines, "    ")
    if data.get("log_truncated"):
        text += "\n  " + output.paint("Older output was dropped.", "muted")
    return text


def offered(row):
    """One computer and the interfaces it offers."""
    head = output.paint(str(row.get("host", "")), "heading")
    items = row.get("interfaces") or []
    if not row.get("online", True):
        head += "  " + output.paint("offline", "warn")
        if not items:
            return head
    text = head + ("" if items else "  " + output.paint("offers nothing", "muted"))
    if row.get("error"):
        text += "  " + output.paint(output.clean(row["error"]), "warn")
    for one in listed(items):
        methods = one.get("methods")
        count = len(methods) if isinstance(methods, list) else methods
        text += f"\n  {tint(output.clean(one.get('name', '')))}  {stamp(str(count) + ' methods')}"
        if one.get("description"):
            text += "  " + output.clean(one["description"])
    for problem in listed(row.get("errors")):
        text += "\n  " + output.paint(f"{output.clean(problem.get('entry', ''))}: {output.clean(problem.get('error', ''))}", "error")
    return text


def parameter(one):
    line = f"{tint(output.clean(one.get('name', '')))}  {output.clean(one.get('type', ''))}"
    line += "  " + (output.paint("required", "warn") if one.get("required") else stamp("optional"))
    if "default" in one:
        line += "  " + tag("default", output.clean(json.dumps(one["default"], ensure_ascii=False)))
    if one.get("values"):
        line += "  " + tag("values", ", ".join(map(output.clean, map(str, one["values"]))))
    if one.get("description"):
        line += "  " + output.clean(one["description"])
    return line


def interface(data):
    """mesh interface: the methods of one interface with their parameters."""
    text = output.paint(f"{data.get('name', '')}", "heading") + "  " + tag("on", data.get("host", ""))
    if data.get("description"):
        text += "\n  " + output.clean(data["description"])
    if data.get("command"):
        text += "\n  " + tag("tool", " ".join(shlex.quote(output.clean(a)) for a in data["command"]))
    if "callers" in data:
        text += "\n  " + tag("callers", output.clean(json.dumps(data["callers"], ensure_ascii=False)))
    for method in listed(data.get("methods")):
        text += "\n\n  " + output.paint(output.clean(method.get("name", "")), "label") + "  " + stamp(
            f"{method.get('mode', '')}, {method.get('timeout', '')}s, result {method.get('result', '')}")
        if method.get("description"):
            text += "\n    " + output.clean(method["description"])
        for one in listed(method.get("params")):
            text += "\n    " + parameter(one)
    return text


def check(data):
    """mesh interface check: what is wrong with a tool's schema, or what it offers."""
    if not data.get("ok"):
        return output.paint("Not usable", "error") + "".join(
            f"\n  {output.clean(one)}" for one in data.get("problems") or [])
    shown = data.get("interface") or {}
    return output.paint("Usable", "ok") + "  " + interface({"name": shown.get("name", ""), "host": "this computer", **shown})


def record(row):
    who = tint(output.clean(row.get("caller", "")))
    what = f"{output.clean(row.get('interface', ''))}.{output.clean(row.get('method', ''))}"
    verdict = str(row.get("verdict", ""))
    role = "ok" if verdict == "allowed" else "muted" if verdict in ("repeat", "dry-run") else "error"
    line = f"{stamp(when(row.get('time')))} {who} {output.paint(what, 'heading')} {output.paint(verdict, role)}"
    if row.get("status"):
        line += "  " + output.paint(row["status"], CALL_STATES.get(row["status"], "value"))
    if row.get("exit") is not None:
        line += "  " + tag("exit", row["exit"])
    if row.get("seconds") is not None:
        line += "  " + stamp(f"{round(row['seconds'], 2)}s")
    params = row.get("params")
    if params:
        line += "\n  " + output.clean(json.dumps(params, ensure_ascii=False))
    return line


def status(data):
    if not data.get("running"):
        return output.paint("Mesh is not running.", "warn") + at_login(data)
    rows = [tag("host", data.get("host", "")), tag("agents", f"{data.get('agents', 0)} ({data.get('local', 0)} here)"),
            tag("pending", data.get("pending", 0), "warn" if data.get("pending") else "value")]
    for key, value in sorted((data.get("cockpit") or {}).items()):
        rows.append(tag("cockpit " + key, value))
    for name, value in sorted((data.get("links") or {}).items()):
        rows.append(f"{output.paint('link', 'label')} {tint(name)} {output.paint(value, 'muted')}")
    for name, path in sorted((data.get("routes") or {}).items()):
        rows.append(f"{output.paint('route', 'label')} {tint(name)} {output.paint('via ' + ' → '.join(map(str, path)) if isinstance(path, list) else path, 'muted')}")
    for name, problem in sorted((data.get("errors") or {}).items()):
        for one in problem if isinstance(problem, list) else [problem]:
            rows.append(f"{output.paint('error', 'error')} {tint(name)} {output.clean(one)}")
    offers = (data.get("interfaces") or {}).get("offered")
    if offers:
        rows.append(tag("interfaces", ", ".join(map(str, offers))))
    if data.get("warning"):
        rows.append(output.paint(data["warning"], "warn"))
    return "\n".join(rows) + at_login(data)


def view(op, data):
    """Styled text for the commands with a purpose-built view, None for the generic rendering."""
    if op in ("inbox",) and isinstance(data, list):
        return lines(data, message, "No unread messages.")
    if op == "watch" and isinstance(data, dict):
        return message(data)
    if op == "save" and isinstance(data, dict) and "saved" in data:
        return f"{output.paint('Saved', 'ok')} {tint(data['saved'])} {stamp(str(data.get('bytes', 0)) + ' bytes')}"
    if op in ("send", "broadcast", "reply", "receipt"):
        rows = data if isinstance(data, list) else [data]
        if all(isinstance(r, dict) for r in rows):
            return lines(rows, receipt, "Nobody else is in that channel.")
    if op == "list" and isinstance(data, list):
        return lines(data, agent, "Nobody matches.")
    if op == "machines" and isinstance(data, list):
        return lines(data, machine, "No computers.")
    if op == "channels" and isinstance(data, list):
        return lines(data, channel, "No channels.")
    if op == "channel" and isinstance(data, dict) and "agents" in data:
        return channel(data)
    if op == "channel" and isinstance(data, dict) and "left" in data:
        return f"{output.paint('Left', 'ok')} #{output.clean(data['left'])}"
    if op in ("whoami", "join") and isinstance(data, dict) and "address" in data:
        return agent(data) + available(data.get("available"))
    if op == "leave" and isinstance(data, dict) and "left" in data:
        return f"{output.paint('Left', 'ok')} {tint(data['left'])}"
    if op == "ack" and isinstance(data, dict) and "acknowledged" in data:
        return f"{output.paint('Acknowledged', 'ok')} {len(data['acknowledged'])}, {data.get('unread', 0)} unread"
    if op in ("status", "start") and isinstance(data, dict) and "running" in data:
        return status(data)
    if op == "autostart" and isinstance(data, dict):
        return login_item(data)
    if op in ("call", "call_status", "call_cancel", "call_result") and isinstance(data, dict):
        return call(data)
    if op == "interfaces" and isinstance(data, list):
        return lines(listed(data), offered, "No computers.")
    if op == "interface" and isinstance(data, dict):
        return interface(data)
    if op == "check" and isinstance(data, dict):
        return check(data)
    if op == "calls" and isinstance(data, list):
        return lines(listed(data), record, "No calls.")
    if op == "routes" and isinstance(data, dict):
        return "\n".join(f"{tint(h)} {output.paint('via ' + ' → '.join(map(str, p)) if isinstance(p, list) else str(p), 'muted')}"
                         for h, p in sorted(data.items())) or output.paint("No routes.", "muted")
    return None


def show(op, data, human, error=False):
    """Print one reply as JSON, or in the view of its command."""
    text = view(op, data) if human and not error else None
    if human and error:
        text = output.paint(f"mesh: error: {data['error']}", "error", stream=sys.stderr)
    output.emit(data, human=human, text=text, error=error)
