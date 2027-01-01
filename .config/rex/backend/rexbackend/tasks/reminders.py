"""Project deadlines live on the board authority, independently of open viewers.

One clock per board serves all its projects, with their time limits
(timeouts.py). It runs under an exclusive flock(2) on .tasks/.clock-2 in a
detached process, sleeps until the next deadline or a change of .clock, and
delivers what is due through the inbox and to the agents. Clocks from before
time limits hold .clock instead. One can run beside this clock until it
retires: both mark a delivery under the board lock before they send it.
"""
import fcntl
import os
import re
import sys
import time

from . import coordination, inquiries, jsonx, scheduling, system, team, timeouts
from .values import fail, first, is_int, number, trim

LEAD_INTERVAL = 600
HOLD_INTERVAL = 30
HOLD_RETRIES = 20
LOCK = "/.clock-2"
# After a failed tick the clock waits this long, twice as long each time up to the most, and gives up at last.
PAUSE, LONGEST_PAUSE, FAILURES = 5, 300, 20


def review_needs_handoff(t, group, task, after, through):
    """Only unacknowledged reviews in this check's event range can prompt a handoff."""
    position, _ = coordination.find(t.db.state.get("project_read_positions") or [], "project", group["project"],
                                    "block_id", t.block)
    seen = max(coordination.watch_state(t)[0], (position or {}).get("acknowledged", 0), after)
    return any(seen < t.db.items.get(r["comment"], {}).get("version", 0) <= through for r in team.reviews(group, task))


def needs_lead_check(db, lead, tasks, retry=None):
    from . import engine
    project = lead["project"]
    if project not in db.items or db.items[project].get("deleted"):
        return False
    t = engine.actor(db, lead["block_id"], "", "")
    group = team.policy(t, project)
    checked = lead.get("checked_through", 0)
    if retry:
        # A draft can delay a handoff, but must never accelerate an unrelated check.
        return group and any(task["effective_status"] == "in review" and not team.missing_reviews(group, task)
                             and review_needs_handoff(t, group, task, retry["after"], checked)
                             for task in tasks.values())
    if group:
        if any(m["role"] == "pending" for m in group["members"]):
            return True
        for question in group["questions"]:
            task = tasks.get(question["task"])
            if task and task.get("decision_question") != question["id"]:
                return True
    todo = False
    for task in tasks.values():
        state = task["effective_status"]
        if state == "todo":
            todo = True
        elif state == "in review" and group:
            if team.missing_reviews(group, task) or review_needs_handoff(t, group, task, checked, db.revision):
                return True
        elif state in scheduling.ACTIVE and task["owner_block"] != t.block:
            return True
    # The lead can dispatch work even when personally holding a claim.
    return todo and bool(scheduling.ready_rows(t, {"project": project}, 1, public=True))


def schedule_leads(db):
    """Keep one deadline per coordinator with work to coordinate."""
    leads = db.state.get("coordinators") or []
    if not leads and not db.state.get("lead_notices"):
        return
    tasks = {row["project"]: {} for row in leads + (db.state.get("lead_notices") or [])}
    for item in db.items.values():
        if item.get("kind") == "task" and not item.get("deleted") and item["project"] in tasks:
            tasks[item["project"]][item["id"]] = item
    for row in leads:
        valid = system.block(row["block_id"].split("@")[0])
        work = tasks[row["project"]]
        if valid and needs_lead_check(db, row, work):
            row.setdefault("check_at", int(time.time()) + LEAD_INTERVAL)
        else:
            row.pop("check_at", None)
        retry = row.get("review_retry")
        if retry and not (valid and needs_lead_check(db, row, work, retry)):
            row.pop("review_retry")
    if db.state.get("lead_notices"):
        # A user answer still needs delivery when the lead is busy or is working alone.
        db.state["lead_notices"] = [
            n for n in db.state["lead_notices"] if n["project"] in tasks
            and (n.get("block_id") or lookup(leads, "project", n["project"]))
            and (tasks[n["project"]].get(n["task"], {}).get("status") in ("todo", "in progress")
                 or n.get("reply") and n["task"] in tasks[n["project"]])]


def lead_notice(db):
    """Claim before sending. Retries must never submit a message twice."""
    leads = db.state.get("coordinators") or []
    now = int(time.time())
    pending = db.state.get("lead_notices") or []
    for note in pending:
        if note.get("due", 0) > now:
            continue
        lead = lookup(leads, "project", note["project"]) or note
        if lead.get("block_id"):
            pending.remove(note)
            return {"block_id": lead["block_id"], "note": note, "key": ["decision", note["comment"]],
                    "message": "[Tasks · project #%d] %s on task #%d. Read comment #%d, %s" % (
                        note["project"], note.get("title", "User decision"), note["task"], note["comment"],
                        "then check the task." if note.get("reply") else
                        "then claim the task again to go on." if lead is note else
                        "check the handoff and resume when ready.")}
    for row in leads:
        due = row.get("check_at") is not None and row["check_at"] <= now
        retry = row.get("review_retry")
        if not due and not (retry and retry["due"] <= now):
            continue
        handoff = row.pop("review_retry", None)
        if due:
            # A new interval has its own reviews, even if the last retry is due too.
            handoff = {"after": row.get("checked_through", 0)}
            row["check_at"] = now + LEAD_INTERVAL
            row["checked_through"] = db.revision
        # A retry keeps its key, and the next interval has another.
        return {"block_id": row["block_id"], "project": row["project"], "handoff": handoff,
                "key": ["check", row["project"], row["checked_through"], row.get("check_at")],
                "checked_through": row["checked_through"],
                "message": "[Tasks · project #%d] Lead check-in. Check the other agents, open questions, "
                           "reviews and ready work. Redistribute tasks if needed. Respect user holds, "
                           "WIP and file ownership." % row["project"]}


def civil_days(y, m, d):
    """March-based Gregorian calendar, so OS local time and daylight saving
    never affect an explicitly zoned deadline."""
    if m <= 2:
        y -= 1
    era = y // 400
    year = y - era * 400
    month = m + (-3 if m > 2 else 9)
    return era * 146097 + year * 365 + year // 4 - year // 100 + (153 * month + 2) // 5 + d - 1 - 719468


def week_one(y):
    jan4 = civil_days(y, 1, 4)
    return jan4 - (jan4 + 3) % 7


def date_parts(text):
    match = re.match(r"(\d{4})-(\d{2})-(\d{2})(.*)$", text, re.S) or re.match(r"(\d{4})(\d{2})(\d{2})(.*)$", text, re.S)
    if match:
        y, m, d = int(match.group(1)), int(match.group(2)), int(match.group(3))
        if y < 1 or m < 1 or m > 12 or d < 1:
            return None, None
        days = civil_days(y, m, d)
        next_month = civil_days(y + 1, 1, 1) if m == 12 else civil_days(y, m + 1, 1)
        return (days, match.group(4)) if days < next_month else (None, None)
    match = re.match(r"(\d{4})-W(\d{2})-(\d)(.*)$", text, re.S) or re.match(r"(\d{4})W(\d{2})(\d)(.*)$", text, re.S)
    if match:
        y, week, day, rest = int(match.group(1)), int(match.group(2)), int(match.group(3)), match.group(4)
    else:
        match = re.match(r"(\d{4})-?W(\d{2})(.*)$", text, re.S)
        if not match:
            return None, None
        y, week, day, rest = int(match.group(1)), int(match.group(2)), 1, match.group(3)
    days = week_one(y) + 7 * (week - 1) + day - 1
    if y > 0 and week > 0 and 1 <= day <= 7 and days < week_one(y + 1):
        return days, rest
    return None, None


def time_parts(text):
    match = re.match(r"(.*?)[.,](\d+)$", text, re.S)
    fraction = ""
    if match:
        text, fraction = match.group(1), match.group(2)
    h = m = s = None
    if re.fullmatch(r"\d\d", text):
        h = text
    elif ":" in text:
        found = re.fullmatch(r"(\d\d):(\d\d):(\d\d)", text) or re.fullmatch(r"(\d\d):(\d\d)", text)
        if found:
            h, m, s = (list(found.groups()) + [None])[:3]
    else:
        found = re.fullmatch(r"(\d\d)(\d\d)(\d\d)", text) or re.fullmatch(r"(\d\d)(\d\d)", text)
        if found:
            h, m, s = (list(found.groups()) + [None])[:3]
    if h is None:
        return None, None
    h, m, s = int(h), int(m or 0), int(s or 0)
    if h > 23 or m > 59 or s > 59:
        return None, None
    micros = int((fraction + "000000")[:6])
    return (h * 60 + m) * 60 + s, micros


def timestamp(text):
    if not isinstance(text, str):
        return None
    days, rest = date_parts(text)
    if days is None or rest == "":
        return None
    rest = rest[1:]
    match = re.match(r"(.*?)([+-])(.+)$", rest, re.S)
    if match:
        clock, sign, zone = match.groups()
    else:
        found = re.match(r"(.*?)Z$", rest, re.S)
        if not found:
            return None
        clock, sign, zone = found.group(1), None, None
    seconds, micros = time_parts(clock)
    if seconds is None:
        return None
    epoch = days * 86400 + seconds
    if zone is not None:
        offset, fraction = time_parts(zone)
        if offset is None:
            return None
        multiplier = 1 if sign == "+" else -1
        epoch, micros = epoch - multiplier * offset, micros - multiplier * fraction
    # Match integer Unix timestamps, including truncation toward zero before 1970.
    epoch += micros // 1000000
    if epoch < 0 and micros % 1000000 != 0:
        epoch += 1
    return epoch


def deadline(args):
    if (args.get("due") is not None) == (args.get("delay") is not None):
        fail("Specify either an ISO 8601 due time with timezone or a delay in seconds")
    if args.get("delay") is not None:
        delay = args["delay"]
        if not is_int(delay) or delay < 0 or delay > 315360000:
            fail("delay must be between zero and ten years in seconds")
        return int(time.time()) + delay
    due = timestamp(args["due"])
    if due is None:
        fail("due must be an ISO 8601 date and time including its timezone")
    return due


def records(db):
    state = db.state
    if state.get("reminders") is None:
        state["reminders"] = []
    if state.get("reminder_deliveries") is None:
        state["reminder_deliveries"] = []
    return state["reminders"], state["reminder_deliveries"]


def lookup(rows, field, value):
    return next((row for row in rows if row.get(field) == value), None)


def run(t, op, args):
    rows, deliveries = records(t.db)
    if op == "cancel_reminder":
        row = lookup(rows, "id", number(args.get("id"), "id"))
        if row is None:
            fail("Unknown reminder")
        if row.get("status") == "sent":
            fail("Reminder already sent")
        if first(row.get("status"), "scheduled") == "scheduled":
            project = t.item(row.get("project"), {"project"})
            row["status"] = "cancelled"
            t.log(project, "reminder cancelled", {"reminder": [row["id"], None]})
        return {"id": row["id"], "status": "cancelled"}
    project = t.item(args.get("project"), {"project"})
    if op == "reminders":
        page = t.page([row for row in rows if row.get("project") == project["id"]], args)
        for index, r in enumerate(page["items"]):
            row = dict(r)
            row["pane_name"], row["event"] = first(row.get("pane_name"), ""), row.get("event")
            row["status"] = first(row.get("status"), "scheduled")
            row["recipients"], row["queued"] = 0, 0
            for d in deliveries:
                if d.get("event") == row["event"]:
                    row["recipients"] += 1
                    if d.get("status") == "queued":
                        row["queued"] += 1
            page["items"][index] = row
        return page
    if op != "remind":
        fail("Unknown reminder operation")
    due = deadline(args)
    message = args.get("description")
    if not isinstance(message, str) or len(message) > 4000 or trim(message) == "":
        fail("description must contain 1 to 4000 characters")
    message = trim(message)
    last = max([row["id"] for row in rows] + [t.db.state.get("reminder_floor", 0)])
    from .values import next_id
    reminder_id = next_id(last)
    rows.append({"id": reminder_id, "project": project["id"], "due": due, "description": message,
                 "block_id": t.block, "agent": t.agent, "pane_name": first(t.pane_name, ""), "pane_program": t.pane_program,
                 "status": "scheduled", "event": None})
    t.log(project, "reminder scheduled", {"reminder": [None, reminder_id], "due": [None, due],
                                          "description": [None, message]})
    return {"id": reminder_id, "due": due, "status": "scheduled"}


def publish(db, now):
    from . import engine
    from .values import events
    rows, deliveries = records(db)
    due = sorted((row for row in rows if first(row.get("status"), "scheduled") == "scheduled" and row["due"] <= now),
                 key=lambda row: (row["due"], row["id"]))
    for row in due[:32]:
        project = db.items.get(row.get("project"))
        deleted = project.get("deleted") if project else None
        if not project or deleted is True or (not isinstance(deleted, bool) and deleted == 1):
            row["status"] = "cancelled"
            continue
        t = engine.new(db, first(row.get("block_id"), ""), first(row.get("agent"), ""), first(row.get("pane_name"), ""),
                       row.get("pane_program"))
        description = first(row.get("description"), "")
        event = t.log(project, "delivery reminder", {"reminder": [None, row["id"]],
                                                     "description": [None, description], "due": [None, row["due"]]})
        row["status"], row["event"] = "sent", event
        blocks = sorted({e["block_id"] for e in events(db) if e.get("project") == project["id"]
                         and isinstance(e.get("block_id"), str) and e["block_id"] != ""})
        for block in blocks:
            deliveries.append({"event": event, "block_id": block, "status": "pending"})
            coordination.ensure_watcher(db, block)


def retry_time(delivery):
    """When a pending delivery may go out: at once, unless a draft held it."""
    return first(delivery.get("due"), 0)


def read_in_inbox(db, event, project, block):
    watcher = lookup(db.state.get("watchers") or [], "block_id", block)
    position, _ = coordination.find(db.state.get("project_read_positions") or [], "project", project, "block_id", block)
    return event <= max((row or {}).get("acknowledged") or 0 for row in (watcher, position))


def claim(db):
    # File edits can change the next recipient's work while the previous send runs.
    schedule_leads(db)
    timeouts.schedule(db)
    inquiries.schedule(db)
    notice = lead_notice(db) or timeouts.claim(db) or inquiries.claim(db)
    if notice:
        return notice
    rows, deliveries = records(db)
    found, now = None, int(time.time())
    for d in deliveries:
        if d.get("attempts") and d["status"] == "pending":
            row = lookup(rows, "event", d["event"])
            if not row or read_in_inbox(db, d["event"], row["project"], d["block_id"]):
                d["status"] = "inbox"
        if first(d.get("status"), "pending") == "pending" and retry_time(d) <= now and (
                found is None or d["event"] < found["event"]
                or (d["event"] == found["event"] and d["block_id"] < found["block_id"])):
            found = d
    if found is None:
        return None
    row = lookup(rows, "event", found["event"])
    if row is None:
        fail("Missing reminder for delivery")
    project = db.items.get(row.get("project"))
    message = "[Tasks reminder #%d · %s %s] Project #%d %s\n%s" % (
        row["id"], first(row.get("agent"), ""), first(row.get("block_id"), ""), row["project"],
        project.get("title") if project else "", first(row.get("description"), ""))
    # Commit the inbox receipt before contacting the pane. A lost queue response
    # cannot distinguish a closed connection from an already accepted message.
    found["status"] = "inbox"
    return {"event": found["event"], "block_id": found["block_id"], "message": message, "key": ["reminder", found["event"]]}


def lead_deadlines(state):
    leads = state.get("coordinators") or []
    deadlines = [lead["check_at"] for lead in leads if "check_at" in lead]
    deadlines.extend(lead["review_retry"]["due"] for lead in leads if "review_retry" in lead)
    deadlines.extend(n.get("due", 0) for n in state.get("lead_notices") or [])
    return deadlines


def deadlines(state):
    """Everything that a request can reschedule."""
    return lead_deadlines(state) + timeouts.deadlines(state) + inquiries.deadlines(state)


def next_wake(path):
    """Seconds until the board's next reminder work (0: deliveries pending),
    or None. Reads only the atomically replaced state file."""
    state_path = path + "/.board.json"
    if system.is_link(path) or system.is_link(state_path):
        fail("Unsafe Tasks board path")
    found = system.lstat(state_path)
    if found and not os.path.isfile(state_path):
        fail("Expected a Tasks state file")
    raw = system.read(state_path) if found else b"{}"
    state = jsonx.decode(raw if raw is not None else b"{}")
    if "timeouts" not in state and state.get("fingerprints"):
        return 0  # A board from before time limits
    retries = [retry_time(d) for d in state.get("reminder_deliveries") or []
               if first(d.get("status"), "pending") == "pending"]
    if 0 in retries:
        return 0
    due = min(deadlines(state) + retries, default=None)
    for row in state.get("reminders") or []:
        if first(row.get("status"), "scheduled") == "scheduled" and (due is None or row["due"] < due):
            due = row["due"]
    if due is not None:
        return min(300, max(0, due - int(time.time())))
    return None


def board_path(path):
    if not isinstance(path, str) or not path.startswith("/"):
        fail("Expected an absolute Tasks board path")
    return path.rstrip("/") or "/"


def tick(boardpath, send=None):
    from .files import transaction
    path = board_path(boardpath)

    def first_pass(db):
        publish(db, int(time.time()))
        timeouts.advance(db)
        return claim(db)
    delivery = transaction(path, True, first_pass)
    for attempt in range(1, 5):
        if not delivery:
            break
        try:
            if "inquiry" in delivery:
                queued = inquiries.send(path, delivery) if send is None else send(
                    delivery["inquiry"], delivery["message"], delivery["payload"])
            elif send is None:
                from .remote import notify
                queued = notify(delivery["block_id"], delivery["message"], [path, delivery["block_id"], delivery["key"]])
            else:
                queued = send(delivery["block_id"], delivery["message"])
            ok = True
        except Exception:
            ok, queued = False, None

        def settle(db, delivery=delivery, ok=ok, queued=queued, attempt=attempt):
            if "inquiry" in delivery:
                inquiries.settle(db, delivery, queued if ok else None)
                return claim(db) if attempt < 4 else None
            # A missing receipt is retried using the same Mesh message ID.
            note = delivery.get("note") or delivery.get("handoff")
            if queued == "held" and note and note.get("attempts", 0) < HOLD_RETRIES:
                note.update(due=int(time.time()) + HOLD_INTERVAL, attempts=note.get("attempts", 0) + 1)
                if "note" in delivery:
                    db.state.setdefault("lead_notices", []).append(note)
                else:
                    lead = lookup(db.state["coordinators"], "project", delivery["project"])
                    if (lead and lead["block_id"] == delivery["block_id"]
                            and lead.get("checked_through") == delivery["checked_through"]):
                        lead["review_retry"] = note
            if "timeout" in delivery:
                timeouts.settle(db, delivery, queued if ok else None)
            if ok and queued in (True, "held") and "event" in delivery:
                for d in db.state["reminder_deliveries"]:
                    if d.get("event") == delivery["event"] and d.get("block_id") == delivery["block_id"]:
                        if queued is True:
                            d["status"] = "queued"
                        elif d.get("attempts", 0) < HOLD_RETRIES:
                            d.update(status="pending", due=int(time.time()) + HOLD_INTERVAL,
                                     attempts=d.get("attempts", 0) + 1)
                        break
            if attempt < 4:
                return claim(db)
            return None
        delivery = transaction(path, True, settle)
    return next_wake(path)


def entry():
    """The argv prefix that runs this backend again: python3 <folder or .pyz>."""
    import rexbackend
    return [sys.executable or "python3", os.path.dirname(os.path.dirname(os.path.abspath(rexbackend.__file__)))]


def ensure_clock(boardpath, schedule_changed, outdated=False):
    """Starts the board's reminder clock unless one already runs; a changed
    schedule touches .clock, which wakes a running clock. Outdated time limits
    need a tick before the state says what is due."""
    path = board_path(boardpath)
    pending = outdated or next_wake(path) is not None
    if not pending and not schedule_changed:
        return
    signal = path + "/.clock"
    if system.is_link(path) or system.is_link(signal):
        fail("Unsafe Tasks clock path")
    found = system.lstat(signal)
    if found and not os.path.isfile(signal):
        fail("Expected a Tasks clock file")
    if not pending and not found:
        return
    if schedule_changed or not found:
        # Rewrite it in place: a clock from before time limits holds a lock on this inode.
        previous = os.umask(0o077)
        try:
            with open(signal, "w") as handle:
                handle.write("%d %d\n" % (os.getpid(), time.time_ns()))
        finally:
            os.umask(previous)
    if not pending:
        return
    # Frequent board reads should not spawn another process for a running clock.
    try:
        with open(path + LOCK, "rb") as handle:
            fcntl.flock(handle, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except FileNotFoundError:
        pass
    except BlockingIOError:
        return
    system.detach(entry() + ["tasks", "--supervise", path])


def code():
    """What this backend looks like on disk, to notice an update. None when it is gone."""
    here = os.path.dirname(os.path.abspath(__file__))
    try:
        if not os.path.isdir(here):
            return os.stat(entry()[1]).st_mtime_ns
        with os.scandir(here) as files:
            return sorted((f.name, f.stat().st_mtime_ns) for f in files if f.name.endswith(".py"))
    except OSError:
        return None


def clock(path, sleep=time.sleep):
    """Ticks while reminder work remains: when a deadline passes or .clock changes.
    Ends for an update of its code, so that supervise starts the new one."""
    signal, next_due, running, failures = None, 0, code(), 0
    while True:
        stamp = system.read(path + "/.clock")
        if stamp is None:
            return  # The board is gone.
        if stamp == signal and time.time() < next_due:
            sleep(1)
            continue
        if code() != running:
            return
        signal = stamp
        try:
            delay = tick(path)
            failures = 0
        except Exception as error:
            # A busy lock or a file somebody is editing must not end all reminders of the board.
            failures += 1
            if failures == FAILURES:
                raise
            sys.stderr.write("Tasks clock: %s\n" % error)
            delay = min(LONGEST_PAUSE, PAUSE * 2 ** (failures - 1))
        if delay is None:
            return
        next_due = time.time() + delay


def supervise(path):
    """The clock under the lock, then a resume once it is released, since a
    writer may have tried to start a clock while this one was retiring."""
    previous = os.umask(0o077)
    try:
        fd = os.open(path + LOCK, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    finally:
        os.umask(previous)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return 0
        clock(path)
    finally:
        os.close(fd)
    ensure_clock(path, False)
    return 0
