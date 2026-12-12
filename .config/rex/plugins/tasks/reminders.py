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
    if op == "cancel_reminder":
        row = t.db.execute("SELECT * FROM reminders WHERE id=?", (number(args.get("id"), "id"),)).fetchone()
        if row is None:
            fail("Unknown reminder")
        if row["status"] == "sent":
            fail("Reminder already sent")
        if row["status"] == "scheduled":
            project = t.item(row["project"], {"project"})
            t.db.execute("UPDATE reminders SET status='cancelled' WHERE id=?", (row["id"],))
            t.log(project, "reminder cancelled", {"reminder": [row["id"], None]})
        return {"id": row["id"], "status": "cancelled"}
    project = t.item(args.get("project"), {"project"})
    if op == "reminders":
        return t.page("""SELECT r.*, (SELECT count(*) FROM reminder_deliveries d
            WHERE d.event=r.event) AS recipients, (SELECT count(*) FROM reminder_deliveries d
            WHERE d.event=r.event AND status='queued') AS queued
            FROM reminders r WHERE project=?""", [project["id"]], "r.id", args)
    due = deadline(args)
    message = args.get("description")
    if not isinstance(message, str) or not message.strip() or len(message) > 4000:
        fail("description must contain 1 to 4000 characters")
    message = message.strip()
    row = t.db.execute("""INSERT INTO reminders(project,due,description,block_id,agent,pane_name)
        VALUES(?,?,?,?,?,?)""", (project["id"], due, message, t.block, t.agent, t.pane_name))
    t.log(project, "reminder scheduled", {"reminder": [None, row.lastrowid],
                                          "due": [None, due], "description": [None, message]})
    return {"id": row.lastrowid, "due": due, "status": "scheduled"}


def publish(db, now):
    from store import Tracker
    with db:
        db.execute("BEGIN IMMEDIATE")
        for row in db.execute("""SELECT * FROM reminders WHERE status='scheduled' AND due<=?
                                 ORDER BY due,id LIMIT 32""", (now,)).fetchall():
            t = Tracker(db, row["block_id"], row["agent"], row["pane_name"])
            project = t.item(row["project"], {"project"})
            event = t.log(project, "delivery reminder", {"reminder": [None, row["id"]],
                          "description": [None, row["description"]], "due": [None, row["due"]]})
            db.execute("UPDATE reminders SET status='sent',event=? WHERE id=?", (event, row["id"]))
            db.execute("""INSERT INTO reminder_deliveries(event,block_id)
                SELECT DISTINCT ?,block_id FROM events WHERE project=?""", (event, project["id"]))
            db.execute("""INSERT OR IGNORE INTO watchers(block_id)
                SELECT block_id FROM reminder_deliveries WHERE event=?""", (event,))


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
    with db:
        db.execute("BEGIN IMMEDIATE")
        rows = db.execute("""SELECT d.event,d.block_id,r.description,r.id,r.project,p.title,
                r.agent,r.block_id AS sender FROM reminder_deliveries d
            JOIN reminders r ON r.event=d.event JOIN items p ON p.id=r.project
            WHERE d.status='pending' ORDER BY d.event,d.block_id LIMIT 4""").fetchall()
        # The Inbox is durable. Reserve queue attempts before contacting agents to avoid resends after a crash.
        db.executemany("UPDATE reminder_deliveries SET status='inbox' WHERE event=? AND block_id=?",
                       [(r["event"], r["block_id"]) for r in rows])

    def dispatch(row):
        message = (f"[Tasks reminder #{row['id']} · {row['agent']} {row['sender']}] "
                   f"Project #{row['project']} {row['title']}\n{row['description']}")
        return send(row["block_id"], message)

    if rows:
        with ThreadPoolExecutor(max_workers=len(rows)) as pool:
            for row, queued in zip(rows, pool.map(dispatch, rows)):
                if queued:
                    db.execute("UPDATE reminder_deliveries SET status='queued' WHERE event=? AND block_id=?",
                               (row["event"], row["block_id"]))
    return next_wake(db)


def next_wake(db):
    if db.execute("SELECT 1 FROM reminder_deliveries WHERE status='pending' LIMIT 1").fetchone():
        return 0
    due = db.execute("SELECT min(due) FROM reminders WHERE status='scheduled'").fetchone()[0]
    return None if due is None else max(0, min(300, due - int(time.time())))


def ensure_clock(db, schedule_changed=False):
    pending = next_wake(db) is not None
    if not pending and not schedule_changed:
        return
    database = Path(db.execute("PRAGMA database_list").fetchone()[2])
    path = database.with_suffix(".clock")
    if not pending and not path.exists():
        return
    with path.open("a+") as lock:
        if schedule_changed:
            # A cheap wake hint. SQLite remains authoritative across concurrent writes and restarts.
            lock.truncate(0)
            lock.write(str(time.time_ns()))
            lock.flush()
        if not pending:
            return
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        subprocess.Popen([sys.executable, __file__, "--clock", str(lock.fileno())],
                         pass_fds=(lock.fileno(),), start_new_session=True, stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def clock(db, fd):
    state = str(Path(db.execute("PRAGMA database_list").fetchone()[2]).parents[1])
    while True:
        try:
            subprocess.run([rex_binary(), "do", str(ROOT / "reminder_timer.lua"), "--fail-fast", "--args",
                            json.dumps({"python": sys.executable, "script": __file__, "state": state,
                                        "signal": str(Path(state) / "rex/tasks.clock")})],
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
        os.environ["XDG_STATE_HOME"] = sys.argv[2]
        with closing(connect()) as database:
            print(json.dumps({"delay": tick(database)}))
    elif sys.argv[1] == "--clock":
        with closing(connect()) as database:
            clock(database, int(sys.argv[2]))
