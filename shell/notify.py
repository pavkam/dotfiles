#!/usr/bin/env python3
"""Tell the user something, or ask them, through the server that collects it.

  notify --type question --sender release-bot --emoji 🚀 --message "Deploy now?" --choice Yes --choice No
  notify --type progress --sender build --emoji 🔨 --value 60
  notify --wait ID [--timeout SECONDS]
  notify --clear --sender release-bot

It prints the notification's ID and returns at once. Delivery goes on in the
background and tries again while the server can't be reached.
"""
import argparse
import contextlib
import fcntl
import hashlib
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
MOMENTARY_LIFE = 60
LIFE = 24 * 3600

HOOK_DELAY = 30             # an agent that waits for less than this needs no signal
HOOK_LIFE = 12 * 3600       # the server forgets a waiting agent after this too

CALL_TIMEOUT = 30
FIRST_RETRY, LAST_RETRY = 2, 60
WAIT_CHUNK = 240
STILL_WAITING = 3
REFUSED = 2

STATE = Path(os.environ.get("XDG_STATE_HOME") or "~/.local/state").expanduser() / "notify"
OUTBOX, WAITING, REFUSALS = STATE / "outbox", STATE / "waiting", STATE / "refused"
PROBLEM = STATE / "problem"


# --- the server --------------------------------------------------------------

def server():
    """The ssh destination from NOTIFY_SERVER, or "local" on the server itself."""
    name = os.environ.get("NOTIFY_SERVER")
    if not name and shutil.which("zsh"):
        # Apps started outside a shell, and shells older than the setting, don't have it.
        with contextlib.suppress(OSError, subprocess.SubprocessError):
            name = subprocess.run(["zsh", "-c", 'printf %s "$NOTIFY_SERVER"'], text=True, timeout=10,
                                  stdin=subprocess.DEVNULL, capture_output=True).stdout.strip()
    return name or None


def ask_server(words, text="", timeout=CALL_TIMEOUT):
    """Run one command there. The words are safe for a shell; free text only travels on stdin."""
    name = server()
    if name is None:
        return 1, "", "NOTIFY_SERVER is not set. Add it to ~/.zshenv.local."
    if name == "local":
        command = [str(Path("~/.local/bin/notify-inbox").expanduser()), *words]
    else:
        # Use a shared connection, but never become one: it would keep our pipes open.
        command = ["ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ControlMaster=no",
                   "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2", "--", name,
                   " ".join(["~/.local/bin/notify-inbox", *words])]
    try:
        done = subprocess.run(command, input=text.encode(), capture_output=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as error:
        return 1, "", f"no answer from the server ({type(error).__name__})"
    return done.returncode, done.stdout.decode(errors="replace"), done.stderr.decode(errors="replace").strip()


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


def queue(words, text="", *, ident=None, sender=None, momentary=False, delay=0):
    now = time.time()
    if momentary:
        for path, item in pending():
            if item["momentary"] and item["sender"] == sender:
                path.unlink(missing_ok=True)
    save(OUTBOX / f"{time.time_ns():020d}-{uuid.uuid4().hex[:8]}.json",
         {"words": words, "text": text, "id": ident, "sender": sender, "momentary": momentary,
          "after": now + delay, "until": now + (MOMENTARY_LIFE if momentary else LIFE)})
    subprocess.Popen([sys.executable, os.path.abspath(__file__), "--deliver"], cwd="/", start_new_session=True,
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def refuse(item, reason):
    if item["id"]:
        save(REFUSALS / f"{item['id']}.json", {"sender": item["sender"], "reason": reason})


def deliver_all():
    """Deliver in order until the outbox is empty. A failure holds up the rest, so order is kept."""
    retry = FIRST_RETRY
    while items := pending():
        now = time.time()
        due = [(path, item) for path, item in items if item["after"] <= now]
        if not due:
            time.sleep(1)
            continue
        path, item = due[0]
        if item["until"] < now:
            if not item["momentary"]:
                refuse(item, "the server could not be reached for a day")
            path.unlink(missing_ok=True)
            continue
        code, _, error = ask_server(item["words"], item["text"])
        if code in (0, REFUSED):
            if code == REFUSED:
                refuse(item, error)
            path.unlink(missing_ok=True)
            PROBLEM.unlink(missing_ok=True)
            retry = FIRST_RETRY
        else:
            save(PROBLEM, error or f"the server answered {code}")
            time.sleep(retry)
            retry = min(LAST_RETRY, retry * 2)


def deliver():
    # Look again after letting go of the lock: something may have arrived in between.
    while pending():
        with open(STATE / "lock", "w") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return
            deliver_all()


# --- agents that wait at a prompt --------------------------------------------

def digest(*parts):
    return hashlib.sha256("\0".join(parts).encode()).hexdigest()[:12]


def describe(agent, data):
    folder = Path(str(data.get("cwd") or os.getcwd()))
    tool = str(data.get("tool_name") or "")
    questions = (data.get("tool_input") or {}).get("questions") if tool == "AskUserQuestion" else None
    what = f"wants to use {tool}" if tool else "is waiting for you"
    if questions:
        what = "asks: " + " / ".join(str(question.get("question")) for question in questions)
    elif tool == "ExitPlanMode":
        what = "has a plan for you to approve"
    host = socket.gethostname().split(".")[0]
    return folder.name, f"{agent.capitalize()} {what}\n\nIn {folder.name or '/'} on {host}"[:1000]


def hook(event, agent):
    """An agent's own hook says that it waits for the user (blocked) or goes on (resumed)."""
    data = json.load(sys.stdin)
    session = digest(agent, str(data.get("session_id")))
    member = digest(str(data.get("agent_id") or ""))
    marker = f"{session}-{member}-{digest(str(data.get('tool_name') or ''))}.json"
    now = time.time()

    if event == "blocked":
        folder, message = describe(agent, data)
        name = re.sub(r"[^A-Za-z0-9._-]+", "-", f"{agent}-{folder}")[:55] + f"-{session[:6]}"
        ident = str(uuid.uuid4())
        save(WAITING / marker, {"id": ident, "since": now})
        queue(["send"], json.dumps({"id": ident, "type": "attention", "sender": name, "emoji": "✋",
                                    "message": message}), ident=ident, sender=name, delay=HOOK_DELAY)
        return

    # Another tool or a helper that finishes says nothing about the one that waits.
    name = str(data.get("hook_event_name"))
    if name.startswith("PostToolUse"):
        pattern = marker
    elif name == "Stop":
        pattern = f"{session}-{member}-*.json"
    else:
        pattern = f"{session}-*.json"
    for path in WAITING.glob(pattern):
        waiting = load(path)
        path.unlink(missing_ok=True)
        if not waiting:
            continue
        unsent = [p for p, item in pending() if item["id"] == waiting["id"] and item["after"] > now]
        for item in unsent:
            item.unlink(missing_ok=True)
        if not unsent:
            queue(["clear", "--id", waiting["id"]])
    for path in WAITING.glob("*.json"):
        with contextlib.suppress(FileNotFoundError):
            if path.stat().st_mtime < now - HOOK_LIFE:
                path.unlink()


# --- command line ------------------------------------------------------------

def emoji(text):
    # The server knows every emoji. This catches the usual mistakes while the caller can still see them.
    plain = re.sub("[\ufe0f\U0001f3fb-\U0001f3ff\U000e0020-\U000e007f]", "", text)
    keycap = re.fullmatch("[0-9#*]\u20e3", plain)
    flag = re.fullmatch("[\U0001f1e6-\U0001f1ff]{2}", plain)
    parts = plain.split("\u200d")
    if keycap or flag or all(len(p) == 1 and not p.isascii() and not p.isalnum() and not p.isspace() for p in parts):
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
    action.add_argument("--wait", type=identifier, metavar="ID", help="wait until a question is settled and print it")
    action.add_argument("--answer", type=identifier, metavar="ID", help="answer a question, with --choice or --text")
    action.add_argument("--clear", action="store_true", help="end what --id, --sender or --all names")
    action.add_argument("--list", action="store_true", help="print what is still open")
    action.add_argument("--status", action="store_true", help="say whether everything works")
    action.add_argument("--hook", nargs=2, metavar=("blocked|resumed", "AGENT"), help=argparse.SUPPRESS)
    action.add_argument("--deliver", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--sender", type=sender, help="who you are; keep it the same for one piece of work")
    parser.add_argument("--emoji", type=emoji, help="one emoji that says what it is about; always needed")
    parser.add_argument("--message", help="what to say, up to 1000 characters; - reads stdin")
    parser.add_argument("--choice", action="append", help="an answer to offer, 2 to 6 times; with --answer, its number")
    parser.add_argument("--value", type=number(1, 100), help="percent done, for progress")
    parser.add_argument("--timeout", type=number(1, 86400), help="seconds to wait (300)")
    parser.add_argument("--text", help="an answer in words")
    parser.add_argument("--id", type=identifier)
    parser.add_argument("--all", action="store_true")
    return parser


ALLOWED = {
    "type": {"sender", "emoji", "message", "choice", "value"},
    "wait": {"timeout"},
    "answer": {"choice", "text"},
    "clear": {"id", "sender", "all"},
}


def check(parser, args):
    action = next(name for name in ("type", "wait", "answer", "clear", "list", "status", "hook", "deliver")
                  if getattr(args, name))
    for option in ("sender", "emoji", "message", "choice", "value", "timeout", "text", "id", "all"):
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
    if action == "answer" and (args.choice is None) == (args.text is None):
        parser.error("answer with either --choice NUMBER or --text WORDS")
    if action == "answer" and args.choice and not re.fullmatch("[1-6]", "".join(args.choice)):
        parser.error("--choice is the number of the answer, from 1 to 6")
    if action == "clear" and sum(map(bool, (args.id, args.sender, args.all))) != 1:
        parser.error("clear with one of --id, --sender or --all")
    return action


def send(parser, args):
    message = sys.stdin.read() if args.message == "-" else args.message
    if message is not None:
        message = message.strip()
        if not message or len(message) > 1000:
            parser.error("the message must have 1 to 1000 characters")
    ident = str(uuid.uuid4())
    fields = {"id": ident, "type": args.type, "sender": args.sender, "emoji": args.emoji, "message": message,
              "choices": args.choice, "value": args.value}
    queue(["send"], json.dumps({k: v for k, v in fields.items() if v is not None}),
          ident=ident, sender=args.sender, momentary=args.type in MOMENTARY)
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
        code, out, error = ask_server(["wait", ident, "--timeout", str(chunk)], timeout=chunk + CALL_TIMEOUT)
        if code == 0:
            print(out, end="")
            return 0
        if code == REFUSED:
            print(f"notify: {error}", file=sys.stderr)
            return REFUSED
        if code != STILL_WAITING:
            time.sleep(max(0, min(5, end - time.monotonic())))


def relay(words, text=""):
    """Run a command there and show what it says."""
    code, out, error = ask_server(words, text)
    print(out, end="")
    if error:
        print(f"notify: {error}", file=sys.stderr)
    return code if code in (0, REFUSED) else 1


def status():
    print(f"to deliver: {len(pending())}")
    if problem := load(PROBLEM):
        print(f"last problem: {problem}")
    return relay(["status"])


def main():
    parser = build_parser()
    args = parser.parse_args()
    action = check(parser, args)
    os.umask(0o077)
    if action == "deliver":
        return deliver()
    if action == "hook":
        # Without a server there is nobody to tell. An agent must never notice its hook.
        return hook(*args.hook) if server() else None
    if server() is None:
        print("notify: NOTIFY_SERVER is not set. Add it to ~/.zshenv.local.", file=sys.stderr)
        return 1
    if action == "type":
        tell_refusals(args.sender)
        return send(parser, args)
    if action == "wait":
        return wait(args.wait, args.timeout or 300)
    if action == "answer":
        return relay(["answer", args.answer, *(["--choice", args.choice[0]] if args.choice else ["--text", "-"])],
                     args.text or "")
    if action == "clear":
        words = ["--all"] if args.all else ["--id", args.id] if args.id else ["--sender", args.sender]
        return queue(["clear", *words], sender=args.sender)
    if action == "list":
        return relay(["list"])
    return status()


if __name__ == "__main__":
    sys.exit(main())
