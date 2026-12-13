"""Project delivery reminders. The authority owns deadlines and the durable per-block inbox."""
import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from datetime import datetime

from task_values import fail, number
from coordination import find, watcher
from transport import BLOCK, alias

OPTIONS = {"remind": {"project", "due", "delay", "description"},
           "reminders": {"project", "limit", "cursor"}, "cancel_reminder": {"id"}}
ROOT = Path(__file__).resolve().parent


def deadline(args):
    if ("due" in args) == ("delay" in args):
        fail("Specify either an ISO 8601 due time with timezone or a delay in seconds")
    if "delay" in args:
        delay = args["delay"]
        if type(delay) is not int or not 0 <= delay <= 315360000:
            fail("delay must be between zero and ten years in seconds")
        return int(time.time()) + delay
    try:
        stamp = datetime.fromisoformat(args["due"].replace("Z", "+00:00"))
        if stamp.tzinfo is None:
            raise ValueError
        return int(stamp.timestamp())
    except (ValueError, AttributeError, OverflowError, OSError):
        fail("due must be an ISO 8601 date and time including its timezone")


def run(t, op, args):
    rows = t.db.state["reminders"]
    if op == "cancel_reminder":
        row = find(rows, id=number(args.get("id"), "id"))
        if row is None:
            fail("Unknown reminder")
        if row["status"] == "sent":
            fail("Reminder already sent")
        if row["status"] == "scheduled":
            project = t.item(row["project"], {"project"})
            row["status"] = "cancelled"
            t.log(project, "reminder cancelled", {"reminder": [row["id"], None]})
        return {"id": row["id"], "status": "cancelled"}
    project = t.item(args.get("project"), {"project"})
    if op == "reminders":
        page = t.page((r for r in rows if r["project"] == project["id"]), args)
        for row in page["items"]:
            statuses = [d["status"] for d in t.db.state["reminder_deliveries"] if d["event"] == row["event"]]
            row.update(recipients=len(statuses), queued=statuses.count("queued"))
        return page
    due = deadline(args)
    message = args.get("description")
    if not isinstance(message, str) or not message.strip() or len(message) > 4000:
        fail("description must contain 1 to 4000 characters")
    message = message.strip()
    rid = max((r["id"] for r in rows), default=0) + 1
    rows.append(dict(id=rid, project=project["id"], due=due, description=message, block_id=t.block,
                     agent=t.agent, pane_name=t.pane_name, status="scheduled", event=None))
    t.log(project, "reminder scheduled", {"reminder": [None, rid], "due": [None, due], "description": [None, message]})
    return {"id": rid, "due": due, "status": "scheduled"}


def publish(db, now):
    from store import Tracker
    with db.transaction(write=True):
        due = sorted((r for r in db.state["reminders"] if r["status"] == "scheduled" and r["due"] <= now),
                     key=lambda r: (r["due"], r["id"]))
        for row in due[:32]:
            t = Tracker(db, row["block_id"], row["agent"], row["pane_name"])
            project = t.item(row["project"], {"project"})
            event = t.log(project, "delivery reminder", {"reminder": [None, row["id"]],
                          "description": [None, row["description"]], "due": [None, row["due"]]})
            row.update(status="sent", event=event)
            for block in sorted({e["block_id"] for e in db.events.values() if e["project"] == project["id"]}):
                db.state["reminder_deliveries"].append(dict(event=event, block_id=block, status="pending"))
                watcher(Tracker(db, block), create=True)


def rex_binary():
    return shutil.which("rex") or next((str(p / "rex") for p in (
        Path.home() / ".local/bin", Path("/opt/homebrew/bin"), Path("/usr/local/bin"))
        if os.access(p / "rex", os.X_OK)), "rex")


def notify(block, message):
    bare, sep, host = block.partition("@")
    if not BLOCK.fullmatch(bare):
        return False
    try:
        if sep:
            # Use the board account's private SSH config, including its jump hosts.
            from participant import settings, ssh
            command = ('export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"; '
                       f'exec rex do -b {bare} task_message --args - --json')
            reply = ssh(alias(host), command, {"message": message}, config=settings(), timeout=9)
            return reply.get("queued") is True
        result = subprocess.run([rex_binary(), "do", "-b", bare, "task_message", "--args", "-", "--json"],
                                input=json.dumps({"message": message}), text=True, capture_output=True, timeout=9)
        return result.returncode == 0 and json.loads(result.stdout).get("queued") is True
    except (ValueError, OSError, subprocess.TimeoutExpired, AttributeError):
        return False


def tick(db, send=notify):
    publish(db, int(time.time()))
    with db.transaction(write=True):
        pending = sorted((d for d in db.state["reminder_deliveries"] if d["status"] == "pending"),
                         key=lambda d: (d["event"], d["block_id"]))
        rows = []
        for delivery in pending[:4]:
            row = find(db.state["reminders"], event=delivery["event"])
            title = db.items[row["project"]]["title"]
            rows.append(dict(row, title=title, sender=row["block_id"], block_id=delivery["block_id"]))
            delivery["status"] = "inbox"

    def dispatch(row):
        message = (f"[Tasks reminder #{row['id']} · {row['agent']} {row['sender']}] "
                   f"Project #{row['project']} {row['title']}\n{row['description']}")
        return send(row["block_id"], message)

    if rows:
        with ThreadPoolExecutor(max_workers=len(rows)) as pool:
            for row, queued in zip(rows, pool.map(dispatch, rows)):
                if queued:
                    with db.transaction(write=True):
                        delivery = find(db.state["reminder_deliveries"], event=row["event"], block_id=row["block_id"])
                        delivery["status"] = "queued"
    return next_wake(db)


def next_wake(db):
    # The reminder schedule and delivery receipts live in this one atomically
    # published document. Polling the clock needn't scan the entire hierarchy.
    state_file = db.safe(".board.json")
    try:
        state = json.loads(state_file.read_text())
    except FileNotFoundError:
        return None
    if any(d["status"] == "pending" for d in state["reminder_deliveries"]):
        return 0
    due = min((r["due"] for r in state["reminders"] if r["status"] == "scheduled"), default=None)
    return None if due is None else max(0, min(300, due - int(time.time())))


def ensure_clock(db, schedule_changed=False):
    pending = next_wake(db) is not None
    if not pending and not schedule_changed:
        return
    database = db.path
    path = db.safe(".clock")
    if not pending and not path.exists():
        return
    with path.open("a+") as lock:
        if schedule_changed:
            # Wake the timer when a writer changes a deadline.
            lock.truncate(0)
            lock.write(str(time.time_ns()))
            lock.flush()
        if not pending:
            return
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        subprocess.Popen([sys.executable, __file__, "--clock", str(lock.fileno()), str(database)],
                         pass_fds=(lock.fileno(),), start_new_session=True, stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def clock(db, fd):
    database = db.path
    while True:
        try:
            subprocess.run([rex_binary(), "do", str(ROOT / "reminder_timer.lua"), "--fail-fast", "--args",
                            json.dumps({"python": sys.executable, "script": __file__, "database": str(database),
                                        "signal": str(db.safe(".clock"))})],
                           check=True)
        except (OSError, subprocess.CalledProcessError):
            # Headless or restarting Rex: publish to Inbox even while direct delivery is unavailable.
            delay = tick(db)
            if delay is not None:
                time.sleep(max(1, min(delay, 5)))
                continue
        # A writer may have added work just as the last native timer stopped.
        fcntl.flock(fd, fcntl.LOCK_UN)
        if next_wake(db) is None:
            return
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return


if __name__ == "__main__":
    from store import connect
    if sys.argv[1] == "--tick":
        with closing(connect(Path(sys.argv[2]))) as database:
            print(json.dumps({"delay": tick(database)}))
    elif sys.argv[1] == "--clock":
        with closing(connect(Path(sys.argv[3]))) as database:
            clock(database, int(sys.argv[2]))
