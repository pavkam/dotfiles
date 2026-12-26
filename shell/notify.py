#!/usr/bin/env python3
"""Tell the user something, or ask them, through Cockpit.

  notify --type question --sender checkout-release --emoji 🚀 --message "Deploy now?" --choice Yes --choice No
  notify --type progress --sender build --emoji 🔨 --value 60
  notify --type failed --sender build --emoji 🔨 --message "Tests fail on main" --link https://ci.example/1
  notify --wait ID [--timeout SECONDS]
  notify --get ID
  notify --clear --id ID

Sending prints the request ID and returns at once. Delivery goes on in the
background and tries again while the server can't be reached.
"""
import argparse
import contextlib
import fcntl
import hashlib
import http.client
import ipaddress
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
import uuid
from pathlib import Path

TYPES = {
    "question": "you need an answer; the choices are optional",
    "attention": "you are stuck until the user does something",
    "failed": "something the user counts on failed",
    "success": "something the user waits for is done",
    "info": "worth knowing, nothing to do",
    "progress": "long work is --value percent done",
    "working": "long work goes on, without a percentage",
    "meeting": "a meeting starts in a minute",
    "person": "somebody is waiting for the user",
}
NEEDS_MESSAGE = {"question", "attention", "failed", "success", "info"}
# These only matter now, so a newer one replaces them and they are not worth delivering late.
MOMENTARY = {"progress", "working", "meeting", "person"}
PHONE_RESULTS = {"accepted", "muted", "disabled", "no_devices", "unavailable", "partial_or_failed", "unknown"}
MOMENTARY_LIFE = 60
LIFE = 30 * 24 * 3600

HOOK_DELAY = 30             # an agent that waits for less than this needs no signal

CONNECT_TIMEOUT = 5
ANSWER_TIMEOUT = 10
ALERT_TIMEOUT = 60          # Cockpit answers once Apple has
FIRST_RETRY, LAST_RETRY = 2, 60
WAIT_CHUNK = 240
STILL_WAITING = 3
REFUSED = 2

STATE = Path(os.environ.get("XDG_STATE_HOME") or "~/.local/state").expanduser() / "notify"
OUTBOX, WAITING, REFUSALS = STATE / "outbox", STATE / "waiting", STATE / "refused"
PROBLEM = STATE / "problem"
CLEAR_FAILURES = STATE / "clear-failures"


# --- the server --------------------------------------------------------------

def server():
    """Where Cockpit listens. NOTIFY_SERVER names its machine, or is "local" on that machine itself."""
    name = os.environ.get("NOTIFY_SERVER")
    if shutil.which("zsh"):
        # A new shell has the current setting. A long session keeps the one it started with, and apps
        # started outside a shell have none.
        with contextlib.suppress(OSError, subprocess.SubprocessError):
            name = subprocess.run(["zsh", "-c", 'printf %s "$NOTIFY_SERVER"'], text=True, timeout=10,
                                  stdin=subprocess.DEVNULL, capture_output=True).stdout.strip()
    if not name:
        return None
    if name == "local":
        return "127.0.0.1:18791"
    # Tailscale publishes Cockpit's own port to the user's devices.
    return name if ":" in name else f"{name}:8790"


def valid_id(value):
    try:
        return isinstance(value, str) and str(uuid.UUID(value)) == value
    except ValueError:
        return False


def confirmed(method, path, body, data):
    """Only dequeue a write when the receipt belongs to this request."""
    if method == "GET" and not path:
        return isinstance(data, list)
    if not isinstance(data, dict):
        return False
    if method == "GET":
        if path == "/status":
            return data.get("service") == "running" and isinstance(data.get("problems"), dict)
        return data.get("id") == path[1:].split("?")[0] and data.get("state") in (
            "sent", "open", "cleared", "replaced", "answered", "expired")
    if method == "PUT":
        return (data.get("requestId") == path[1:] and data.get("state") == body["state"]
                and type(data.get("stateAt")) is int and data["stateAt"] >= 0)
    if path == "/clear":
        return isinstance(data.get("cleared"), list) and all(map(valid_id, data["cleared"]))
    if data.get("requestId") != body["requestId"] or not isinstance(data.get("duplicate"), bool):
        return False
    if body["source"]["type"] in MOMENTARY:
        return "id" in data and data["id"] is None and data.get("push") == "not_sent"
    return valid_id(data.get("id")) and isinstance(data.get("push"), str) and data["push"] in PHONE_RESULTS


def ask_server(method, path="", body=None, wait=0):
    """Make one request: how it went (0, 1 = try again, or REFUSED), what it says, and what is wrong."""
    address = server()
    if address is None:
        return 1, None, "NOTIFY_SERVER is not set. Add it to ~/.zshenv.local."
    status = code = None
    try:
        with contextlib.closing(http.client.HTTPConnection(address, timeout=CONNECT_TIMEOUT)) as connection:
            connection.connect()
            connection.sock.settimeout(ALERT_TIMEOUT if method == "POST" else ANSWER_TIMEOUT + wait)
            payload = json.dumps(body, ensure_ascii=False).encode() if body is not None else None
            connection.request(method, f"/internal/notifications{path}", payload,
                               {"Content-Type": "application/json"})
            reply = connection.getresponse()
            status = reply.status
            answer = json.load(reply)
        if 200 <= status < 300:
            if confirmed(method, path, body, answer["data"]):
                return 0, answer["data"], ""
            return 1, None, "no matching receipt from Cockpit"
        error = answer["error"]
        if not isinstance(error, dict) or not isinstance(error.get("code"), str) or not error["code"].strip():
            raise ValueError()
        code = error["code"]
        reason = plain(str(error.get("message") or code))[:300]
    except (OSError, ValueError, KeyError, TypeError, http.client.HTTPException) as error:
        reason = f"the server answered {status}" if status else f"no answer from the server ({type(error).__name__})"
    # Only Cockpit itself can refuse for good, and not when just the setup is wrong (403). While it
    # restarts or is updated, others answer for it.
    final = code not in (None, "route_not_found") and 400 <= status < 500 and status not in (403, 408, 425, 429)
    return (REFUSED, code, reason) if final else (1, None, reason)


# --- the outbox --------------------------------------------------------------

def save(path, value):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fresh = path.with_name(f".{path.name}.{os.getpid()}")
    fresh.write_text(json.dumps(value))
    fresh.replace(path)


def load(path):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return None


def pending():
    """Everything still to be delivered, oldest first."""
    found = ((path, load(path)) for path in sorted(OUTBOX.glob("*.json")))
    return [(path, item) for path, item in found if item]


def queue(method, path, body, *, kind=None, ident=None, sender=None, delay=0, withdrawn=False):
    now = time.time()
    save(OUTBOX / f"{time.time_ns():020d}-{uuid.uuid4().hex[:8]}.json",
         {"method": method, "path": path, "body": body, "type": kind, "id": ident, "sender": sender,
          "after": now + delay, "withdrawn": withdrawn, "until": now + (MOMENTARY_LIFE if kind in MOMENTARY else LIFE)})
    start_delivery()


def clear(ident, withdrawn=False):
    queue("PUT", f"/{ident}", {"state": "cleared"}, withdrawn=withdrawn)


def withdraw(matches, *, replacing=False):
    """Take back what is over before it was delivered, so it can't ring the phone late."""
    removed = set()
    for path, item in pending():
        if item["type"] and matches(item):
            path.unlink(missing_ok=True)
            removed.add(item["id"])
            # A timed-out attention may have arrived even if the replacement never does.
            if replacing and item["type"] == "attention" and item["after"] < time.time() + 5:
                clear(item["id"], withdrawn=True)
    return removed


def start_delivery():
    subprocess.Popen([sys.executable, os.path.abspath(__file__), "--deliver"], cwd="/", start_new_session=True,
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def record_result(item, error):
    """Keep failed clears separate from delivery of the original notice."""
    if item["type"]:
        if error:
            save(REFUSALS / f"{item['id']}.json", {"sender": item["sender"], "reason": error})
        return
    target = ({"id": item["path"][1:]} if item["method"] == "PUT" else
              {k: v for k, v in item["body"].items() if k != "requestId"})
    path = CLEAR_FAILURES / (digest(json.dumps(target)) + ".json")
    if error:
        save(path, {"target": target, "reason": error})
    else:
        path.unlink(missing_ok=True)


def deliver_all():
    """Deliver in order until the outbox is empty. A failure holds up the rest, so order is kept.

    Says False when it can't get through and a newer process is waiting to try.
    """
    retry = FIRST_RETRY
    while items := pending():
        now = time.time()
        due = [(path, item) for path, item in items if item["after"] <= now]
        if not due:
            time.sleep(1)
            continue
        path, item = due[0]
        if item["until"] < now:
            if item["type"] not in MOMENTARY:
                record_result(item, "the server could not be reached for 30 days")
            path.unlink(missing_ok=True)
            continue
        code, result, error = ask_server(item["method"], item["path"], item["body"])
        if code in (0, REFUSED):
            if item.get("withdrawn") and result == "notification_not_found":
                error = ""  # The cancelled notice never reached the server.
            record_result(item, error)
            path.unlink(missing_ok=True)
            PROBLEM.unlink(missing_ok=True)
            retry = FIRST_RETRY
        else:
            save(PROBLEM, error)
            for _ in range(retry):
                if successor_waits():
                    return False
                time.sleep(1)
            retry = min(LAST_RETRY, retry * 2)
    return True


def take(name, wait=False):
    """An open file that holds this lock, or None when another process has it."""
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    lock = open(STATE / name, "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
    except BlockingIOError:
        lock.close()
        return None
    return lock


def successor_waits():
    lock = take("next")
    if lock:
        lock.close()
    return lock is None


def deliver():
    # One process delivers and at most one waits to take over. The one that waits was started later, so
    # its server address may work where the first one's no longer does.
    done = True
    while done and pending():
        turn = take("next")
        if turn is None:
            return
        with turn:
            lock = take("lock", wait=True)
        with lock:
            done = deliver_all()


# --- agents that wait at a prompt --------------------------------------------

def digest(*parts):
    return hashlib.sha256("\0".join(parts).encode()).hexdigest()[:12]


def place(folder=None):
    """The machine, and the project of this folder or the current one, when that can be told."""
    host = socket.gethostname().split(".")[0]
    # The folder may be gone or closed to us. That must not cost the user the message.
    with contextlib.suppress(OSError):
        folder, home = Path(folder or os.getcwd()), Path.home()
        for candidate in (folder, *folder.parents):
            if candidate == home:
                break
            if (candidate / ".git").exists():
                return host, candidate.name
        if folder != home:
            return host, folder.name
    return host, ""


def describe(agent, data):
    tool = str(data.get("tool_name") or "")
    given = data.get("tool_input")
    given = given if isinstance(given, dict) else {}
    questions = given.get("questions") if tool == "AskUserQuestion" else None
    what = f"wants to use {tool}" if tool else "is waiting for you"
    # Say what it is for, but never the command or the content itself: those can hold secrets.
    detail = given.get("description") if "command" in given else Path(str(given.get("file_path") or "")).name
    if tool and detail:
        what += f": {detail}"
    if questions:
        what = "asks: " + " / ".join(str(question.get("question")) for question in questions)
    elif tool == "ExitPlanMode":
        what = "has a plan for you to approve"
    host, project = place(data.get("cwd"))
    return {"host": host, "project": project}, plain(f"{agent} {what}").strip()[:1000]


def settle(pattern):
    """The prompts that these markers stand for are over."""
    for path in WAITING.glob(pattern):
        waiting = load(path)
        path.unlink(missing_ok=True)
        if not waiting or "ask" in waiting:
            continue
        removed = withdraw(lambda item, ident=waiting["id"]: item["id"] == ident)
        # Close to the end of the delay it may be on its way already.
        if waiting["since"] + HOOK_DELAY < time.time() + 5:
            clear(waiting["id"], withdrawn=waiting["id"] in removed)


def forget_old(folder, life):
    for path in folder.glob("*.json"):
        with contextlib.suppress(FileNotFoundError):
            if path.stat().st_mtime < time.time() - life:
                path.unlink()


def hook(event, agent):
    """An agent's own hook says that it waits for the user (blocked) or goes on (resumed)."""
    if pending():
        start_delivery()
    data = json.load(sys.stdin)
    # Agents run their hooks side by side. One at a time, none can settle an alert that is half made.
    with take("hooks", wait=True):
        handle_hook(event, agent, data)


def handle_hook(event, agent, data):
    session = digest(agent, str(data.get("session_id")))
    member = digest(str(data.get("agent_id") or ""))
    prompt = f"{session}-{member}-{digest(str(data.get('tool_name') or ''))}"

    if event == "blocked" and data.get("hook_event_name") == "Notification":
        # Claude's prompt is still open and nobody has typed for some seconds.
        asked = [(waiting["since"], path, waiting) for path in WAITING.glob(f"{session}-*.json")
                 if (waiting := load(path)) and "ask" in waiting]
        if asked:
            since, path, waiting = max(asked, key=lambda one: one[0])
            source, message = waiting.pop("ask")
            save(path, waiting)
            post(waiting["id"], source, {"body": message}, delay=max(0, since + HOOK_DELAY - time.time()))
        return

    if event == "blocked":
        client = {"codex": "Codex", "claude": "Claude", "opencode": "OpenCode"}.get(agent, "Session")
        where, message = describe(client, data)
        name = f"{client} in {where['project']}" if where["project"] else client
        # Cockpit replaces earlier signals from a sender. Prompts can overlap within a session, so each
        # has a mark of its own.
        name = " ".join(plain(name).split())[:55].strip() + f" #{digest(prompt)[:4]}"
        source = {"type": "attention", "name": name, "emoji": "✋", **where}
        ident = str(uuid.uuid4())
        waiting = {"id": ident, "since": time.time()}
        # Claude asks here too when the prompt is settled at once, and says nothing more until the tool
        # ends. A long command would look like a prompt that waits, so its Notification has to confirm it.
        confirmed = agent != "claude" or data.get("tool_name") in ("AskUserQuestion", "ExitPlanMode")
        if not confirmed:
            waiting["ask"] = [source, message]
        # An agent shows one prompt at a time, so a new one means that the last is over.
        settle(f"{session}-{member}-*.json")
        # The ID in the name keeps two hooks that run at once from overwriting each other's.
        save(WAITING / f"{prompt}-{ident}.json", waiting)
        if confirmed:
            post(ident, source, {"body": message}, delay=HOOK_DELAY)
        return

    # Another tool or a helper that finishes says nothing about the one that waits.
    name = str(data.get("hook_event_name"))
    if name.startswith("PostToolUse"):
        pattern = f"{prompt}-*.json"
    elif name in ("Stop", "StopFailure", "SubagentStop", "PostToolBatch"):
        pattern = f"{session}-{member}-*.json"
    else:
        pattern = f"{session}-*.json"
    settle(pattern)
    forget_old(WAITING, LIFE)
    forget_old(REFUSALS, LIFE)


# --- command line ------------------------------------------------------------

def emoji(text):
    # The server knows every emoji. This catches the usual mistakes while the caller can still see them.
    plain = re.sub("[\ufe0f\U0001f3fb-\U0001f3ff\U000e0020-\U000e007f]", "", text)
    keycap = re.fullmatch("[0-9#*]\u20e3", plain)
    flag = re.fullmatch("[\U0001f1e6-\U0001f1ff]{2}", plain)
    parts = plain.split("\u200d")
    if keycap or flag or all(p == "ℹ" or len(p) == 1 and not p.isascii() and not p.isalnum() and not p.isspace()
                              for p in parts):
        return text
    raise argparse.ArgumentTypeError("use exactly one emoji, such as 🚀")


def sender(text):
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:/@-]{0,63}", text):
        raise argparse.ArgumentTypeError("use up to 64 letters, digits or . _ : / @ - and no spaces")
    return text


def identifier(text):
    try:
        return str(uuid.UUID(text))
    except ValueError:
        raise argparse.ArgumentTypeError("use the ID that notify printed") from None


def link(text):
    # Stricter than the server, so that the caller hears of a mistake while it can still fix it.
    parts = re.fullmatch(r"https://([A-Za-z0-9_.-]+)(?::([0-9]{1,5}))?(?:[/?#][!-~]*)?", text)
    with contextlib.suppress(ValueError):
        if parts and len(text) <= 2000 and int(parts[2] or 0) < 65536:
            if not re.search(r"(^|\.)[A-Za-z][A-Za-z0-9_-]*$", parts[1]):
                ipaddress.IPv4Address(parts[1])
            return text
    raise argparse.ArgumentTypeError("use an https address in plain ASCII, without a user name")


def post(ident, source, fields, delay=0):
    """Queue a notification, without what is empty and with names cut to what the server takes."""
    for name, most in (("host", 64), ("project", 100)):
        source[name] = " ".join(plain(source[name]).split())[:most].strip()
    body = {"requestId": ident, "source": source, **fields}
    for part in (source, body):
        for name in [name for name, value in part.items() if not value]:
            del part[name]
    queue("POST", "", body, kind=source["type"], ident=ident, sender=source["name"], delay=delay)


def number(lowest, highest):
    def parse(text):
        if not re.fullmatch(r"[0-9]{1,5}", text) or not lowest <= int(text) <= highest:
            raise argparse.ArgumentTypeError(f"use a whole number from {lowest} to {highest}")
        return int(text)
    return parse


def build_parser():
    width = max(map(len, TYPES))
    parser = argparse.ArgumentParser(
        prog="notify", description=__doc__, allow_abbrev=False, formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="types:\n" + "\n".join(f"  {name:<{width}}  {use}" for name, use in TYPES.items())
        + "\n\nexit status: 0 done, 1 try again later, 2 the call is wrong, 3 still waiting")
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--type", choices=TYPES, metavar="TYPE", help="send a notification of this type (see below)")
    action.add_argument("--get", type=identifier, metavar="ID", help="check the state and phone result of a notice")
    action.add_argument("--wait", type=identifier, metavar="ID", help="wait until a question is settled and print it")
    action.add_argument("--answer", type=identifier, metavar="ID", help="answer a question, with --choice or --text")
    action.add_argument("--clear", action="store_true", help="end what --id, --sender or --all names")
    action.add_argument("--list", action="store_true", help="print what is still open")
    action.add_argument("--status", action="store_true", help="say whether everything works")
    action.add_argument("--hook", nargs=2, metavar=("blocked|resumed", "AGENT"), help=argparse.SUPPRESS)
    action.add_argument("--deliver", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--sender", type=sender, help="a stable name for this piece of work, used in the title")
    parser.add_argument("--emoji", type=emoji, help="one emoji that says what it is about; always needed")
    parser.add_argument("--message", help="what to say, up to 1000 characters; - reads stdin")
    parser.add_argument("--choice", action="append", help="an answer to offer, 2 to 6 times; with --answer, its number")
    parser.add_argument("--value", type=number(1, 100), help="percent done, for progress")
    parser.add_argument("--link", type=link, help="the page it is about, such as a pull request or a failed run")
    parser.add_argument("--project", help="what it is about, when that isn't the current folder's project")
    parser.add_argument("--timeout", type=number(1, 86400), help="seconds to wait (300)")
    parser.add_argument("--text", help="an answer in words")
    parser.add_argument("--id", type=identifier)
    parser.add_argument("--all", action="store_true", help="clear open requests from every sender")
    return parser


ALLOWED = {
    "type": {"sender", "emoji", "message", "choice", "value", "link", "project"},
    "wait": {"timeout"},
    "answer": {"choice", "text"},
    "clear": {"id", "sender", "all"},
}


def check(parser, args):
    action = next(name for name in ("type", "get", "wait", "answer", "clear", "list", "status", "hook", "deliver")
                  if getattr(args, name))
    for option in ("sender", "emoji", "message", "choice", "value", "link", "project", "timeout", "text", "id",
                   "all"):
        if getattr(args, option) not in (None, False) and option not in ALLOWED.get(action, ()):
            parser.error(f"--{option} does not go with --{action}")
    if action == "type":
        for option in ("sender", "emoji"):
            if not getattr(args, option):
                parser.error(f"--{option} is always needed" + (", such as --emoji 🚀" if option == "emoji" else ""))
        if args.type in NEEDS_MESSAGE and not args.message:
            parser.error(f"--type {args.type} needs --message")
        if args.choice and args.type != "question":
            parser.error("--choice only goes with --type question")
        if args.choice and not (2 <= len(args.choice) <= 6 and len(set(args.choice)) == len(args.choice)):
            parser.error("offer 2 to 6 different choices")
        if any(not c.strip() or len(c) > 100 or not c.isprintable() for c in args.choice or ()):
            parser.error("keep each choice on one line of up to 100 characters")
        if (args.type == "progress") != (args.value is not None):
            parser.error("--value goes with --type progress, which needs it")
    if action == "answer" and args.text is not None and not 0 < len(args.text.strip()) <= 1000:
        parser.error("--text must have 1 to 1000 characters")
    if action == "answer" and (args.choice is None) == (args.text is None):
        parser.error("answer with either --choice NUMBER or --text WORDS")
    if action == "answer" and args.choice and not re.fullmatch("[1-6]", "".join(args.choice)):
        parser.error("--choice is the number of the answer, from 1 to 6")
    if action == "clear" and sum(map(bool, (args.id, args.sender, args.all))) != 1:
        parser.error("clear with one of --id, --sender or --all")
    return action


def plain(text):
    """Build output comes with colours and other control characters, which the server refuses."""
    text = re.sub("\x1b(?:\\[[0-?]*[ -/]*[@-~]|\\][^\x07\x1b]*(?:\x07|\x1b\\\\)?)", "", text)
    return re.sub("[\x00-\x08\x0b-\x1f\x7f-\x9f]", "", text)


def send(parser, args):
    message = sys.stdin.buffer.read().decode("utf-8") if args.message == "-" else args.message
    if message is not None:
        message = plain(message).strip()
        if not message or len(message) > 1000:
            parser.error("the message must have 1 to 1000 characters")
    ident = str(uuid.uuid4())
    host, project = place()
    source = {"type": args.type, "name": args.sender, "emoji": args.emoji, "host": host,
              "project": args.project or project}
    fields = {"body": message, "choices": args.choice, "value": args.value, "link": args.link and {"url": args.link}}
    if args.type not in ("question", "info"):
        # The server ends these when something newer arrives, so there is no point in sending them now.
        over = MOMENTARY | {"attention"}
        withdraw(lambda item: item["sender"] == args.sender and item["type"] in over, replacing=True)
    post(ident, source, fields)
    print(ident)


def refusal(ident):
    path = REFUSALS / f"{ident}.json"
    found = load(path)
    path.unlink(missing_ok=True)
    return found and found["reason"]


def tell_refusals(name):
    """What the server refused earlier could not be said at the time."""
    for path in REFUSALS.glob("*.json"):
        found = load(path)
        if found and found["sender"] == name:
            path.unlink(missing_ok=True)
            print(f"notify: {path.stem} was not delivered: {found['reason']}", file=sys.stderr)


def wait(ident, seconds):
    end = time.monotonic() + seconds
    while True:
        left = end - time.monotonic()
        if reason := refusal(ident):
            print(f"notify: not delivered: {reason}", file=sys.stderr)
            return REFUSED
        if left <= 0:
            print("notify: still waiting", file=sys.stderr)
            return STILL_WAITING
        if any(item["id"] == ident for _, item in pending()):
            time.sleep(min(1, left))
            continue
        chunk = max(1, min(WAIT_CHUNK, round(left)))
        code, item, error = ask_server("GET", f"/{ident}?wait={chunk}", wait=chunk)
        if code == 0 and item["state"] == "open":
            time.sleep(1)
            continue
        if code == 0:
            show(item)
            return 0
        if code == REFUSED:
            print(f"notify: {error}", file=sys.stderr)
            return REFUSED
        time.sleep(max(0, min(5, end - time.monotonic())))


def show(value):
    print(json.dumps(value, indent=2, ensure_ascii=False))


def relay(method, path="", body=None):
    """Make a request and show what it says."""
    code, value, error = ask_server(method, path, body)
    if code == 0:
        show(value)
    else:
        print(f"notify: {error}", file=sys.stderr)
    return code


def status():
    print(f"to deliver: {len(pending())}")
    if problem := load(PROBLEM):
        print(f"last problem: {problem}")
    forget_old(CLEAR_FAILURES, LIFE)
    for path in sorted(CLEAR_FAILURES.glob("*.json")):
        if failure := load(path):
            print("clear failed:", json.dumps(failure, ensure_ascii=False))
    return relay("GET", "/status")


def main():
    parser = build_parser()
    args = parser.parse_args()
    try:
        for word in sys.argv[1:]:
            word.encode("utf-8")
    except UnicodeError:
        parser.error("use valid UTF-8 for command arguments")
    action = check(parser, args)
    os.umask(0o077)
    if action == "deliver":
        return deliver()
    if action == "hook":
        # Without a server there is nobody to tell. An agent must never notice its hook.
        return hook(*args.hook) if server() else None
    if server() is None:
        if action == "status":
            return status()
        print("notify: NOTIFY_SERVER is not set. Add it to ~/.zshenv.local.", file=sys.stderr)
        return 1
    if pending():
        # What a restart left behind goes out with the next call, whatever it is.
        start_delivery()
    if action == "type":
        tell_refusals(args.sender)
        try:
            return send(parser, args)
        except UnicodeError:
            parser.error("use valid UTF-8 for the message")
    if action == "get":
        if reason := refusal(args.get):
            print(f"notify: not delivered: {reason}", file=sys.stderr)
            return REFUSED
        if any(item["id"] == args.get for _, item in pending()):
            return show({"id": args.get, "state": "queued"})
        return relay("GET", f"/{args.get}")
    if action == "wait":
        return wait(args.wait, args.timeout or 300)
    if action == "answer":
        given = {"choice": int(args.choice[0])} if args.choice else {"answer": args.text.strip()}
        return relay("PUT", f"/{args.answer}", {"state": "answered", **given})
    if action == "clear":
        # What failed or succeeded is still news, so it goes out all the same.
        removed = withdraw(lambda item: item["type"] in MOMENTARY | {"question", "attention"} and
                           (args.all or item["id"] == args.id or item["sender"] == args.sender))
        if args.id:
            return clear(args.id, withdrawn=args.id in removed)
        # With an ID of its own, so that a second try can't end what was asked in the meantime.
        which = {"all": True} if args.all else {"sender": args.sender}
        return queue("POST", "/clear", {"requestId": str(uuid.uuid4()), **which})
    if action == "list":
        return relay("GET")
    return status()


if __name__ == "__main__":
    sys.exit(main())
