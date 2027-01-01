"""How mesh prints for people. --human shows these views, and every other command or reply the generic rendering."""
import sys

from .. import _output as output

STATES = {"acknowledged": "ok", "read": "ok", "received": "warn", "pending": "warn", "failed": "error"}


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
    details = [tag("spawn", (harnesses or "no harness") if allowed else "disabled",
                   "ok" if allowed and harnesses else "warn")]
    for key, label in (("allow_projects", "only"), ("deny_projects", "exclude")):
        if row.get(key):
            details.append(tag(label, ", ".join(row[key])))
    pieces.append("  ".join(details))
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


def status(data):
    if not data.get("running"):
        return output.paint("Mesh is not running.", "warn")
    rows = [tag("host", data.get("host", "")), tag("agents", f"{data.get('agents', 0)} ({data.get('local', 0)} here)"),
            tag("pending", data.get("pending", 0), "warn" if data.get("pending") else "value")]
    for key, value in sorted((data.get("cockpit") or {}).items()):
        rows.append(tag("cockpit " + key, value))
    for name, value in sorted((data.get("links") or {}).items()):
        rows.append(f"{output.paint('link', 'label')} {tint(name)} {output.paint(value, 'muted')}")
    for name, path in sorted((data.get("routes") or {}).items()):
        rows.append(f"{output.paint('route', 'label')} {tint(name)} {output.paint('via ' + ' → '.join(map(str, path)) if isinstance(path, list) else path, 'muted')}")
    for name, problem in sorted((data.get("errors") or {}).items()):
        rows.append(f"{output.paint('error', 'error')} {tint(name)} {output.clean(problem)}")
    if data.get("warning"):
        rows.append(output.paint(data["warning"], "warn"))
    return "\n".join(rows)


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
