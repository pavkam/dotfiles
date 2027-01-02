"""What a message can carry besides its text: a type, choices, details, facts, links, charts and files.

read() makes it from the options of the command, and validate() checks it again in the daemon.
"""
import base64
import binascii
import contextlib
import hashlib
import ipaddress
import json
import os
import re
import sys
from pathlib import Path

from . import MeshError, name, text

TYPES = {
    "question": "you need an answer; the choices are optional",
    "attention": "you are stuck until the recipient does something",
    "failed": "something the recipient counts on failed",
    "success": "something the recipient waits for is done",
    "info": "worth knowing, nothing to do",
    "progress": "long work is --value percent done",
    "working": "long work goes on, without a percentage",
    "meeting": "a meeting starts in a minute",
    "person": "somebody is waiting for the user",
}
# These only light the user's lamp, so they have no page for anything else.
SIGNALS = {"progress", "working", "meeting", "person"}
KEYS = {"type", "emoji", "project", "choices", "details", "facts", "links", "attachments", "value", "reply_channel"}
# The two kinds of message that carry an interface call and its reply. They have no other content.
CALL_KEYS = {"call", "reply"}
CALL_ID = re.compile(r"[0-9a-f]{32}")
CALL_REQUIRED = {"call": ("action", "id", "caller", "interface", "method"), "status": ("action", "id", "caller", "target"),
                 "cancel": ("action", "id", "caller", "target")}
CALL_OPTIONAL = {"call": ("params", "dry_run"), "status": ("logs",), "cancel": ()}
NAME = re.compile(r"[a-z0-9][a-z0-9_-]{0,31}")
ADDRESS = re.compile(r"[^@\s]{1,80}@[^@\s]{1,63}")
PARAMS = 64 * 2**10
REPLY = 256 * 2**10
DEPTH = 6
DETAILS, FACTS, LINKS, FILES, CHARTS = 50_000, 12, 6, 8, 4
FILES_SIZE = 8 * 2**20      # all files together, before base64
TEXT_SIZE = 512 * 2**10     # everything else together, as JSON

CODE = (r"(?ms)(?P<code>^ {0,3}(?P<fence>`{3,}|~{3,}).*?(?:^ {0,3}(?P=fence)[`~]*[ \t]*$|\Z)"
        r"|(?<!`)(?P<tick>`+)(?!`).*?(?<!`)(?P=tick)(?!`))")
PLACE = r"!(?=\[[^\]]*\]\(<?(?P<kind>file|chart):(?P<name>[^)>\s]+))"


def plain(value):
    """Build output comes with colors and other control characters, which have no place in a message."""
    value = re.sub("\x1b(?:\\[[0-?]*[ -/]*[@-~]|\\][^\x07\x1b]*(?:\x07|\x1b\\\\)?)", "", value)
    value = re.sub("[\x00-\x08\x0b-\x1f\x7f-\x9f]", "", value)
    return value.encode("utf-8", "replace").decode()


def fields(value, label, required, optional=()):
    """An object with these keys and no others."""
    if not isinstance(value, dict) or not set(required) <= set(value) <= {*required, *optional}:
        raise MeshError(f"Invalid {label}.")
    return value


def rows(value, label, most):
    if not isinstance(value, list) or len(value) > most:
        raise MeshError(f"Give up to {most} {label}.")
    return value


def emoji(value):
    shown = re.sub("[\ufe0f\U0001f3fb-\U0001f3ff\U000e0020-\U000e007f]", "", value) if isinstance(value, str) else ""
    if (isinstance(value, str) and len(shown) <= 16 and len(value) <= 32 and (
            re.fullmatch("[0-9#*]\u20e3", shown) or re.fullmatch("[\U0001f1e6-\U0001f1ff]{2}", shown)
            or all(p == "ℹ" or len(p) == 1 and p.isprintable() and not p.isascii() and not p.isalnum() and not p.isspace()
                   for p in shown.split("\u200d")))):
        return value
    raise MeshError("Use exactly one emoji, such as 🚀.")


def choices(value):
    found = [text(choice, "a choice", 100) for choice in rows(value, "choices", 6)]
    if len(found) < 2 or len({choice.strip() for choice in found}) < len(found):
        raise MeshError("Offer 2 to 6 different choices.")
    return found


def details(value):
    if not isinstance(value, str) or not value.strip() or len(value) > DETAILS or plain(value) != value:
        raise MeshError(f"Use 1 to {DETAILS} characters of plain Markdown for the details, and attach a longer text as a file.")
    return value


def fact(value):
    fields(value, "fact", ("label", "value"))
    return {"label": text(value["label"], "the label of a fact", 64), "value": text(value["value"], "the value of a fact", 500)}


def link(value):
    fields(value, "link", ("url",), ("title",))
    url = value["url"]
    parts = isinstance(url, str) and len(url) <= 2000 and re.fullmatch(
        r"https://([A-Za-z0-9_.-]+)(?::([0-9]{1,5}))?(?:[/?#][!-~]*)?", url)
    with contextlib.suppress(ValueError):
        if parts and int(parts[2] or 0) < 65536:
            if not re.search(r"(^|\.)[A-Za-z][A-Za-z0-9_-]*$", parts[1]):
                ipaddress.IPv4Address(parts[1])
            return {"url": url, **({"title": text(value["title"], "the title of a link", 100)} if "title" in value else {})}
    raise MeshError("Use an https address in plain ASCII, without a user name, for a link.")


def attachment(value):
    """One chart or file, and how many bytes the file has."""
    kind = value.get("kind") if isinstance(value, dict) else None
    if kind == "chart":
        fields(value, "chart", ("kind", "name", "chart"), ("caption",))
    elif kind == "file":
        fields(value, "file", ("kind", "name", "filename", "data"), ("caption", "sha256"))
    else:
        raise MeshError("An attachment is a file or a chart.")
    if not isinstance(value["name"], str) or not re.fullmatch("[a-z0-9][a-z0-9-]{0,31}", value["name"]):
        raise MeshError("Name an attachment with up to 32 lowercase letters, digits and -.")
    found = {"kind": kind, "name": value["name"]}
    if "caption" in value:
        found["caption"] = text(value["caption"], "a caption", 200)
    if kind == "chart":
        chart = fields(value["chart"], "chart", ("type", "props"))
        if not isinstance(chart["props"], dict):
            raise MeshError("The props of a chart are an object.")
        return {**found, "chart": {"type": text(chart["type"], "the type of a chart", 32), "props": chart["props"]}}, 0
    filename = text(value["filename"], "a file name", 200)
    if any(c in filename for c in '/\\"') or filename in (".", ".."):
        raise MeshError("A file name has no folder.")
    data = value["data"]
    if not isinstance(data, str) or len(data) > (FILES_SIZE + 2) // 3 * 4:
        raise too_large()
    try:
        raw = base64.b64decode(data, validate=True)
    except (binascii.Error, ValueError):
        raise MeshError(f"The data of {filename} is not base64.") from None
    if not raw:
        raise MeshError(f"{filename} is empty.")
    digest = hashlib.sha256(raw).hexdigest()
    if value.get("sha256", digest) != digest:
        raise MeshError(f"{filename} changed on its way.")
    return {**found, "filename": filename, "sha256": digest, "data": data}, len(raw)


def too_large():
    return MeshError(f"Files can have {FILES_SIZE // 2**20} MiB together.")


def attachments(value):
    pairs = [attachment(one) for one in rows(value, "files and charts", FILES + CHARTS)]
    found = [one for one, _ in pairs]
    charts = sum(one["kind"] == "chart" for one in found)
    if charts > CHARTS or len(found) - charts > FILES:
        raise MeshError(f"Attach up to {CHARTS} charts and {FILES} files.")
    if sum(size for _, size in pairs) > FILES_SIZE:
        raise too_large()
    if len({one["name"] for one in found}) < len(found):
        raise MeshError("Give each attachment a name of its own.")
    return found


def check_places(markdown, attached):
    """A name in the details that nothing has is a mistake the sender can still fix."""
    have = {(one["kind"], one["name"]) for one in attached}
    for found in re.finditer(f"{CODE}|{PLACE}", markdown):
        if not found["code"] and (found["kind"], found["name"]) not in have:
            raise MeshError(f"The details show {found['kind']}:{found['name']}, which is not attached. Attached: "
                            + (", ".join(sorted(map(":".join, have))) or "nothing") + ".")


def value(percent):
    if type(percent) is not int or not 1 <= percent <= 100:
        raise MeshError("Use a whole number from 1 to 100 for the value.")
    return percent


def kind(given):
    if not isinstance(given, str) or given not in TYPES:
        raise MeshError(f"Choose a type: {', '.join(TYPES)}.")
    return given


CHECKS = {
    "type": kind, "emoji": emoji, "project": lambda given: text(given, "the project", 100), "choices": choices,
    "details": details, "facts": lambda given: [fact(one) for one in rows(given, "facts", FACTS)],
    "links": lambda given: [link(one) for one in rows(given, "links", LINKS)], "attachments": attachments,
    "value": value, "reply_channel": lambda given: name(given, "channel"),
}


def json_value(value, depth=DEPTH):
    """A JSON value of bounded depth, with finite numbers and text keys."""
    if value is None or isinstance(value, (str, bool, int)):
        return True
    if isinstance(value, float):
        return value == value and abs(value) != float("inf")
    if depth <= 0:
        return False
    if isinstance(value, list):
        return all(json_value(one, depth - 1) for one in value)
    return isinstance(value, dict) and all(isinstance(k, str) and json_value(v, depth - 1) for k, v in value.items())


def sized(value, most, label):
    try:
        if not json_value(value) or len(json.dumps(value, ensure_ascii=False, allow_nan=False).encode()) > most:
            raise MeshError(f"{label} must be JSON of up to {most // 2**10} KiB.")
    except (ValueError, TypeError, RecursionError):
        raise MeshError(f"{label} must be JSON.") from None
    return value


def caller_of(value):
    """Who a call is for: an agent's address, or the user."""
    if value == {"human": True}:
        return value
    if isinstance(value, dict) and set(value) == {"address"} and isinstance(value["address"], str) \
            and ADDRESS.fullmatch(value["address"]):
        return value
    raise MeshError("Invalid caller of a call.")


def call_request(value):
    """One request to a computer's interfaces: a call, or a question about a call of the same caller."""
    if not isinstance(value, dict) or value.get("action") not in CALL_REQUIRED:
        raise MeshError("Invalid call request.")
    action = value["action"]
    found = {"action": action}
    fields(value, "call request", CALL_REQUIRED[action], CALL_OPTIONAL[action])
    for key in ("id", "target"):
        if key in value:
            if not isinstance(value[key], str) or not CALL_ID.fullmatch(value[key]):
                raise MeshError("A call ID is 32 lowercase hexadecimal digits.")
            found[key] = value[key]
    found["caller"] = caller_of(value.get("caller"))
    if action == "call":
        for key in ("interface", "method"):
            if not isinstance(value.get(key), str) or not NAME.fullmatch(value[key]):
                raise MeshError(f"Invalid {key} name.")
            found[key] = value[key]
        params = {} if value.get("params") is None else value["params"]
        if not isinstance(params, dict):
            raise MeshError("The parameters are an object.")
        found["params"] = sized(params, PARAMS, "The parameters")
        if "dry_run" in value:
            if not isinstance(value["dry_run"], bool):
                raise MeshError("dry_run is true or false.")
            found["dry_run"] = value["dry_run"]
    elif action == "status":
        if "logs" in value:
            if not isinstance(value["logs"], bool):
                raise MeshError("logs is true or false.")
            found["logs"] = value["logs"]
    return found


def call_reply(value):
    """The answer to a call, as Mesh packages it: ok, and a result or an error."""
    fields(value, "reply", ("call", "ok"), ("interface", "method", "result", "error", "exit", "seconds"))
    if not isinstance(value["call"], str) or not CALL_ID.fullmatch(value["call"]) or not isinstance(value["ok"], bool):
        raise MeshError("Invalid reply.")
    found = {"call": value["call"], "ok": value["ok"]}
    for key in ("interface", "method"):
        if key in value:
            found[key] = text(value[key], key, 64, empty=True)
    if value["ok"]:
        if "error" in value:
            raise MeshError("Invalid reply.")
    else:
        error = fields(value.get("error"), "error", ("code", "message"), ("detail",))
        found["error"] = {"code": text(error["code"], "the code of an error", 64),
                          "message": text(error["message"], "the message of an error", 2000, empty=True)}
        if "detail" in error:
            found["error"]["detail"] = error["detail"]
    if "result" in value:
        found["result"] = value["result"]
    if "exit" in value:
        if isinstance(value["exit"], bool) or not isinstance(value["exit"], int):
            raise MeshError("Invalid exit code.")
        found["exit"] = value["exit"]
    if "seconds" in value:
        if isinstance(value["seconds"], bool) or not isinstance(value["seconds"], (int, float)) or not 0 <= value["seconds"] < 1e9:
            raise MeshError("Invalid duration.")
        found["seconds"] = value["seconds"]
    return sized(found, REPLY, "A reply")


def validate(obj):
    """The content as a new dict with only known keys, without empty ones. Raises MeshError for anything else."""
    if isinstance(obj, dict) and set(obj) & CALL_KEYS:
        # A call or a reply is the whole content: there is no text, no file and no choice beside it.
        if len(obj) != 1:
            raise MeshError("A call or a reply carries nothing else.")
        return {"call": call_request(obj["call"])} if "call" in obj else {"reply": call_reply(obj["reply"])}
    if not isinstance(obj, dict) or not set(obj) <= KEYS:
        raise MeshError("Unknown message content.")
    found = {key: CHECKS[key](given) for key, given in obj.items() if given not in (None, [], "")}
    what = found.get("type")
    if "choices" in found and what != "question":
        raise MeshError("Only a question has choices.")
    if (what == "progress") != ("value" in found):
        raise MeshError("A value goes with the type progress, which needs it.")
    if what in SIGNALS and set(found) & {"details", "facts", "links", "attachments"}:
        raise MeshError(f"The type {what} only lights the lamp, so it takes no details, facts, links, files or charts.")
    check_places(found.get("details", ""), found.get("attachments", ()))
    rest = {**found, "attachments": [{k: v for k, v in one.items() if k != "data"} for one in found.get("attachments", ())]}
    try:
        size = len(json.dumps(rest, ensure_ascii=False, allow_nan=False).encode())
    except (ValueError, TypeError, RecursionError):
        raise MeshError("A chart has to be plain JSON.") from None
    if size > TEXT_SIZE:
        raise MeshError(f"The text and charts can have {TEXT_SIZE // 2**10} KiB together.")
    return found


# --- the options of the command -----------------------------------------------

def read_details(path):
    try:
        raw = sys.stdin.buffer.read() if path == "-" else Path(path).expanduser().read_bytes()
        return details(plain(raw.decode("utf-8-sig")).strip("\n"))
    except OSError as error:
        raise MeshError(f"--details: {error.strerror}: {path}") from None
    except UnicodeDecodeError:
        raise MeshError("--details must be UTF-8 text.") from None


def read_attachment(option, given, names, room):
    """One --file or --chart. A file is read now, since it may change or go before the message is read."""
    named = re.fullmatch("([a-z0-9][a-z0-9-]{0,31})=(.+)", given[0])
    label, path = (named[1], Path(named[2])) if named and not Path(given[0]).exists() else (None, Path(given[0]))
    with contextlib.suppress(RuntimeError):
        path = path.expanduser()
    if not path.is_file():
        raise MeshError(f"--{option}: no such file: {path}")
    if not label:
        base = re.sub("[^a-z0-9]+", "-", path.stem.lower()).strip("-")[:28].strip("-") or option
        label = next(n for n in (base, *(f"{base}-{i}" for i in range(2, 99))) if n not in names)
    found = {"kind": option, "name": label, **({"caption": given[1].strip()} if len(given) > 1 else {})}
    try:
        with open(path, "rb") as opened:
            raw = opened.read((TEXT_SIZE if option == "chart" else room) + 1)
    except OSError as error:
        raise MeshError(f"--{option}: {error.strerror}: {path}") from None
    if option == "file":
        if len(raw) > room:
            raise too_large()
        shown = "".join(c for c in " ".join(path.name.split()) if c.isprintable())[-200:].strip()
        return {**found, "filename": shown or "file", "data": base64.b64encode(raw).decode()}, len(raw)
    if len(raw) > TEXT_SIZE:
        raise MeshError(f"--chart: {path.name} is larger than {TEXT_SIZE // 2**10} KiB.")
    try:
        chart = json.loads(raw)
    except (ValueError, RecursionError):
        raise MeshError(f"--chart: {path.name} is not valid JSON.") from None
    if not isinstance(chart, dict) or set(chart) != {"type", "props"}:
        raise MeshError(f'--chart: {path.name} must be {{"type": "BarChart", "props": {{...}}}}.')
    return {**found, "chart": chart}, 0


def read(options):
    """The content that these options of send or broadcast ask for, or None without any."""
    found = {key: options[key] for key in ("type", "emoji", "project", "value", "reply_channel") if options.get(key) is not None}
    if options.get("choice"):
        found["choices"] = options["choice"]
        # Only a question has choices, so the type goes without saying.
        found.setdefault("type", "question")
    if options.get("details") is not None:
        found["details"] = read_details(options["details"])
    if options.get("fact"):
        pairs = [[part.strip() for part in one.partition("=")] for one in options["fact"]]
        if not all(label and given for label, _, given in pairs):
            raise MeshError("Write each fact as LABEL=VALUE.")
        found["facts"] = [{"label": label, "value": given} for label, _, given in pairs]
    if options.get("link"):
        if any(len(one) > 2 for one in options["link"]):
            raise MeshError("--link takes a URL and a title. Quote a title with spaces.")
        found["links"] = [{"url": url, **({"title": title[0].strip()} if title else {})} for url, *title in options["link"]]
    attached, room = [], FILES_SIZE
    for option, *given in options.get("attach") or ():
        if len(given) > 2:
            raise MeshError(f"--{option} takes [NAME=]PATH and a caption. Quote a caption with spaces.")
        one, size = read_attachment(option, given, {other["name"] for other in attached}, room)
        room -= size
        attached.append(one)
    if attached:
        found["attachments"] = attached
    return validate(found) if found else None


def destination(path):
    """Where to save a file: a new file in a folder that exists."""
    path = Path(path).expanduser()
    if os.path.lexists(path):
        raise MeshError(f"{path} {'is a folder. Add a file name' if path.is_dir() else 'already exists. Choose another name'}.")
    if not path.parent.is_dir():
        raise MeshError(f"There is no folder {path.parent}.")
    return path


def save(data, path):
    """Write what the daemon returned for one attachment. Never over another file."""
    try:
        raw = base64.b64decode(data["data"], validate=True)
    except (KeyError, TypeError, ValueError):
        raise MeshError("Mesh returned no usable file.") from None
    try:
        opened = open(path, "xb")
    except FileExistsError:
        raise MeshError(f"{path} already exists. Choose another name.") from None
    try:
        with opened:
            opened.write(raw)
    except OSError:
        path.unlink(missing_ok=True)
        raise
    return {"saved": str(path.absolute()), "bytes": len(raw)}
