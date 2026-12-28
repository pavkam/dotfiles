#!/usr/bin/env python3
"""Tell the user something, or ask them, through Cockpit.

  notify --type question --sender checkout-release --emoji 🚀 --message "Deploy now?" --choice Yes --choice No --block
  notify --type progress --sender build --emoji 🔨 --value 60
  notify --type failed --sender build --emoji 🔨 --message "3 tests fail on main" --details report.md \\
      --fact "Branch=main" --file screen.png "What the page shows" --link https://ci.example/1 "The run"
  notify --wait ID [--timeout SECONDS]
  notify --get ID
  notify --clear --id ID

Every command prints one JSON value on stdout, and {"error": ...} with a nonzero
status when it fails. --human prints readable text instead, in colour on a
terminal, and errors on stderr. --json is accepted and does nothing; --human
wins wherever both appear.

Sending prints {"id": ...} and returns at once unless you use --block.
With --block the ID goes to stderr before the wait. Both --block and --wait
print one JSON result on stdout. Inspect the answer before acting. A recorded
answer can be "No". A timeout leaves the question alone. Resume with --wait ID.

Delivery retries in the background. Credentials in text are masked, but
pictures, PDFs and other files can't be checked. Check them yourself.
"""
import argparse
import contextlib
import difflib
import fcntl
import hashlib
import http.client
import importlib
import ipaddress
import json
import math
import os
import re
import select
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / ".config/rex/backend"))
output = importlib.import_module("rexbackend._output")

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
ASK_ROUND = 30              # how often a question from an agent's prompt looks whether the agent is still there

CONNECT_TIMEOUT = 5
ANSWER_TIMEOUT = 10
ALERT_TIMEOUT = 60          # Cockpit answers once Apple has
FIRST_RETRY, LAST_RETRY = 2, 60
WAIT_CHUNK = 240
STILL_WAITING = 3
REFUSED = 2
SETTLED = {"cleared": 4, "expired": 5, "replaced": 6}
NO_ANSWER = 7

# What Cockpit takes. Characters are Unicode code points, sizes are bytes.
MESSAGE, DETAILS = 300, 50_000
FACTS, LINKS, FILES, CHARTS = 12, 6, 8, 4
FILE_SIZE, ALL_FILES_SIZE, REQUEST_SIZE = 25 * 2**20, 50 * 2**20, 512 * 2**10
DAY = 24 * 3600
TOO_LARGE = f"A file can have {FILE_SIZE // 2**20} MiB, all together {ALL_FILES_SIZE // 2**20} MiB"
LANGUAGES = {
    "bash": "sh bash zsh", "c": "c h", "css": "css", "diff": "diff patch", "go": "go", "html": "html",
    "javascript": "js mjs cjs", "json": "json", "jsx": "jsx", "markdown": "md", "powershell": "ps1", "python": "py",
    "rust": "rs", "sql": "sql", "swift": "swift", "toml": "toml", "tsx": "tsx", "typescript": "ts mts cts",
    "yaml": "yaml yml",
}

STATE = Path(os.environ.get("XDG_STATE_HOME") or "~/.local/state").expanduser() / "notify"
OUTBOX, WAITING, REFUSALS = STATE / "outbox", STATE / "waiting", STATE / "refused"
PROBLEM = STATE / "problem"
CLEAR_FAILURES = STATE / "clear-failures"
WITHDRAWN = STATE / "withdrawn"
ATTACHED = STATE / "files"


# --- the server --------------------------------------------------------------

def setting(name):
    value = os.environ.get(name)
    if shutil.which("zsh"):
        # A new shell has the current setting. A long session keeps the one it started with, and apps
        # started outside a shell have none.
        with contextlib.suppress(OSError, subprocess.SubprocessError):
            value = subprocess.run(["zsh", "-c", f'printf %s "${name}"'], text=True, timeout=10,
                                   stdin=subprocess.DEVNULL, capture_output=True).stdout.strip()
    return value


def server():
    """Where Cockpit listens. NOTIFY_SERVER names its machine, or is "local" on that machine itself."""
    name = setting("NOTIFY_SERVER")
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
    if path.startswith("/files/"):
        return data.get("sha256") == path.rsplit("/", 1)[1]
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


def upload(ident, attachment):
    """Bring one file to the server, unless an earlier try did."""
    path = ATTACHED / ident / attachment["sha256"]
    target = f"/files/{ident}/{attachment['sha256']}"
    if ask_server("HEAD", target)[0] == 0:
        return 0, None, ""
    if not path.is_file():
        # Trying again can't help, and would hold up everything behind it.
        return REFUSED, None, "the copy to send is gone"
    return ask_server("PUT", target, path)


def deliver_item(path, item):
    for attachment in (item["body"] or {}).get("attachments", ()):
        if attachment["kind"] == "file":
            code, result, error = upload(item["id"], attachment)
            if not path.exists():
                break
            if code:
                return code, result, f"{attachment['filename']}: {error}"
    if not path.exists():
        # It was taken back while its files were on their way.
        return 0, None, ""
    question = path if item["type"] == "question" else None
    return ask_server(item["method"], item["path"], item["body"], question=question)


def ask_server(method, path="", body=None, wait=0, deadline=None, question=None):
    """Make one request: how it went (0, 1 = try again, or REFUSED), what it says, and what is wrong.

    The body is JSON, or the path of a file to send as it is.
    """
    def within(seconds):
        if deadline is None:
            return seconds
        left = deadline - time.monotonic()
        if left <= 0:
            raise TimeoutError
        return min(seconds, left)

    address = server()
    if address is None:
        return 1, None, "NOTIFY_SERVER is not set. Add it to ~/.zshenv.local."
    status = code = None
    try:
        with contextlib.closing(http.client.HTTPConnection(address, timeout=within(CONNECT_TIMEOUT))) as connection:
            connection.connect()
            connection.sock.settimeout(within(ALERT_TIMEOUT if method == "POST" else ANSWER_TIMEOUT + wait))
            if isinstance(body, Path):
                connection.sock.settimeout(ALERT_TIMEOUT)
                # A server that refuses early closes the line, and its answer says why.
                with open(body, "rb") as payload, contextlib.suppress(BrokenPipeError, ConnectionResetError):
                    connection.request(method, f"/internal/notifications{path}", payload,
                                       {"Content-Type": "application/octet-stream",
                                        "Content-Length": str(body.stat().st_size)})
            else:
                payload = json.dumps(body, ensure_ascii=False).encode() if body is not None else None
                if question and not begin_question(question):
                    return 0, None, ""  # Withdrawn while connecting.
                connection.request(method, f"/internal/notifications{path}", payload,
                                   {"Content-Type": "application/json"})
            reply = connection.getresponse()
            status = reply.status
            if method == "HEAD":
                return (0 if status == 200 else 1), None, ""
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
    # A file that is gone there is brought again with the next try.
    final = (code not in (None, "route_not_found", "file_missing") and 400 <= status < 500
             and status not in (403, 408, 425, 429))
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
          "attempted": False,
          "after": now + delay, "withdrawn": withdrawn, "until": now + (MOMENTARY_LIFE if kind in MOMENTARY else LIFE)})
    start_delivery()


def clear(ident, withdrawn=False):
    queue("PUT", f"/{ident}", {"state": "cleared"}, withdrawn=withdrawn)


def drop(path, item):
    """This one is over, and so are the copies of its files."""
    path.unlink(missing_ok=True)
    if item["type"]:
        shutil.rmtree(ATTACHED / item["id"], ignore_errors=True)


def begin_question(path):
    """Race a withdrawal only at the point where a POST could reach the server."""
    with take("dispatch", wait=True):
        item = load(path)
        if not item:
            return False
        if not item.get("attempted"):
            save(path, dict(item, attempted=True))
        return True


def withdraw(matches, *, replacing=False):
    """Take back what is over before it was delivered, so it can't ring the phone late."""
    removed = set()
    for path, item in pending():
        if item["type"] and matches(item):
            if item["type"] == "question":
                with take("dispatch", wait=True):
                    current = load(path)
                    if not current:
                        continue
                    # Older entries may have reached the server even without a receipt.
                    state = "uncertain" if current.get("attempted", True) else "unsent"
                    save(WITHDRAWN / f"{item['id']}.json", state)
                    drop(path, item)
            else:
                drop(path, item)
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
            drop(path, item)
            continue
        code, result, error = deliver_item(path, item)
        if code in (0, REFUSED):
            if item.get("withdrawn") and result == "notification_not_found":
                error = ""  # The cancelled notice never reached the server.
            record_result(item, error)
            drop(path, item)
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
    forget_copies()


# --- agents that wait at a prompt --------------------------------------------

def digest(*parts):
    return hashlib.sha256("\0".join(parts).encode()).hexdigest()[:12]


def place(folder=None):
    """The machine, and the project of this folder or the current one, when that can be told."""
    # A company may name its machines after their serial numbers.
    host = setting("NOTIFY_HOST") or socket.gethostname().split(".")[0]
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


SHELLS = ("bash", "powershell", "shell", "local_shell", "exec_command", "monitor")
CODE = r"(?ms)(?P<code>^ {0,3}(?P<fence>`{3,}|~{3,}).*?(?:^ {0,3}(?P=fence)[`~]*[ \t]*$|\Z)" \
       r"|(?<!`)(?P<tick>`+)(?!`).*?(?<!`)(?P=tick)(?!`))"
PLACE = r"!(?=\[[^\]]*\]\(<?(?P<kind>file|chart):(?P<name>[^)>\s]+))"


def places(text, change):
    """Call this for every image outside code that names an attachment, and put its answer for the !."""
    if "file:" not in text and "chart:" not in text:
        return text
    return re.sub(f"{CODE}|{PLACE}", lambda found: found[0] if found["code"] else change(found), text)


def without_places(text):
    return places(text, lambda found: "")


def fenced(text, language=""):
    """A Markdown code block that nothing inside can close."""
    longest = max(map(len, re.findall("`+", text)), default=0)
    mark = "`" * max(3, longest + 1)
    return f"{mark}{language}\n{text}\n{mark}"


def language_of(name):
    ending = Path(name).suffix[1:].lower()
    return next((language for language, endings in LANGUAGES.items() if ending in endings.split()), "")


def changes(edits):
    """What an edit replaces, as a diff that also shows changed line ends."""
    parts = []
    for edit in edits:
        old, new = (text.replace("\r", "␍").split("\n") if text else []
                    for text in (str(edit.get(name) or "") for name in ("old_string", "new_string")))
        parts += list(difflib.unified_diff(old, new, lineterm="", n=3))[2:]
    return "\n".join(parts)


def ask_text(questions):
    parts = []
    for question in questions:
        text = str(question.get("question")).strip()
        parts.append(text if "\n" in text else f"**{text}**")
        if question.get("multiSelect"):
            parts.append("Several answers are possible.")
        for option in question.get("options") or ():
            about = option.get("description")
            parts.append(f"- **{option.get('label')}**" + (f": {about}" if about else ""))
            if option.get("preview"):
                parts.append(fenced(plain(str(option["preview"])).strip("\n")))
    # An image that names an attachment has none here, and would be refused. It becomes a plain link.
    return without_places("\n\n".join(parts))


def evidence(tool, given):
    """What the prompt is about: the text, its language (None: it is Markdown), a file name for it, and the
    fields it covers."""
    name = Path(str(given.get("file_path") or "")).name
    command = given.get("command")
    if tool == "AskUserQuestion":
        return ask_text(given["questions"]), None, "questions.md", {"questions"}
    if tool == "ExitPlanMode" and given.get("plan"):
        return without_places(str(given["plan"])), None, "plan.md", {"plan"}
    if tool == "apply_patch" and isinstance(command, str):
        return command, "diff", "change.diff", {"command"}
    if tool.lower() in SHELLS and command:
        command = shlex.join(map(str, command)) if isinstance(command, list) else str(command)
        if command.startswith("*** Begin Patch"):
            return command, "diff", "change.diff", {"command"}
        return command, "powershell" if tool.lower() == "powershell" else "bash", "command.txt", {"command"}
    if tool == "REPL" and given.get("code"):
        return str(given["code"]), "javascript", "script.js", {"code"}
    if "new_string" in given or given.get("edits"):
        text = changes(given.get("edits") or [given])
        return text, "diff", "change.diff", {"edits"} if given.get("edits") else {"old_string", "new_string"}
    if name and "content" in given:
        return str(given["content"]), language_of(name), name, {"content"}
    return "", "", "", set()


def as_json(value):
    return json.dumps(value, indent=2, ensure_ascii=False)


def show_all(tool, given, body):
    """The details of a prompt. What doesn't fit is attached whole, and the details say so."""
    try:
        text, language, filename, covered = evidence(tool, given)
    except (AttributeError, KeyError, TypeError):
        # An agent may change its tools. Then show what it gave as it is.
        text, language, filename, covered = "", "", "", set()
    text = plain(text).strip("\n")
    if not text.strip():
        covered = set()
    # What the text leaves out is part of what the user approves.
    rest = {name: value for name, value in given.items()
            if name not in covered and name != "file_path"
            and not (name == "description" and short(str(value)) in body)}
    if not covered:
        if not rest:
            return {}
        text, language, filename, rest = plain(as_json(rest)), "json", "input.json", {}
    details = text if language is None else fenced(text, language)
    if rest:
        details += "\n\n" + fenced(plain(as_json(rest)), "json")
    if len(details) <= DETAILS:
        return {"details": details}
    if rest:
        text += "\n\n" + plain(as_json(rest))
    if len(text.encode()) > FILE_SIZE:
        note, files = "This is only the start. All of it is too large to send, so look at it in the session.", []
    else:
        note = f"This is only the start. All of it is in the attached file {filename}."
        files = [{"name": "all", "filename": filename, "text": text}]
    start = fenced(text[:DETAILS // 2], "markdown" if language is None else language)
    return {"details": f"{note}\n\n{start}" if len(start) < DETAILS - 200 else note, "files": files}


def short(text, most=MESSAGE):
    text = " ".join(plain(text).split())
    return text if len(text) <= most else text[:most - 1].rstrip() + "…"


def key_facts(**facts):
    home = f"^{re.escape(str(Path.home()))}(?=/|$)"
    return [{"label": label, "value": short(re.sub(home, "~", str(value)), 500)}
            for label, value in facts.items() if value]


def describe(agent, data):
    tool = str(data.get("tool_name") or "")
    given = data.get("tool_input")
    given = given if isinstance(given, dict) else {}
    questions = given.get("questions") if tool == "AskUserQuestion" else None
    # Rows and the lock screen show only this, so it says what it is for and leaves the rest to the details.
    name = Path(str(given.get("file_path") or given.get("notebook_path") or "")).name
    started = "a script" if tool == "REPL" else "a command" if tool.lower() in SHELLS else None
    if started:
        what = f"wants to run {started}" + (f": {given['description']}" if given.get("description") else "")
    elif name and tool in ("Edit", "MultiEdit", "NotebookEdit", "Write"):
        what = f"wants to {'write' if tool == 'Write' else 'change'} {name}"
    elif tool == "apply_patch":
        what = "wants to change files"
    else:
        what = f"wants to use {tool}" + (f": {name}" if name else "") if tool else "is waiting for you"
    if isinstance(questions, list) and questions:
        first = questions[0].get("question") if isinstance(questions[0], dict) else questions[0]
        what = f"asks: {first}" + (f" (and {len(questions) - 1} more)" if len(questions) > 1 else "")
    elif tool == "ExitPlanMode":
        what = "has a plan for you to approve"
    host, project = place(data.get("cwd"))
    body = short(f"{agent} {what}")
    fields = {"body": body, **show_all(tool, given, body)}
    fields["facts"] = key_facts(File=given.get("file_path"), Folder=data.get("cwd"))
    return {"host": host, "project": project}, fields


def runs(process):
    try:
        os.kill(process, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True


def settle(pattern, *, newer=False):
    """The prompts that these markers stand for are over.

    With newer, another prompt suggests it. A question whose hook still waits may only have gone behind that one.
    """
    for path in WAITING.glob(pattern):
        waiting = load(path)
        if newer and waiting and "process" in waiting and runs(waiting["process"]):
            continue
        path.unlink(missing_ok=True)
        if not waiting or "ask" in waiting:
            continue
        removed = withdraw(lambda item, ident=waiting["id"]: item["id"] == ident)
        # Close to the end of the delay it may be on its way already.
        if waiting["since"] + HOOK_DELAY < time.time() + 5:
            clear(waiting["id"], withdrawn=waiting["id"] in removed)


def marks(agent, data):
    """The session, the helper in it, and the prompt, as the names of markers show them."""
    session = digest(agent, str(data.get("session_id")))
    member = digest(str(data.get("agent_id") or ""))
    # Questions can wait behind each other, so the tool alone doesn't tell which one was answered.
    texts = [question["question"] for question in own_questions(agent, data)]
    return session, member, f"{session}-{member}-{digest(str(data.get('tool_name') or ''), *texts)}"


def prompt_sender(client, project, prompt):
    """Cockpit replaces earlier signals from a sender. Prompts can overlap within a session, so each has a mark."""
    name = f"{client} in {project}" if project else client
    return " ".join(plain(name).split())[:55].strip() + f" #{digest(prompt)[:4]}"


def own_questions(agent, data):
    """What Claude asks its user, when the answers can go back through its hook."""
    given = data.get("tool_input")
    if agent != "claude" or data.get("tool_name") != "AskUserQuestion" or not isinstance(given, dict):
        return []
    questions = given.get("questions")
    if not isinstance(questions, list):
        return []
    # Claude finds an answer by the text of its question.
    texts = [question.get("question") if isinstance(question, dict) else None for question in questions]
    usable = all(isinstance(text, str) and text.strip() for text in texts) and len(set(texts)) == len(texts)
    return questions if usable else []


def offered(question):
    """The labels to choose from. Without any, the user answers in words and the details list the options."""
    options = question.get("options")
    labels = [option.get("label") if isinstance(option, dict) else None
              for option in (options if isinstance(options, list) else ())]
    fit = 2 <= len(labels) <= 6 and all(isinstance(label, str) and label.strip() and label.isprintable()
                                        and len(label) <= 100 for label in labels)
    return labels if fit and len({label.strip() for label in labels}) == len(labels) else []


def unread():
    """Whether the agent that would read the answer has gone."""
    line = select.poll()
    line.register(sys.stdout.fileno(), select.POLLHUP)  # macOS reports it only when asked.
    return any(state & (select.POLLHUP | select.POLLERR) for _, state in line.poll(0))


def on_stop(action):
    for name in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(name, action)


def carry_on(*_):
    """Unlike an ignored signal, this doesn't pass on to the programs this one starts."""


def leave(*_):
    on_stop(carry_on)
    sys.exit()


def decision(ident, marker):
    """The answered question, or None when it ended without an answer or nobody waits for one any more."""
    # Only here may a signal end the hook. It holds no lock now, and what follows is quick.
    on_stop(leave)
    try:
        while marker.exists() and not unread():
            if refusal(ident):
                return None
            if any(item["id"] == ident for _, item in pending()):
                time.sleep(1)
                continue
            code, item, _ = read_notice(ident, ASK_ROUND)
            if code == REFUSED:
                return None
            if code == 0 and item["state"] != "open":
                return item if outcome(item) == 0 else None
            time.sleep(5 if code else 1)
        return None
    finally:
        on_stop(carry_on)


def ask(agent, data):
    """Send what the agent asks at its prompt to the user's devices too, one question after the other.

    The prompt stays open meanwhile, and the first answer wins. Answers from elsewhere are printed for the
    agent. An answer at the prompt settles the marker, which ends the question and with it this hook.
    """
    questions = own_questions(agent, data)
    session, member, prompt = marks(agent, data)
    host, project = place(data.get("cwd"))
    source = {"type": "question", "name": prompt_sender("Claude", project, prompt), "emoji": "❓",
              "host": host, "project": project}
    answers, marker, delay = {}, None, HOOK_DELAY
    try:
        for number, question in enumerate(questions, 1):
            text, choices = short(question["question"]), offered(question)
            fields = {"body": text, "choices": choices,
                      **show_all("AskUserQuestion", {"questions": [question]}, text),
                      "facts": key_facts(**{
                          "Question": f"{number} of {len(questions)}" if len(questions) > 1 else None,
                          "Several answers": question.get("multiSelect") and "Write them, separated by commas",
                          "Folder": data.get("cwd")})}
            ident = str(uuid.uuid4())
            body = pack(ident, dict(source), fields)
            with take("hooks", wait=True):
                last = marker
                if last is None:
                    settle(f"{session}-{member}-*.json", newer=True)
                elif not last.exists():
                    return
                marker = WAITING / f"{prompt}-{ident}.json"
                save(marker, {"id": ident, "since": time.time() + delay - HOOK_DELAY, "process": os.getpid()})
                if last is not None:
                    last.unlink()
                post(body, delay=delay)
            # Whoever answered the first question is there for the next.
            delay = 0
            item = decision(ident, marker)
            if item is None:
                return
            choice = item["answer"].get("choice")
            answers[question["question"]] = choices[choice - 1] if choice else item["answer"]["text"]
        with take("hooks", wait=True):
            if marker is None or not marker.exists():
                return
            marker.unlink()
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": {
            "behavior": "allow", "updatedInput": {**data["tool_input"], "answers": answers}}}}))
    finally:
        if marker is not None:
            with take("hooks", wait=True):
                settle(marker.name)


def forget_copies():
    """A send that was killed leaves its copies behind. Nothing in the queue names them."""
    known = {item["id"] for _, item in pending()}
    for folder in ATTACHED.glob("*"):
        with contextlib.suppress(FileNotFoundError):
            if folder.name not in known and folder.stat().st_mtime < time.time() - DAY:
                shutil.rmtree(folder, ignore_errors=True)


def forget_old(folder, life):
    for path in folder.glob("*.json"):
        with contextlib.suppress(FileNotFoundError):
            if path.stat().st_mtime < time.time() - life:
                path.unlink()


def hook(event, agent):
    """An agent's own hook says that it waits for the user (blocked) or goes on (resumed).

    With ask, the hook waits itself and gives the agent the user's answers from elsewhere.
    """
    if pending():
        start_delivery()
    data = json.load(sys.stdin)
    if event == "ask":
        on_stop(carry_on)
        return ask(agent, data)
    # Agents run their hooks side by side. One at a time, none can settle an alert that is half made.
    with take("hooks", wait=True):
        handle_hook(event, agent, data)


def handle_hook(event, agent, data):
    session, member, prompt = marks(agent, data)
    if event == "blocked" and own_questions(agent, data):
        return  # Its ask hook sends them.

    if event == "blocked" and data.get("hook_event_name") == "Notification":
        # Claude's prompt is still open and nobody has typed for some seconds.
        asked = [(waiting["since"], path, waiting) for path in WAITING.glob(f"{session}-*.json")
                 if (waiting := load(path)) and "ask" in waiting]
        if asked:
            since, path, waiting = max(asked, key=lambda one: one[0])
            source, fields = waiting.pop("ask")
            save(path, waiting)
            post(pack(waiting["id"], source, fields), delay=max(0, since + HOOK_DELAY - time.time()))
        return

    if event == "blocked":
        client = {"codex": "Codex", "claude": "Claude", "opencode": "OpenCode"}.get(agent, "Session")
        where, fields = describe(client, data)
        source = {"type": "attention", "name": prompt_sender(client, where["project"], prompt), "emoji": "✋", **where}
        ident = str(uuid.uuid4())
        waiting = {"id": ident, "since": time.time()}
        # Claude asks here too when the prompt is settled at once, and says nothing more until the tool
        # ends. A long command would look like a prompt that waits, so its Notification has to confirm it.
        confirmed = agent != "claude" or data.get("tool_name") in ("AskUserQuestion", "ExitPlanMode")
        if not confirmed:
            waiting["ask"] = [source, fields]
        # An agent shows one prompt at a time, so a new one means that the last is over.
        settle(f"{session}-{member}-*.json", newer=True)
        # The ID in the name keeps two hooks that run at once from overwriting each other's.
        save(WAITING / f"{prompt}-{ident}.json", waiting)
        if confirmed:
            post(pack(ident, source, fields), delay=HOOK_DELAY)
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
    # A session that was killed says nothing more. What its prompt was about may be private.
    for path in WAITING.glob("*.json"):
        waiting = load(path)
        if waiting and "ask" in waiting and waiting["since"] < time.time() - DAY:
            path.unlink(missing_ok=True)
        elif waiting and "process" in waiting and not runs(waiting["process"]):
            settle(path.name)  # Nobody is left to pass an answer on.
    for folder in (WAITING, REFUSALS, WITHDRAWN):
        forget_old(folder, LIFE)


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


def keep_copy(ident, file):
    """Copy a file as it is now, since it may change or go before the server can be reached."""
    folder = ATTACHED / ident
    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    fresh = folder / f".{uuid.uuid4().hex}"
    if "text" in file:
        fresh.write_text(file["text"], encoding="utf-8")
    else:
        shutil.copyfile(file["path"], fresh)
    total = hashlib.sha256()
    with open(fresh, "rb") as copy:
        while part := copy.read(2**20):
            total.update(part)
    fresh.replace(folder / total.hexdigest())
    return {"kind": "file", "name": file["name"], "sha256": total.hexdigest(), "filename": file["filename"],
            **({"caption": file["caption"]} if file.get("caption") else {})}


def pack(ident, source, fields):
    """Make the request, without what is empty and with names cut to what the server takes."""
    fields = dict(fields)
    files = fields.pop("files", ())
    try:
        fields["attachments"] = [entry if entry.get("kind") == "chart" else keep_copy(ident, entry) for entry in files]
        sizes = [copy.stat().st_size for copy in (ATTACHED / ident).glob("*")]
        if any(size > FILE_SIZE for size in sizes) or sum(sizes) > ALL_FILES_SIZE:
            raise ValueError(TOO_LARGE)
        for name, most in (("host", 64), ("project", 100)):
            source[name] = " ".join(plain(source[name]).split())[:most].strip()
        body = {"requestId": ident, "source": source, **fields}
        for part in (source, body):
            for name in [name for name, value in part.items() if not value]:
                del part[name]
        if len(json.dumps(body, ensure_ascii=False).encode()) > REQUEST_SIZE:
            raise ValueError(f"the text and charts are larger than {REQUEST_SIZE // 2**10} KiB together")
    except BaseException:
        shutil.rmtree(ATTACHED / ident, ignore_errors=True)
        raise
    return body


def post(body, delay=0):
    source = body["source"]
    queue("POST", "", body, kind=source["type"], ident=body["requestId"], sender=source["name"], delay=delay)


class Attach(argparse.Action):
    """--file and --chart share one list, so what is given first comes first."""

    def __call__(self, parser, namespace, values, option_string=None):
        if len(values) > 2:
            parser.error(f"{option_string} takes [NAME=]PATH and a caption; quote a caption with spaces")
        before = getattr(namespace, "attach") or []
        namespace.attach = [*before, (option_string[2:], *values)]


def number(lowest, highest):
    def parse(text):
        if not re.fullmatch(r"[0-9]{1,5}", text) or not lowest <= int(text) <= highest:
            raise argparse.ArgumentTypeError(f"use a whole number from {lowest} to {highest}")
        return int(text)
    return parse


def build_parser():
    width = max(map(len, TYPES))
    parser = output.Parser(
        prog="notify", description=__doc__, allow_abbrev=False, formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="types:\n" + "\n".join(f"  {name:<{width}}  {use}" for name, use in TYPES.items())
        + "\n\nexit status: 0 done (when waiting, an answer was recorded), 1 try again later,"
        + "\n2 invalid or refused, 3 timed out, 4 cleared, 5 expired, 6 replaced,"
        + "\n7 settled without a usable answer, 130 wait interrupted (Ctrl+C)")
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--type", choices=TYPES, metavar="TYPE", help="send a notification of this type (see below)")
    action.add_argument("--get", type=identifier, metavar="ID", help="check the state and phone result of a notice")
    action.add_argument("--wait", type=identifier, metavar="ID", help="wait until a question is settled and print it")
    action.add_argument("--answer", type=identifier, metavar="ID", help="answer a question, with --choice or --text")
    action.add_argument("--clear", action="store_true", help="end what --id, --sender or --all names")
    action.add_argument("--list", action="store_true", help="print what is still open")
    action.add_argument("--status", action="store_true", help="say whether everything works")
    action.add_argument("--skill", action="store_true", help="print the guide for agents")
    action.add_argument("--hook", nargs=2, metavar=("blocked|resumed|ask", "AGENT"), help=argparse.SUPPRESS)
    action.add_argument("--deliver", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--sender", type=sender, help="a stable name for this piece of work, used in the title")
    parser.add_argument("--emoji", type=emoji, help="one emoji that says what it is about; always needed")
    parser.add_argument("--message", help=f"what happened and what you need, up to {MESSAGE} characters; - reads stdin")
    parser.add_argument("--details", metavar="PATH", help="a Markdown file with the rest, for the page; - reads stdin")
    parser.add_argument("--fact", action="append", metavar="LABEL=VALUE", help=f"a key fact, up to {FACTS} times")
    parser.add_argument("--file", action=Attach, dest="attach", nargs="+", metavar=("[NAME=]PATH", "CAPTION"),
                        help=f"a picture, PDF, log or other file, up to {FILES} times")
    parser.add_argument("--chart", action=Attach, dest="attach", nargs="+", metavar=("[NAME=]PATH", "CAPTION"),
                        help=f'a chart as JSON, {{"type": "BarChart", "props": {{...}}}}, up to {CHARTS} times')
    parser.add_argument("--choice", action="append", help="an answer to offer, 2 to 6 times; with --answer, its number")
    parser.add_argument("--value", type=number(1, 100), help="percent done, for progress")
    parser.add_argument("--link", action="append", nargs="+", metavar=("URL", "TITLE"),
                        help=f"a page it is about, such as a pull request, up to {LINKS} times")
    parser.add_argument("--project", help="what it is about, when that isn't the current folder's project")
    parser.add_argument("--block", action="store_true", help="send a question and wait for its answer")
    parser.add_argument("--timeout", type=number(1, 86400),
                        help="seconds to wait (1 to 86400, default 300 for --wait, unlimited for --block)")
    parser.add_argument("--text", help="an answer in words")
    parser.add_argument("--id", type=identifier)
    parser.add_argument("--all", action="store_true", help="clear open requests from every sender")
    output.add_flags(parser)
    return parser


ALLOWED = {
    "type": {"sender", "emoji", "message", "details", "fact", "attach", "choice", "value", "link", "project",
             "block", "timeout"},
    "wait": {"timeout"},
    "answer": {"choice", "text"},
    "clear": {"id", "sender", "all"},
}


def check(parser, args):
    action = next(name for name in ("type", "get", "wait", "answer", "clear", "list", "status", "hook", "deliver")
                  if getattr(args, name))
    for option in ("sender", "emoji", "message", "details", "fact", "attach", "choice", "value", "link", "project",
                   "block", "timeout", "text", "id", "all"):
        if getattr(args, option) not in (None, False) and option not in ALLOWED.get(action, ()):
            parser.error(f"--{'file or --chart' if option == 'attach' else option} does not go with --{action}")
    if action == "type":
        if args.block and args.type != "question":
            parser.error("--block only goes with --type question")
        if args.timeout and not args.block:
            parser.error("--timeout needs --block or --wait")
        for option in ("sender", "emoji"):
            if not getattr(args, option):
                parser.error(f"--{option} is always needed" + (", such as --emoji 🚀" if option == "emoji" else ""))
        if args.type in NEEDS_MESSAGE and not args.message:
            parser.error(f"--type {args.type} needs --message")
        if args.type not in NEEDS_MESSAGE and (args.details or args.fact or args.attach or args.link):
            parser.error(f"--type {args.type} only lights the lamp, so it takes no details, facts, files or links")
        if args.message == args.details == "-":
            parser.error("only one of --message and --details can read stdin")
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
    if action == "answer" and args.choice and (len(args.choice) != 1 or not re.fullmatch("[1-6]", args.choice[0])):
        parser.error("--choice is the number of the answer, from 1 to 6")
    if action == "clear" and sum(map(bool, (args.id, args.sender, args.all))) != 1:
        parser.error("clear with one of --id, --sender or --all")
    return action


def plain(text):
    """Build output comes with colours and other control characters, which the server refuses."""
    text = re.sub("\x1b(?:\\[[0-?]*[ -/]*[@-~]|\\][^\x07\x1b]*(?:\x07|\x1b\\\\)?)", "", text)
    text = re.sub("[\x00-\x08\x0b-\x1f\x7f-\x9f]", "", text)
    return text.encode("utf-8", "replace").decode()


def read_details(parser, path):
    try:
        text = sys.stdin.buffer.read() if path == "-" else Path(path).read_bytes()
        text = plain(text.decode("utf-8-sig")).strip("\n")
    except OSError as error:
        parser.error(f"--details: {error.strerror}: {path}")
    except UnicodeDecodeError:
        parser.error("--details must be UTF-8 text")
    if not text.strip() or len(text) > DETAILS:
        parser.error(f"--details must have 1 to {DETAILS} characters; attach a longer text with --file")
    return text


def read_facts(parser, facts):
    found = []
    for fact in facts or ():
        label, _, value = (part.strip() for part in fact.partition("="))
        if not (0 < len(label) <= 64 and 0 < len(value) <= 500 and (label + value).isprintable()):
            parser.error("write each fact on one line as LABEL=VALUE, up to 64 and 500 characters")
        found.append({"label": label, "value": value})
    if len(found) > FACTS:
        parser.error(f"give up to {FACTS} facts")
    return found


def read_links(parser, links):
    found = []
    for url, *title in links or ():
        try:
            found.append({"url": link(url), **({"title": title[0].strip()} if title else {})})
        except argparse.ArgumentTypeError as error:
            parser.error(f"--link: {error}")
        if len(title) > 1 or title and not (0 < len(title[0].strip()) <= 100 and title[0].isprintable()):
            parser.error("--link takes a URL and a title on one line of up to 100 characters; quote the title")
    if len(found) > LINKS:
        parser.error(f"give up to {LINKS} links")
    return found


def no_constant(name):
    raise ValueError(f"{name} is not a number")


def read_attachments(parser, attach):
    found, names, size = [], set(), 0
    for kind, given, *caption in attach or ():
        named = re.fullmatch("([a-z0-9][a-z0-9-]{0,31})=(.+)", given)
        name, path = (named[1], Path(named[2])) if named and not Path(given).exists() else (None, Path(given))
        with contextlib.suppress(RuntimeError):
            path = path.expanduser()
        if not path.is_file():
            parser.error(f"--{kind}: no such file: {path}")
        if caption and not (0 < len(caption[0].strip()) <= 200 and caption[0].isprintable()):
            parser.error("keep a caption on one line of up to 200 characters")
        if name in names:
            parser.error(f"two attachments are called {name}")
        if not name:
            base = re.sub("[^a-z0-9]+", "-", path.stem.lower()).strip("-")[:28].strip("-") or kind
            name = next(n for n in (base, *(f"{base}-{i}" for i in range(2, 99))) if n not in names)
        names.add(name)
        entry = {"name": name, **({"caption": caption[0].strip()} if caption else {})}
        limit = REQUEST_SIZE if kind == "chart" else FILE_SIZE
        try:
            with open(path, "rb") as opened:
                length = os.fstat(opened.fileno()).st_size
                if not 0 < length <= limit:
                    parser.error(f"{path.name} is empty or larger than {limit // 2**10} KiB")
                if kind == "chart":
                    chart = json.loads(opened.read(), parse_constant=no_constant)
        except OSError as error:
            parser.error(f"--{kind}: {error.strerror}: {path}")
        except ValueError as error:
            parser.error(f"--chart: {path.name} is not valid JSON: {error}")
        if kind == "chart":
            if not (isinstance(chart, dict) and set(chart) == {"type", "props"} and isinstance(chart["props"], dict)):
                parser.error(f'--chart: {path.name} must be {{"type": "BarChart", "props": {{...}}}}')
            found.append({"kind": "chart", **entry, "chart": chart})
        else:
            size += length
            shown = " ".join(plain(path.name).split())[-200:] or "file"
            found.append({**entry, "path": str(path.resolve()), "filename": shown})
    charts = sum(entry.get("kind") == "chart" for entry in found)
    if charts > CHARTS or len(found) - charts > FILES or size > ALL_FILES_SIZE:
        parser.error(f"attach up to {CHARTS} charts and {FILES} files. {TOO_LARGE}")
    return found


def check_places(parser, details, attached):
    """A name in the details that nothing has is a mistake the caller can still fix."""
    have = {("chart" if entry.get("kind") == "chart" else "file", entry["name"]) for entry in attached}
    shown = []
    places(details, lambda found: shown.append((found["kind"], found["name"])) or "!")
    for kind, name in shown:
        if (kind, name) not in have:
            parser.error(f"the details show {kind}:{name}, but no --{kind} is called that; have: "
                         + (", ".join(sorted(":".join(one) for one in have)) or "none"))


def send(parser, args):
    message = sys.stdin.buffer.read().decode("utf-8") if args.message == "-" else args.message
    if message is not None:
        message = plain(message).strip()
        if not message or len(message) > MESSAGE:
            parser.error(f"the message must have 1 to {MESSAGE} characters; put the rest in --details")
    details = read_details(parser, args.details) if args.details is not None else None
    attached = read_attachments(parser, args.attach)
    check_places(parser, details or "", attached)
    ident = str(uuid.uuid4())
    host, project = place()
    source = {"type": args.type, "name": args.sender, "emoji": args.emoji, "host": host,
              "project": args.project or project}
    fields = {"body": message, "choices": args.choice, "value": args.value, "details": details,
              "facts": read_facts(parser, args.fact), "links": read_links(parser, args.link), "files": attached}
    try:
        body = pack(ident, source, fields)
    except (OSError, ValueError) as error:
        return fail(f"not sent: {error}", REFUSED if isinstance(error, ValueError) else 1)
    if args.type not in ("question", "info"):
        # The server ends these when something newer arrives, so there is no point in sending them now.
        over = MOMENTARY | {"attention"}
        withdraw(lambda item: item["sender"] == args.sender and item["type"] in over, replacing=True)
    post(body)
    if args.block:
        print(ident, file=sys.stderr, flush=True)
        return wait(ident, args.timeout)
    emit({"id": ident}, f"{output.paint('Queued', 'ok')} {output.paint(ident, 'value')}")
    return 0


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


def outcome(item):
    """Success means an answer the caller can inspect, never permission to act."""
    if item["state"] != "answered":
        return SETTLED.get(item["state"], NO_ANSWER)
    answer = item.get("answer")
    if not isinstance(answer, dict) or not isinstance(answer.get("text"), str) or not answer["text"].strip():
        return NO_ANSWER
    choice = answer.get("choice")
    if choice is not None:
        choices = item.get("choices")
        if (type(choice) is not int or not isinstance(choices, list) or not 1 <= choice <= len(choices) <= 6
                or choices[choice - 1] != answer["text"]):
            return NO_ANSWER
    return 0


def read_notice(ident, chunk=0, deadline=None):
    withdrawn = load(WITHDRAWN / f"{ident}.json")
    cleared = {"id": ident, "state": "cleared", "answer": None}
    if withdrawn == "unsent":
        return 0, cleared, ""
    path = f"/{ident}" + (f"?wait={chunk}" if chunk else "")
    code, item, error = ask_server("GET", path, wait=chunk, deadline=deadline)
    if withdrawn and code == REFUSED and item == "notification_not_found":
        return 0, cleared, ""
    return code, item, error


@contextlib.contextmanager
def limit_read(seconds):
    """A socket timeout resets on every read. Bound the whole request, including lookup."""
    if math.isinf(seconds):
        yield
        return

    def interrupt(*_):
        raise TimeoutError

    previous = signal.signal(signal.SIGALRM, interrupt)
    try:
        signal.setitimer(signal.ITIMER_REAL, seconds)
        yield
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)


def wait(ident, seconds):
    """Follow a notice. Ctrl+C ends only the wait: nothing is cleared or resent, and the ID resumes it."""
    try:
        return follow(ident, seconds)
    except KeyboardInterrupt:
        return fail(f"interrupted. Wait interrupted. To continue, resume with notify --wait {ident}", 130)


def follow(ident, seconds):
    end = time.monotonic() + seconds if seconds is not None else float("inf")
    retry = 1
    while True:
        queued = any(item["id"] == ident for _, item in pending())
        if reason := refusal(ident):
            return fail(f"not delivered: {reason}", REFUSED)
        left = end - time.monotonic()
        if left <= 0:
            show({"id": ident, "state": "queued" if queued else "timed_out", "timedOut": True, "answer": None})
            print("notify: " + (output.paint("wait timed out", "warn", stream=sys.stderr) if MODE["human"] else "wait timed out")
                  + f". Resume with notify --wait {ident}", file=sys.stderr)
            return STILL_WAITING
        if queued:
            time.sleep(min(0.25, left))
            continue
        # The server takes whole seconds. Include the last fraction in the poll.
        chunk = math.ceil(min(WAIT_CHUNK, left))
        try:
            with limit_read(left):
                code, item, error = read_notice(ident, chunk, end)
        except TimeoutError:
            continue
        if time.monotonic() >= end:
            continue
        if code == 0 and item["state"] != "open":
            show(item)
            return outcome(item)
        if code == REFUSED:
            return fail(error, REFUSED)
        if code == 0:
            retry = 1
        time.sleep(max(0, min(retry, end - time.monotonic())))
        retry = min(5, retry * 2)


MODE = {"human": False}
STATES = {"queued": ("Queued", "warn"), "sent": ("Sent", "ok"), "open": ("Waiting for an answer", "warn"),
          "answered": ("Answered", "ok"), "cleared": ("Cleared", "muted"), "replaced": ("Replaced", "muted"),
          "expired": ("Expired", "warn"), "timed_out": ("Timed out", "error")}
PHONES = {"accepted": ("accepted by Apple", "ok"), "muted": ("muted by the user", "muted"), "disabled": ("turned off", "muted"),
          "no_devices": ("no device is paired", "warn"), "unavailable": ("Apple is unavailable", "warn"),
          "partial_or_failed": ("partly or not delivered", "error"), "unknown": ("unknown", "muted"), "not_sent": ("not sent", "muted")}


def emit(data, text=None):
    """One JSON value on stdout, or the readable text for a person."""
    output.emit(data, human=MODE["human"], text=text)


def fail(text, code):
    """An error as {"error": ...} on stdout, or a line on stderr for a person. The caller exits with the code."""
    text = " ".join(str(text).split())
    output.emit({"error": text}, human=MODE["human"], error=True, text=output.paint(f"notify: {text}", "error", stream=sys.stderr))
    return code


def lines_of(text, role="value"):
    return [output.paint(line, role) for line in str(text).split("\n")]


def describe_notice(item):
    """A notice as a person reads it: its state, what it says, the choices and the answer, the facts and the links."""
    state = str(item.get("state"))
    word, role = STATES.get(state, (state, "value"))
    shown = {"id", "state", "answer", "choices", "facts", "links", "body", "message", "phone", "push", "timedOut"}
    out = [f"{output.paint(word, role)}  {output.paint(item.get('id') or '', 'muted')}"]
    if item.get("body") or item.get("message"):
        out += lines_of(item.get("body") or item.get("message"))
    answer = item.get("answer") if isinstance(item.get("answer"), dict) else {}
    choices = item.get("choices") if isinstance(item.get("choices"), list) else []
    if choices:
        out.append(output.paint("Choices", "heading"))
        out += [f"  {output.paint(str(number) + '.', 'label')} "
                + output.paint(choice, "ok" if answer.get("choice") == number else "value") for number, choice in enumerate(choices, 1)]
    if answer:
        number = f"{answer['choice']}. " if answer.get("choice") else ""
        out.append(f"{output.paint('Answer', 'label')}: {output.paint(number + str(answer.get('text', '')), 'ok')}")
    phone = item["phone"] if item.get("phone") is not None else item.get("push")
    if phone is not None:
        words, tone = PHONES.get(phone, (str(phone), "value")) if isinstance(phone, str) else (str(phone), "value")
        out.append(f"{output.paint('Phone', 'label')}: {output.paint(words, tone)}")
    facts = [fact for fact in item.get("facts") or () if isinstance(fact, dict)]
    if facts:
        out.append(output.paint("Facts", "heading"))
        out += [f"  {output.paint(fact.get('label', ''), 'label')}: {output.paint(fact.get('value', ''), 'value')}" for fact in facts]
    links = [link_ for link_ in item.get("links") or () if isinstance(link_, dict)]
    if links:
        out.append(output.paint("Links", "heading"))
        out += [f"  {output.paint(link_.get('url', ''), 'value')}" + (f" {output.paint(link_['title'], 'muted')}" if link_.get("title") else "")
                for link_ in links]
    rest = {key: value for key, value in item.items() if key not in shown}
    if item.get("timedOut"):
        rest["timedOut"] = True
    if rest:
        out.append(output.render(rest))
    return "\n".join(out)


def readable(value):
    """What a person reads of any answer: notices in full, anything else in the generic way."""
    if isinstance(value, dict) and "state" in value:
        return describe_notice(value)
    if isinstance(value, list) and value and all(isinstance(entry, dict) and "state" in entry for entry in value):
        return "\n\n".join(map(describe_notice, value))
    if isinstance(value, list) and not value:
        return output.paint("Nothing is open.", "muted")
    return output.render(value)


def show(value):
    emit(value, readable(value) if MODE["human"] else None)


def relay(method, path="", body=None):
    """Make a request and show what it says."""
    return report(*ask_server(method, path, body))


def report(code, value, error):
    if code == 0:
        show(value)
        return 0
    return fail(error, code)


def describe_status(data):
    waiting = data["to_deliver"]
    out = [f"{output.paint('To deliver', 'label')}: {output.paint(waiting, 'warn' if waiting else 'ok')}"]
    if data.get("problem"):
        out.append(f"{output.paint('Last problem', 'label')}: {output.paint(data['problem'], 'error')}")
    for failure in data.get("clear_failed", ()):
        out.append(f"{output.paint('Clear failed', 'label')}: {output.paint(failure.get('reason', ''), 'error')} "
                   + output.paint(json.dumps(failure.get("target"), ensure_ascii=False), "muted"))
    if "server" in data:
        out += [output.paint("Server", "heading"), output.render(data["server"], indent=1)]
    if data.get("error"):
        out.append(f"{output.paint('Server', 'label')}: {output.paint('NOT REACHED - ' + data['error'], 'error')}")
    return "\n".join(out)


def status():
    """One object for the queue, its problems and the server, also when the server can't be asked."""
    data = {"to_deliver": len(pending())}
    if problem := load(PROBLEM):
        data["problem"] = str(problem)
    forget_old(CLEAR_FAILURES, LIFE)
    failures = [failure for failure in map(load, sorted(CLEAR_FAILURES.glob("*.json"))) if failure]
    if failures:
        data["clear_failed"] = failures
    code, server_data, error = ask_server("GET", "/status")
    if code == 0:
        data["server"] = server_data
    else:
        data["error"] = " ".join(str(error).split())
    emit(data, describe_status(data) if MODE["human"] else None)
    if MODE["human"] and code:
        print(output.paint(f"notify: {data['error']}", "error", stream=sys.stderr), file=sys.stderr)
    return code


def main():
    if [word for word in sys.argv[1:] if word not in ("--json", "--human")] == ["--skill"]:
        print((Path(__file__).resolve().parents[1] / ".agents/skills/notify/SKILL.md").read_text(encoding="utf-8"), end="")
        return 0
    MODE["human"] = output.requested(sys.argv[1:])
    parser = build_parser()
    try:
        return run(parser)
    except output.UsageError as error:
        return fail(error, 2)


def run(parser):
    args = parser.parse_args()
    MODE["human"] = output.human(args)
    if args.skill:
        parser.error("use --skill on its own")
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
        return fail("NOTIFY_SERVER is not set. Add it to ~/.zshenv.local.", 1)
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
            return fail(f"not delivered: {reason}", REFUSED)
        if any(item["id"] == args.get for _, item in pending()):
            return show({"id": args.get, "state": "queued"})
        return report(*read_notice(args.get))
    if action == "wait":
        return wait(args.wait, args.timeout or 300)
    if action == "answer":
        given = {"choice": int(args.choice[0])} if args.choice else {"answer": args.text.strip()}
        return relay("PUT", f"/{args.answer}", {"state": "answered", **given})
    if action == "clear":
        forget_old(WITHDRAWN, LIFE)
        # What failed or succeeded is still news, so it goes out all the same.
        removed = withdraw(lambda item: item["type"] in MOMENTARY | {"question", "attention"} and
                           (args.all or item["id"] == args.id or item["sender"] == args.sender))
        if args.id:
            clear(args.id, withdrawn=args.id in removed)
            return emit({"id": args.id}, f"{output.paint('Clearing', 'ok')} {output.paint(args.id, 'value')}")
        # With an ID of its own, so that a second try can't end what was asked in the meantime.
        which = {"all": True} if args.all else {"sender": args.sender}
        queue("POST", "/clear", {"requestId": str(uuid.uuid4()), **which})
        return emit(which, f"{output.paint('Clearing', 'ok')} " + output.paint("everything" if args.all else args.sender, "value"))
    if action == "list":
        return relay("GET")
    return status()


if __name__ == "__main__":
    sys.exit(main())
