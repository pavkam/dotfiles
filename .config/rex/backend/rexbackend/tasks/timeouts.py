"""How long a task may stay blocked, in progress or in review, and what the board does then.

The board tells the owner, ten minutes later the lead, and after ten more returns the task to todo. The timers come
from the audit, under the board lock, in every write and every tick. So restarts and file edits can't leave a
wrong one. The clock in reminders.py drives the steps and the messages.
"""
import math
import re
import time

from . import assignment, coordination, scheduling
from .values import Failure, events, fail, is_int, number, pair, prefix, version

DEFAULT, MOST = 60, 525600
GRACE = 600
RETRY, RETRIES = 30, 20
# Finished messages stay this long for the recipient's inbox.
KEEP = 7 * 86400
FIELDS = {"blocked": "blocked_minutes", "in progress": "progress_minutes", "in review": "review_minutes"}
NAMES = tuple(FIELDS.values())
HOLDERS = ("project", "lane")
OPTIONS = {"set_limits": "id version " + " ".join(NAMES)}
WARNING, MISSED, RESET, CHANGED = ("time limit warning", "time limit notice missed", "time limit reset",
                                   "set time limits")
CLOCK = {WARNING, MISSED, RESET}


def valid(value):
    return is_int(value) and 0 < value <= MOST


def chosen(item, args):
    """The limits named in a request. Zero removes one, so that the next level applies."""
    found = {}
    for key in NAMES:
        if key in args:
            if item.get("kind") not in HOLDERS:
                fail(key + " applies only to projects and lanes")
            if args[key] != 0 and not valid(args[key]) or not is_int(args[key]):
                fail("%s must be 1 through %d minutes, or 0 for the inherited limit" % (key, MOST))
            found[key] = args[key] or None
    return found


def limits(db, item):
    """The limits that apply in a project or lane, or to a task."""
    levels = [db.items.get(item.get(key)) or {} for key in ("lane", "project")]
    return {key: next((row[key] for row in levels if valid(row.get(key))), DEFAULT) for key in NAMES}


def timed(item):
    return (item.get("kind") == "task" and not item.get("deleted") and item.get("effective_status") in FIELDS
            and not item.get("user_hold"))


def entered(db, item):
    """The event that brought the item into its effective status, and its time. (0, None) when the audit has none."""
    for event in reversed(events(db, item["id"])):
        change = (event.get("changes") or {}).get("effective_status")
        if change:
            return (event["id"], event.get("at")) if change[1] == item["effective_status"] else (0, None)
    return 0, None


def begun(at):
    """The second in which a status started, rounded up, so that a limit never ends early."""
    from .reminders import timestamp
    seconds = timestamp(at)
    return seconds if seconds is None or not re.search(r"[.,]\d*[1-9]", at) else seconds + 1


def grace():
    return math.ceil(time.time()) + GRACE


def lead_of(db, project):
    row, _ = coordination.find(db.state.get("coordinators") or [], "project", project)
    return row or {}


def lead_for(db, item):
    """The lead who hears about a task: the one of its lane, except for a blocked task, which the project lead hears of."""
    lane = assignment.lane_block(db.items.get(item.get("lane")))
    if lane and item.get("effective_status") != "blocked":
        return lane
    return lead_of(db, item["project"]).get("block_id") or ""


def timer(db, item, old, now):
    """Where a timed task stands, or None without anyone to tell. old is its last timer. A stage lasts only while the
    status entry, the owner and the passed limit do."""
    owner, lead = item.get("owner_block") or "", lead_for(db, item)
    if not owner and not lead:
        return None
    entry, at = entered(db, item)
    if old and (old["entry"], old["owner"]) != (entry, owner):
        old = None
    since = begun(at)
    if since is None:
        since = old["since"] if old else now
    minutes = limits(db, item)[FIELDS[item["effective_status"]]]
    row = {"task": item["id"], "entry": entry, "owner": owner, "since": since, "minutes": minutes,
           "due": since + minutes * 60}
    if old and old.get("stage") and row["due"] <= now:
        row.update(stage=old["stage"], event=old["event"], to=old["to"], due=old["due"])
        if row["stage"] == "lead" and row["to"] != (lead or owner):
            row["due"] = min(row["due"], now)  # Tell a new lead at once.
    return row


def plan(db):
    now, known = int(time.time()), {row["task"]: row for row in db.state.get("timeouts") or []}
    rows = [timer(db, db.items[key], known.get(key), now) for key in sorted(db.items) if timed(db.items[key])]
    return [row for row in rows if row]


def outdated(db):
    """The stored timers are not what the audit says: nobody timed this board yet, or a file was edited."""
    return plan(db) != (db.state.get("timeouts") or [])


def schedule(db):
    db.state["timeouts"], now = plan(db), int(time.time())
    if db.state.get("timeout_notices"):
        db.state["timeout_notices"] = [n for n in db.state["timeout_notices"] if n["event"] in db.events
                                       and (n["status"] == "pending" or now - n["at"] < KEEP)]


def deadlines(state):
    return ([row["due"] for row in state.get("timeouts") or []]
            + [n["due"] for n in state.get("timeout_notices") or [] if n["status"] == "pending"])


def annotate(db, item):
    """Add the limits, or how far a task is, to an item in a reply."""
    if item.get("deleted"):
        return item
    if item["kind"] in HOLDERS:
        item["time_limits"] = limits(db, item)
    elif timed(item):
        _, at = entered(db, item)
        if at:
            item["status_since"] = at
        old, _ = coordination.find(db.state.get("timeouts") or [], "task", item["id"])
        row = timer(db, item, old, int(time.time()))
        if row:
            item["limit_minutes"], item["timeout_due"] = row["minutes"], row["due"]
            if not at and old and row["since"] == old["since"]:
                # The audit doesn't say, so show from when the board has counted.
                item["status_since"] = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(row["since"]))
            if row.get("stage"):
                item["timeout_stage"] = row["stage"]
                if row["stage"] == "owner" and row["owner"] and lead_for(db, item) not in ("", row["owner"]):
                    item["timeout_lead_next"] = True
                if (notice(db, row) or {}).get("status") == "missed":
                    item["timeout_missed"] = True
    return item


def run(t, op, args):
    if not t.viewer:
        fail("Set time limits in the interactive board, or as the lead with project edit")
    item = t.item(args.get("id"), set(HOLDERS))
    number(args.get("version"), "version")
    version(item, args)
    values = chosen(item, args)
    if not values:
        fail("Specify a limit to change")
    t.change(item, values, CHANGED)
    return annotate(t.db, t.item(item["id"]))


def notice(db, row):
    """The message for the current stage of a timer."""
    found, _ = coordination.find(db.state.get("timeout_notices") or [], "event", row.get("event"), "block_id", row.get("to"))
    return found


def person(db, item, block):
    if block and block == item.get("owner_block"):
        return item.get("owner_pane_name") or item.get("owner_agent") or block
    if block and block == assignment.lane_block(db.items.get(item.get("lane"))):
        return assignment.name(db.items[item["lane"]].get("lead")) or block
    row = lead_of(db, item["project"])
    return row.get("pane_name") or row.get("agent") or block


def queue(db, item, event, block, stage, name, now):
    coordination.rows(db, "timeout_notices").append(
        {"event": event, "task": item["id"], "project": item["project"], "block_id": block, "name": name,
         "stage": stage, "status": "pending", "due": 0, "at": now})
    coordination.ensure_watcher(db, block)


def miss(t, row):
    row["status"] = "missed"
    t.log(t.db.items[row["task"]], MISSED, {"told": pair(None, row["name"]), "stage": pair(None, row["stage"])}, touch=False)


def step(t, row, now):
    """One step for a task whose time has passed. Each one gives its own ten minutes."""
    db, item = t.db, t.item(row["task"])
    owner, lead = row["owner"], lead_for(db, item)
    if row.get("stage") == "lead" and row["to"] == (lead or owner):
        return reset(t, item, owner, lead, now)
    sent = notice(db, row)
    if sent and sent["status"] == "pending":
        miss(t, sent)
    before, stage = row.get("stage"), "lead" if row.get("stage") else "owner"
    to = (owner or lead) if stage == "owner" else (lead or owner)
    due, name = grace(), person(db, item, to)
    changes = {"timeout_stage": pair(before, stage), "limit_minutes": pair(None, row["minutes"]),
               "timeout_due": pair(row["due"], due), "told": pair(None, name)}
    if sent and sent["status"] == "missed":
        changes["unreached"] = pair(None, sent["name"])
    event = t.log(item, WARNING, changes, touch=False)
    row.update(stage=stage, event=event, to=to, due=due)
    queue(db, item, event, to, stage, name, now)


def reset(t, item, owner, lead, now):
    """Return the task like its owner would, so the return counts and a last one asks the user."""
    names = {block: person(t.db, item, block) for block in (owner, lead) if block}
    before = t.db.revision
    t.update(item, {"status": "todo"}, RESET)
    event = next(e["id"] for e in events(t.db, item["id"]) if e["id"] > before and e["action"] == RESET)
    for block, name in names.items():
        queue(t.db, item, event, block, "reset", name, now)


def advance(db):
    """Take every step that is due."""
    from . import engine
    schedule(db)
    now, t = int(time.time()), engine.actor(db, "", "Tasks", "")
    for row in db.state["timeouts"]:
        if row["due"] <= now:
            try:
                step(t, row, now)
            except Failure:
                # A rule of the board holds this task. The others still get their turn.
                row["due"] = grace()
    schedule(db)


def claim(db):
    """The next message to send, marked before anyone is contacted, so that a lost reply never sends it twice."""
    from .reminders import read_in_inbox
    now, timers = int(time.time()), {row["task"]: row for row in db.state["timeouts"]}
    for row in db.state.get("timeout_notices") or []:
        if row["status"] != "pending" or row["due"] > now:
            continue
        current = timers.get(row["task"]) or {}
        if row["stage"] != "reset" and current.get("event") != row["event"]:
            row["status"] = "dropped"  # The task moved on.
        elif row.get("attempts") and read_in_inbox(db, row["event"], row["project"], row["block_id"]):
            row["status"] = "read"
        else:
            row["status"] = "sent"
            return {"timeout": row["event"], "block_id": row["block_id"], "key": ["timeout", row["event"]],
                    "message": message(db, row, current, now)}
    return None


def settle(db, delivery, queued):
    """Try again when the message certainly did not arrive. Nobody knows about None, so that one is not repeated."""
    from . import engine
    row, _ = coordination.find(db.state.get("timeout_notices") or [], "event", delivery["timeout"],
                               "block_id", delivery["block_id"])
    if not row or row["status"] != "sent" or queued is True:
        return
    if queued is not None and row.get("attempts", 0) < RETRIES:
        row.update(status="pending", due=int(time.time()) + RETRY, attempts=row.get("attempts", 0) + 1)
    else:
        miss(engine.actor(db, "", "Tasks", ""), row)


def duration(seconds):
    minutes = max(0, seconds) // 60
    days, hours, minutes = minutes // 1440, minutes // 60 % 24, minutes % 60
    return " ".join("%d%s" % part for part in ((days, "d"), (hours, "h"), (minutes, "m")) if part[0]) or "0m"


def left(due, now):
    """The time until a step in whole minutes, rounded up like in the viewer. Never more than the grace."""
    return duration(min(GRACE, max(60, due - int(now) + 59)))


ADVICE = {
    "blocked": "Clear the blocker and resume",
    "in progress": "Finish or submit it",
    "in review": "Get the review finished, or take it back to in progress",
}


def message(db, row, current, now):
    from .remote import hostname
    item, event = db.items[row["task"]], db.events[row["event"]]
    changes, block = event["changes"], row["block_id"]
    # A plain ID in a command would name an item of the reader's own board on another computer.
    away = block.partition("@")[2] not in ("", hostname())

    def ref(number):
        return "%d@%s" % (number, hostname()) if away else str(number)
    name = "Task #%s “%s”" % (ref(item["id"]), prefix(item.get("title") or "", 80)[0])
    text = "[Tasks · project #%s] " % ref(row["project"])
    if row["stage"] == "reset":
        state, after = changes["status"]
        text += "%s passed its time limit %s. " % (name, state)
        # A message that got through late must not give orders for a state that has passed.
        moved = any(e["id"] > row["event"] and {"status", "owner_block", "owner_agent", "deleted"} & set(e.get("changes") or {})
                    for e in events(db, item["id"]))
        look = "Check its current state with project show %s." % ref(item["id"])
        if after != "todo":
            text += "That was its last return, so it was not reopened. "
            if moved:
                return text + ("It needed a decision by the user, and it has changed since. The board did not touch the "
                               "work on disk. " + look)
            return text + ("It now needs a decision by the user. The claim and its files stay reserved, and the work on "
                           "disk is untouched. " + ("Stop work on it until then." if block == item.get("owner_block") else
                                                    "Read it with project show %s." % ref(item["id"])))
        text += "The board reopened it as todo. "
        # The item may have a new owner by now. The event leaves out what was empty before the reset.
        owner, pane, agent = ((changes.get(key) or [""])[0] or "" for key in ("owner_block", "owner_pane_name", "owner_agent"))
        holder = pane or agent or "its former owner"
        if moved:
            text += "It has changed since. "
            if not (owner or pane or agent):
                return text + "It had no owner then. " + look
            return text + "%s expired then. The board did not touch the work on disk. %s" % (
                "Your claim" if block == owner else "The claim of " + holder, look)
        if block == owner:
            return text + ("Your claim has expired and its files are free for others. Your work on disk is untouched. "
                           "Stop writing and keep your changes. To go on, claim it again.")
        if not (owner or pane or agent):
            return text + "It had no owner."
        return text + ("The claim of %s has expired. Their work on disk is untouched. Check that they stopped, and keep "
                       "their changes, before someone else claims it." % holder)
    owner, state = item.get("owner_block") or "", item["effective_status"]
    soon = "In " + left(current["due"], now)
    text += "%s has been %s for %s. The limit is %s. " % (
        name, state, duration(now - current["since"]), duration(current["minutes"] * 60))
    lead = lead_for(db, item)
    act = "%s, or return it with project move %s todo. " % (ADVICE[state], ref(item["id"]))
    longer = "project edit %s --%s-minutes N gives this lane longer. " % (ref(item["lane"]), FIELDS[state][:-8])
    end = ("the task needs a decision by the user, because no return is left after this one"
           if item.get("ttl") == 1 and scheduling.holding(item) else "the board reopens it as todo and the claim expires"
           if owner else "the board reopens it as todo")
    if block == lead:
        if owner and owner != block:
            holder = person(db, item, owner)
            text += "%s holds it and %s. Contact them. " % (
                holder, "may not have seen the first notice" if changes.get("unreached") else "was told, without a change")
        elif not owner:
            text += "It has no owner. "
        text += act + longer
    else:
        text += act + ("If it needs longer, ask the lead to raise the limit. " if lead else longer)
    text += "A comment does not stop the clock. "
    if row["stage"] == "lead":
        return "%s%s %s." % (text, soon, end)
    return text + soon + (" the lead is told" if lead and lead != block else " you get a last notice") + (
        ", and 10 minutes later %s." % end)
