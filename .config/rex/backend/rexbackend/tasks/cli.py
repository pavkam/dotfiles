"""project: the Rex task board for agents. Plan work, claim it, ask, submit, review and hand over."""
import argparse
import asyncio
import base64
import json
import math
import os
import re
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from .. import _output as output
from ..mesh import MeshError, hostname, identity, service
from . import assignment, attachments, clipboard, human, jsonx, questions, remote, timeouts
from .engine import show_lists
from .values import Failure

SKILL = Path(__file__).resolve().parents[5] / ".agents/skills/projects/SKILL.md"
BLOCK = "block:[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
STATUSES = ("backlog", "todo", "in progress", "blocked", "in review", "integrating", "done", "cancelled")
FINISHED = ("done", "cancelled", "superseded")
ROLES = ("builder", "reviewer", "ux", "remove")
# A Rex action has 30 seconds, so a longer wait asks again.
WAIT = 20
# One over mesh can take 14 seconds more to find out that nobody answers.
WAIT_AWAY = 12
# Seconds until a wait asks an unreachable board again.
AGAIN = 5
# Display details that say nothing to an agent.
NOISE = {"deleted", "satisfied", "color", "icon", "pane_program", "owner_program", "lead_endpoint", "lead_id", "lead_host"}

# The fields of a reply that hold the ID of an item.
ITEMS = {"id", "item", "from", "subject_id", "project", "lane", "parent", "task", "question", "requires", "superseded_by", "decision_question"}
# The fields of an API call that take a number from a reply.
NUMBERS = ITEMS | {"cursor", "artifact", "actor_event"}
# Stands for the computer in a message until its reader is known. No text of an agent can contain it.
HERE = "\0"


def rows(value):
    """Rex turns an empty list into an empty object."""
    return value if isinstance(value, list) else []


def compact(value):
    """A reply without empty fields and display details."""
    if isinstance(value, list):
        return [compact(v) for v in value]
    if not isinstance(value, dict):
        return value
    hidden = NOISE | (set() if value.get("total") else {"total", "completed"})
    return {k: compact(v) for k, v in value.items()
            if k not in hidden and v not in ("", None, [], {}) and not (k == "priority" and v == 0)}


class Ref(int):
    """The ID of an item, and the computer that holds its board when the agent named one."""
    host = None


def item_id(value):
    number, _, host = value.partition("@")
    ref = Ref(positive(number))
    ref.host = remote.transport.alias(host) if host else None
    return ref


def elsewhere(value, host, key=None):
    """A reply whose item IDs work as they are, from any computer."""
    if isinstance(value, dict):
        # A change holds the item before and after.
        return {k: elsewhere(v, host, key if k in ("before", "after") else k) for k, v in value.items()}
    if isinstance(value, list):
        return [elsewhere(v, host, key) for v in value]
    return f"{value}@{host}" if key in ITEMS and type(value) is int else value


def cmd(number):
    """An ID in a command that a message suggests. Whoever reads it on another computer than the board gets the host too."""
    return f"{number}{HERE}"


def bare(block):
    """A block ID without the host that a shared board adds."""
    return (block or "").partition("@")[0]


def line(text, limit):
    text = " ".join("".join(c if c.isprintable() else " " for c in text).split())
    return text if len(text) <= limit else text[:limit - 1] + "…"


def ask_mesh(op):
    """What the running mesh says. The board works without it and never starts it."""
    client = service.connect(service.location()[1])
    if client is None:
        raise MeshError("Mesh is not running. Run mesh join first.")
    client.close()
    return service.request({"op": op})


def caller():
    """The pane of the agent that runs this command, and why the mesh does not know it, if so."""
    try:
        me = ask_mesh("whoami")
        if re.fullmatch("rex:" + BLOCK, me["from"]):
            return me["from"][4:], None
        problem = "You joined mesh without a Rex pane."
    except (MeshError, OSError, ValueError) as error:
        problem = str(error)
    lineage = identity.ancestry(os.getpid(), asyncio.run(identity.processes()))
    if identity.Caller(lineage).program == "codex":
        raise Failure(f"Codex can inherit another pane’s REX_BLOCK, so mesh has to prove yours. {problem}")
    block = os.environ.get("REX_BLOCK", "")
    if not re.fullmatch(BLOCK, block):
        raise Failure("Run this from an agent in a Rex pane, where REX_BLOCK is set.")
    return block, problem


class Board:
    def __init__(self, repository=None, board=None):
        self.block, self.unknown = caller()
        # The pane can be in another folder than its agent. A board on another computer is found by this clone.
        self.scope = {"repository": os.path.abspath(repository or os.getcwd())}
        self.host = hostname()
        if board and not remote.here(board):
            self.scope["board"], self.host = board, remote.place(board)
        self.addresses = None

    def rex(self, action, *args, text=None, seconds=35):
        try:
            run = subprocess.run(["rex", "--autostart=false", "--timeout", f"{seconds}s", "do", "-s", self.block,
                                  "-b", self.block, action, "--json", *args],
                                 input=text or "", capture_output=True, text=True, timeout=seconds + 5)
        except FileNotFoundError:
            raise Failure("The board needs Rex. Install it and check that rex is on PATH.") from None
        except subprocess.TimeoutExpired:
            raise Failure("Rex did not answer in time. Check the board before you try again.") from None
        if run.returncode:
            message = (run.stderr.strip() or run.stdout.strip() or "Rex could not reach the board.")
            raise Failure(message[7:] if message.startswith("Error: ") else message)
        return json.loads(run.stdout)

    def call(self, op, **args):
        request = {"op": op, **self.scope, **{k: v for k, v in args.items() if v is not None}}
        return self.rex("task_tracker", "--args", "-", text=json.dumps(request))

    def every(self, op, page=None, **args):
        """All pages of a list, optionally starting with a page already read."""
        if page is None:
            page = self.call(op, limit=100, **args)
        found = list(rows(page.get("items")))
        while page.get("next_cursor") is not None:
            page = self.call(op, limit=100, cursor=page["next_cursor"], **args)
            found += rows(page.get("items"))
        return found

    def together(self, *calls):
        with ThreadPoolExecutor(len(calls)) as pool:
            return [job.result() for job in [pool.submit(call) for call in calls]]

    def address(self, block):
        if self.addresses is None:
            try:
                self.addresses = {m["from"][4:]: m["address"] for m in ask_mesh("list")}
            except (MeshError, OSError, ValueError):
                self.addresses = {}
        return self.addresses.get(bare(block))

    def reachable(self, reply):
        """Add the mesh address of everyone a reply names as a person."""
        team = reply.get("team") or {}
        people = [reply.get("coordinator"), team.get("lead"), *rows(team.get("members")), *rows(team.get("questions"))]
        for person in filter(None, people):
            address = self.address(person.get("block_id"))
            if address:
                person["address"] = address
        return reply

    def brief(self, project):
        return self.reachable(self.call("brief", project=project, limit=100))

    def tell(self, people, text):
        """One mesh message each. The board already holds the change, so a problem here is only reported."""
        told, seen = [], {self.block}
        for person in filter(None, people):
            block = bare(person.get("block_id"))
            key = block or person.get("address")
            if not key or key in seen:
                continue
            seen.add(key)
            address = person.get("address") or self.address(block)
            row = {"to": address or person.get("pane_name") or block}
            told.append(row)
            try:
                if self.unknown:
                    raise MeshError(self.unknown)
                if not address:
                    raise MeshError("Not on the mesh.")
                there = "" if address.rpartition("@")[2] == self.host else "@" + self.host
                receipt = service.request({"op": "send", "to": address, "message": text.replace(HERE, there)})
                row["status"] = receipt["status"]
                if receipt.get("error"):
                    row["reason"] = receipt["error"]
            except (MeshError, OSError, ValueError) as error:
                row.update(status="not sent", reason=str(error))
        return told


def leader(brief):
    return (brief.get("team") or {}).get("lead") or brief.get("coordinator")


def lane_person(address, endpoint):
    endpoint = endpoint or ""
    return {"address": address, "pane_name": assignment.name(address),
            "block_id": endpoint[4:] if endpoint.startswith("rex:") else ""}


def delegate(brief, lane):
    """Whom a lane's lead is, to tell like a person, or None when the project lead keeps the lane."""
    row = next((r for r in rows(brief.get("items")) if r["id"] == lane), None)
    if not row or not row.get("lead"):
        return None
    return lane_person(row["lead"], row.get("lead_endpoint"))


def leads(brief, lane):
    """Who hears about a task of this lane: its lane lead, or else the project lead."""
    return [delegate(brief, lane) or leader(brief)]


def named(item):
    return f"{item['kind']} #{item['id']} “{line(item['title'], 80)}”"


def saved(row, tell):
    """The board has saved the change. A problem from here on is reported, since an error would invite a second try."""
    try:
        told = tell()
    except (Failure, OSError, ValueError) as error:
        told = [{"status": "not sent", "reason": f"The change is saved, but looking up whom to tell failed: {error}"}]
    return {**row, "told": told} if told else row


def quoted(text, item):
    """The text in a message, and where to read the rest of a long one."""
    short = line(text, 1500)
    return short if not short.endswith("…") else f"{short} Read all of it with project show {cmd(item)}."


def list_projects(board, args):
    """On every computer, since agents move between them."""
    here = hostname()

    def look(host):
        try:
            found = board.every("list", kind="project", board="local" if host == here else host)
        except (Failure, ValueError) as error:
            if host == board.host:
                raise
            return [] if str(error) == remote.missing(host) else [{"board": host, "error": str(error)}]
        found = [p for p in found if args.all or p["effective_status"] not in FINISHED]
        return found if host == here else elsewhere(found, host)
    try:
        hosts = [] if args.board else [host for host in ask_mesh("status")["routes"] if host != board.host]
    except (MeshError, OSError, ValueError):
        hosts = []
    return sum(board.together(*(lambda host=host: look(host) for host in [board.host, *sorted(hosts)])), [])


def tasks(board, args):
    status = args.status and args.status.replace("-", " ")
    found = board.every("list", kind="task", project=args.project, lane=args.lane, status=status)
    return [t for t in found if args.all or status or t["effective_status"] not in FINISHED]


def show(board, args):
    try:
        snapshot = board.call("show", id=args.id)
    except Failure as error:
        # Older boards only support separate reads. A combined reply may also
        # exceed the mesh frame size even when every individual page fits.
        if not str(error).startswith(("Choose an operation:", "The reply is too large for mesh.")):
            raise
        snapshot = {"item": board.call("get", id=args.id), "pages": {}}
    item = snapshot["item"]
    if snapshot.get("read_only"):
        item["read_only"] = True
    kind = item["kind"]
    if kind == "project":
        # The brief also says how to reach the coordinator, who is the lead of a team.
        item.pop("coordinator", None)
        brief = board.brief(args.id)
        reply = {"item": item, "lanes": rows(brief.get("items")), "team": brief.get("team")}
        return reply if reply["team"] else {**reply, "coordinator": brief.get("coordinator")}
    if kind == "comment":
        return {"item": item}
    lists = {name: board.every(page=snapshot["pages"].get(name), **request)
             for name, request in show_lists(item).items()}
    lists["comments"].reverse()
    return {"item": item, **lists}


def limits(args):
    """The time limits given as options."""
    return {key: getattr(args, key) for key in timeouts.NAMES if getattr(args, key) is not None}


def create(board, args):
    item = board.call("create", kind="project", title=args.title, description=args.description, **limits(args))
    if not args.wip:
        return item
    return after(item, lambda: board.call("team", project=item["id"], wip=args.wip) and board.call("get", id=item["id"]))


def lane(board, args):
    item = board.call("create", kind="lane", parent=args.project, title=args.title, description=args.description,
                      lead=args.lead, **limits(args))
    return saved(item, lambda: lead_told(board, item))


def lead_told(board, item):
    """Tell a new lane lead what it leads. The lane is already saved, so a problem is only reported."""
    if not item.get("lead"):
        return []
    return board.tell([lane_person(item["lead"], item.get("lead_endpoint"))],
                      f"You lead lane #{item['id']} “{line(item['title'], 80)}” of project #{item['project']}. Read it with "
                      f"project show {cmd(item['id'])}. The project lead keeps integration and finishing. No reply needed.")


def after(item, step):
    """Finish a new item. A failure has to say that the item exists, or the next try creates it twice."""
    try:
        return step()
    except Failure as error:
        raise Failure(f"Created {item['kind']} #{item['id']}, but then: {error}") from None


def plan(board, item, args):
    for repo, path in args.path:
        board.call("scope", id=item, repo=repo, path=path)
    for needed in args.needs:
        board.call("depend", id=item, requires=needed)
    if args.priority is not None:
        board.call("prioritize", id=item, priority=args.priority)


def task(board, args):
    # Planning can change the decision version. Publish only the final question.
    plan_first = args.questions and (args.path or args.needs or args.priority is not None)
    item = board.call("create", kind="task", parent=args.lane, title=args.title, description=args.description,
                      status="needs decision" if args.questions and not plan_first else None,
                      questions=None if plan_first else args.questions, assignee=None if plan_first else args.assign)

    def finish():
        plan(board, item["id"], args)
        if plan_first:
            version = board.call("get", id=item["id"])["version"]
            return board.call("request_decision", id=item["id"], version=version,
                              questions=args.questions, assignee=args.assign)
        # Others can claim it from here on, so its paths and prerequisites come first.
        return board.call("update", id=item["id"], status="todo") if args.ready else board.call("get", id=item["id"])
    return after(item, finish)


def edit(board, args):
    fields = {k: getattr(args, k) for k in ("title", "description") if getattr(args, k) is not None}
    fields.update(limits(args))
    if not fields and not args.path and not args.needs and args.priority is None:
        raise Failure("Name something to change. See project edit --help.")
    if fields:
        board.call("update", id=args.id, version=args.version, **fields)
    plan(board, args.id, args)
    return board.call("get", id=args.id)


def move(board, args):
    before = board.call("get", id=args.id)
    item = board.call("update", id=args.id, status=args.status.replace("-", " "), version=args.version)
    status = item["status"]

    def tell():
        news = f"{named(item).capitalize()} is now {status}. See project show {cmd(item['id'])}."
        # The lead merges between integrating and done, and the owner needs only the second.
        owner = {"block_id": before.get("owner_block"), "pane_name": before.get("owner_pane_name")}
        told = board.tell([owner], news + " No reply needed.") if status != "integrating" else []
        if bare(before.get("owner_block")) == board.block and status in ("blocked", "todo", "backlog"):
            brief = board.brief(item["project"])
            # The project lead hears about every blocked task, whoever leads the lane.
            told += board.tell([*leads(brief, item["lane"]), *([leader(brief)] if status == "blocked" else [])], news)
        return told
    return saved(item, tell)


def queue(board, args):
    return board.call("queue", project=args.project, lane=args.lane, limit=100)


def claim(board, args):
    return board.call("claim", project=args.project, lane=args.lane, task=args.task)


def comment(board, args):
    return board.call("create", kind="comment", parent=args.id, description=args.text)


def ask(board, args):
    note = board.call("ask", id=args.task, description=args.text)

    def tell():
        item, brief = board.together(lambda: board.call("get", id=args.task), lambda: board.brief(note["project"]))
        return board.tell(leads(brief, item["lane"]), f"Question #{note['id']} on {named(item)}: {quoted(args.text, note['id'])} "
                                           f"Answer with project answer {cmd(note['id'])} TEXT.")
    return saved(note, tell)


def answer(board, args):
    question = board.call("get", id=args.question)
    asked = rows((board.brief(question["project"]).get("team") or {}).get("questions"))
    note = board.call("answer", id=args.question, description=args.text)
    return saved(note, lambda: board.tell([q for q in asked if q["id"] == args.question], (
        f"Answer to your question #{args.question} on task #{note['parent']}: {quoted(args.text, note['id'])} "
        "No reply needed.")))


def escalate(board, args):
    version = args.version or board.call("get", id=args.task)["version"]
    return board.call("request_decision", id=args.task, version=version, questions=args.questions,
                      question=args.question, assignee=args.assign)


def submit(board, args):
    board.call("attach", id=args.task, kind=args.kind, location=args.location, description=args.evidence)
    try:
        item = board.call("update", id=args.task, status="in review")
    except Failure as error:
        raise Failure(f"Attached {args.location}, but could not submit the task: {error}") from None

    def tell():
        brief = board.brief(item["project"])
        reviewers = [m for m in rows((brief.get("team") or {}).get("members"))
                     if m["role"] in ("reviewer", "ux") and m.get("lane") in (None, item["lane"])]
        what = f"{named(item).capitalize()} is submitted at version {item['version']}: {line(args.location, 300)}."
        return [*board.tell(reviewers, f"{what} Review exactly that, then run "
                                       f"project review {cmd(item['id'])} {item['version']} TEXT."),
                *board.tell(leads(brief, item["lane"]), f"{what} See project show {cmd(item['id'])}. No reply needed.")]
    return saved(item, tell)


def review(board, args):
    note = board.call("review", id=args.task, version=args.version, description=args.text)
    return saved(note, lambda: board.tell(leads(board.brief(note["project"]), note["lane"]), (
        f"Review of task #{args.task} at version {args.version} is comment #{note['id']}. "
        f"Read it with project show {cmd(args.task)}. No reply needed.")))


def image_sources(args):
    """(label, bytes) of every image to attach. All of them are read and checked before the first is sent."""
    if args.clipboard == bool(args.files):
        raise Failure("Give image files, - for standard input, or --clipboard.")
    if args.clipboard:
        sources = [("the clipboard", clipboard.image(), args.name or "clipboard.png")]
    elif args.files == ["-"]:
        sources = [("standard input", sys.stdin.buffer.read(attachments.MAX_IMAGE + 1), args.name or "stdin.png")]
    else:
        sources = []
        for path in args.files:
            try:
                with open(path, "rb") as handle:
                    sources.append((path, handle.read(attachments.MAX_IMAGE + 1), os.path.basename(path)))
            except OSError as error:
                raise Failure(f"{path}: {error.strerror}") from None
    if args.title and len(sources) > 1:
        raise Failure("--title names one image. Attach several without it.")
    for label, data, _ in sources:
        if len(data) > attachments.MAX_IMAGE:
            raise Failure(f"{label}: the image is larger than {attachments.MAX_IMAGE // 2 ** 20} MiB")
        try:
            attachments.sniff(data)
        except Failure as error:
            hint = (" Other files are not uploaded. Use project submit TASK LOCATION --evidence TEXT for a commit, patch "
                    "or report, or project api attach id=ID location=PLACE kind=file, with a location that others can reach."
                    if str(error).startswith("Not an image") else "")
            raise Failure(f"{label}: {error}.{hint}") from None
    return sources


def attach(board, args):
    sources = image_sources(args)
    done = []
    for label, data, name in sources:
        request = {"op": "attach_image", "id": args.id, "name": name, "data": base64.b64encode(data).decode(),
                   "title": args.title, "description": args.description}
        request = {k: v for k, v in request.items() if v is not None}

        def send(part):
            return board.call(part["op"], **{k: v for k, v in part.items() if k != "op"})
        try:
            done.append(attachments.parts(request, send) if attachments.needs_parts(request) else send(request))
        except Failure as error:
            raise Failure(f"Attached {', '.join(r['title'] for r in done)}, but then {label}: {error}"
                          if done else str(error)) from None
    return done[0] if len(done) == 1 else {"attached": done}


def attachment(board, args):
    """Save an attached image to a file, for an agent that wants to look at it."""
    first = board.call("attachment", artifact=args.artifact, offset=0, length=attachments.PART)
    name, size, data = first["name"], first["size"], [base64.b64decode(first["data"])]
    while sum(map(len, data)) < size:
        part = board.call("attachment", artifact=args.artifact, offset=sum(map(len, data)), length=attachments.PART)
        data.append(base64.b64decode(part["data"]))
    path = args.output or name
    if os.path.isdir(path):
        path = os.path.join(path, name)
    content = b"".join(data)
    if len(content) != size:
        raise Failure("The image arrived incomplete. Try again.")
    try:
        with open(path, "wb") as handle:
            handle.write(content)
    except OSError as error:
        raise Failure(f"{path}: {error.strerror}") from None
    return {"path": os.path.abspath(path), "name": name, "size": size, "mime": first["mime"]}


def team(board, args):
    return board.reachable({"team": board.call("team", project=args.project, wip=args.wip)})


def join(board, args):
    member = board.call("join", project=args.project)

    def tell():
        item, brief = board.together(lambda: board.call("get", id=args.project), lambda: board.brief(args.project))
        member["lead"] = leader(brief)
        return board.tell([member["lead"]], (
            f"{member['pane_name']} joined {named(item)} as member {member['member']}. "
            f"Give it a role with project assign {cmd(args.project)} {member['member']} ROLE.")
        ) if member["role"] == "pending" else []
    told = saved({}, tell)
    return {**member, **told}


def assign(board, args):
    if not args.role:
        if bool(args.member) == args.anyone or args.lane:
            raise Failure("Use project assign TASK TARGET, project assign TASK --anyone, or project assign PROJECT MEMBER ROLE.")
        item = board.call("give", id=args.project, assignee=args.member or "", version=args.version)
        return saved(item, lambda: lead_told(board, item)) if item["kind"] == "lane" else item
    if args.anyone or not args.member or not args.member.isdecimal() or not int(args.member):
        raise Failure("Use project assign PROJECT MEMBER ROLE with a positive member number.")
    args.member = int(args.member)
    member = next((m for m in rows((board.brief(args.project).get("team") or {}).get("members"))
                   if m["member"] == args.member), None)
    row = board.call("assign", project=args.project, member=args.member, role=args.role, lane=args.lane,
                     version=args.version)

    def tell():
        item = board.call("get", id=args.project)
        text = (f"You are released from {named(item)}. Leave its channel and the mesh when nobody waits on you."
                if args.role == "remove" else
                f"You are {args.role} on {named(item)}{f', lane #{args.lane}' if args.lane else ''}. "
                f"Start with project show {cmd(args.project)}.")
        return board.tell([member], text + " No reply needed.")
    return saved(row, tell)


def finish(board, args):
    item, brief = board.together(lambda: board.call("get", id=args.project), lambda: board.brief(args.project))
    row = board.call("uncoordinate", id=args.project)
    reply = saved(row, lambda: board.tell(rows((brief.get("team") or {}).get("members")), (
        f"{named(item).capitalize()} is finished and you are released. "
        "Leave its channel and the mesh when nobody waits on you. No reply needed.")))
    try:
        board.call("unwatch", id=args.project)
    except Failure as error:
        reply["warning"] = f"The project is finished, but you still watch it: {error}"
    return reply


def merge(board, args):
    """Each source in turn. A failure says which ones are already in, since those stay merged."""
    done = []
    for source in args.sources:
        try:
            reply = board.call("merge_projects", id=args.target, join_lanes=True if args.join_lanes else None,
                               **{"from": source})
        except Failure as error:
            raise Failure(f"Merged {', '.join('#%d' % m['from'] for m in done)}, but then #{source}: {error}"
                          if done else str(error)) from None
        done.append(reply["merged"])
    return {"merged": done, "item": reply["item"]}


def merge_lanes(board, args):
    done = []
    for source in args.sources:
        try:
            reply = board.call("merge_lanes", id=args.target, **{"from": source})
        except Failure as error:
            raise Failure(f"Merged {', '.join('#%d' % m['from'] for m in done)}, but then #{source}: {error}"
                          if done else str(error)) from None
        done.append(reply["merged"])
    return {"merged": done, "item": reply["item"]}


def compacting(board, args):
    return board.call("compact", id=args.project, dry_run=True if args.dry_run else None)


def wait(board, args):
    deadline = None if args.timeout is None else time.monotonic() + args.timeout
    board.call("watch", id=args.project)
    while True:
        most = WAIT_AWAY if "board" in board.scope else WAIT
        left = most if deadline is None else max(0, min(most, math.ceil(deadline - time.monotonic())))
        try:
            reply = board.call("wait", project=args.project, timeout=left)
        except Failure as error:
            # The other computer may sleep, or its mesh restart. A wait changes nothing, so it can go on.
            if "board" not in board.scope or not remote.passes(error) or deadline is not None and time.monotonic() >= deadline:
                raise
            time.sleep(AGAIN)
            continue
        if reply.get("count") or deadline is not None and time.monotonic() >= deadline:
            return board.reachable({**reply, "items": rows(reply.get("items"))})


def ack(board, args):
    return board.call("ack", project=args.project, cursor=args.event)


def api(board, args):
    return board.rex("task_tracker", f"op={args.operation}", *(f"{k}={v}" for k, v in board.scope.items()), *args.fields)


def holders(args):
    """The computers that a command names, with --board or in its IDs. It takes them out of the fields of an API call."""
    found = {value.host for given in vars(args).values() for value in (given if isinstance(given, list) else [given])
             if isinstance(value, Ref)} | {args.board}
    for i, field in enumerate(getattr(args, "fields", ())):
        key, _, value = field.partition("=")
        if key in NUMBERS and re.fullmatch(r"[0-9]\d*@.+", value):
            number, _, host = value.partition("@")
            args.fields[i] = f"{key}={number}"
            found.add(host)
    return {hostname() if remote.here(host) else remote.place(host) for host in found - {None}}


def positive(value):
    number = int(value)
    if number < 1:
        raise ValueError
    return number


def minutes(value):
    number = int(value) if value.isdecimal() else -1
    if not 0 <= number <= timeouts.MOST:
        raise argparse.ArgumentTypeError(f"use whole minutes from 1 to {timeouts.MOST}, or 0 to remove the limit set here")
    return number


def place(value):
    repo, _, path = value.partition(":")
    if not repo or not path:
        raise argparse.ArgumentTypeError("use REPO:PATH, as in search:src/index")
    return repo, path


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise Failure(f"{message}. See {self.prog} --help.")


def parser():
    top = Parser(prog="project", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                 epilog="""Run it from your own Rex pane, after mesh join. The board is the one of the folder you are in.

  project list
  project create "Search indexing" --wip 1
  project lane 12 "Index"
  project lane 12 "Docs" --lead docs-dev
  project task 13 "Build index" --path search:src/index --ready
  project edit 13 --progress-minutes 120
  project claim 12
  project assign 14 search-dev
  project assign 15 human
  project assign 16 docs-dev
  project merge 12 13 14 --join-lanes
  project merge-lanes 16 17
  project compact 12 --dry-run
  project escalate 14 --questions '[{"type":"single","prompt":"Where should the index live?","options":["Memory","Disk"]}]'
  project comment 14 "Approach: rebuild in place"
  project submit 14 1a2b3c4 --evidence "Index tests passed"
  project attach 14 screenshot.png --description "The error after the change"
  project attach 14 --clipboard
  project attachment 3 --output /tmp/shot.png
  project review 14 87 "No findings"
  project move 14 integrating
  project show 14

The list has the projects for this repository on every computer that mesh reaches. An ID such as 12@hub is on another
one, and works as it is in every command. You need a clone of the repository, and no other setup.
Every command prints one line of JSON without empty fields. Add --human, before or after any command, for readable
text that is colored on a terminal. An error is {"error": "..."} with exit code 2, or a line on stderr with --human.
A TEXT, --description, --evidence, --text or --questions of - is read from standard input.
"told" lists who got a mesh message about the change. Tell anyone listed as "not sent" yourself.""")
    top.add_argument("--skill", action="store_true", help="print the guide for agents")
    output.add_flags(top)
    top.add_argument("--repository", metavar="DIR", help="use the board of this folder")
    top.add_argument("--board", metavar="HOST", help="use the board of this repository on another computer. An ID such as 12@hub does so too")
    commands = top.add_subparsers(dest="op", metavar="command")

    def sub(run, help_text, *numbers, name=None):
        command = commands.add_parser(name or run.__name__, help=help_text, description=help_text)
        output.add_flags(command)
        command.set_defaults(run=run)
        for number in numbers:
            command.add_argument(number, type=positive if number in ("version", "member") else item_id, metavar=number.upper())
        return command

    def planned(command):
        command.add_argument("--path", type=place, action="append", default=[], metavar="REPO:PATH",
                             help="a path the task may change. Repeat for more")
        command.add_argument("--needs", type=item_id, action="append", default=[], metavar="ID",
                             help="an item that has to be done first. Repeat for more")
        command.add_argument("--priority", type=int, help="higher goes first. The default is 0")

    def timed(command):
        group = command.add_argument_group(
            "time limits", "How long a task of this project or lane may keep a status, in whole minutes. Then the board "
            "alerts its owner, 10 minutes later the lead, and 10 minutes after that it reopens the task as todo. On its "
            "last return the task goes to needs decision instead. A lane without a limit uses the one of its project, and "
            f"a project uses {timeouts.DEFAULT} minutes. 0 removes the limit set here.")
        for state, key in timeouts.FIELDS.items():
            group.add_argument("--" + key.replace("_", "-"), type=minutes, metavar="MINUTES",
                               help="manually blocked by an agent" if state == "blocked" else state)

    def decision(command, required):
        command.add_argument("--assign", metavar="TARGET", help="a Mesh agent or address. Decisions default to human")
        group = command.add_mutually_exclusive_group(required=required)
        group.add_argument("--text", metavar="PROMPT", help="request one written answer. Use - for stdin")
        group.add_argument("--questions", metavar="JSON",
                           help="ask one or more questions as a JSON array, or - for stdin. Each has a prompt and "
                                "type text, single or multiple. Choices need an options array of labels and may "
                                "include allow_other=true for a write-in")
        return group

    sub(list_projects, "Show the open projects.", name="list").add_argument("--all", action="store_true", help="also finished ones")
    sub(show, "Show a project with its lanes and team, or a task with its comments, evidence and prerequisites.", "id")
    command = sub(tasks, "Show the unfinished tasks of a project.", "project")
    command.add_argument("--lane", type=item_id)
    command.add_argument("--status")
    command.add_argument("--all", action="store_true", help="also finished ones")
    command = sub(create, "Create a project.")
    command.add_argument("title")
    command.add_argument("--description")
    command.add_argument("--wip", type=positive, help="start a team that you lead, with this many tasks in progress at once")
    timed(command)
    command = sub(lane, "Add a lane to a project.", "project")
    command.add_argument("title")
    command.add_argument("--description")
    command.add_argument("--lead", metavar="TARGET",
                         help="a Mesh agent or address, or human, that leads the lane for the project lead")
    timed(command)
    command = sub(task, "Add a task to a lane. It starts in backlog unless ready or asking for a decision.", "lane")
    command.add_argument("title")
    command.add_argument("--description")
    planned(command)
    decision(command, False).add_argument("--ready", action="store_true",
                                          help="publish it as todo once its paths and prerequisites are set")
    command = sub(edit, "Change what a project, lane or task says or needs, or the time limits of a project or lane.", "id")
    command.add_argument("--title")
    command.add_argument("--description")
    planned(command)
    timed(command)
    command.add_argument("--version", type=positive, help="refuse if somebody changed it since this version")
    command = sub(move, "Set the status of a task. Tells its owner, or the lead when you block or return your own.", "id")
    command.add_argument("status", help=", ".join(STATUSES))
    command.add_argument("--version", type=positive, help="refuse if somebody changed it since this version")
    for run, text in ((queue, "Show what you can claim now, in order."), (claim, "Take the next task you can work on.")):
        command = sub(run, text, "project")
        command.add_argument("--lane", type=item_id)
        if run is claim:
            command.add_argument("--task", type=item_id, help="claim this task assigned to you")
    sub(comment, "Add to the work log of a task, lane or project.", "id").add_argument("text")
    sub(ask, "Ask the lead about a task. Tells the lead.", "task").add_argument("text")
    sub(answer, "Answer a question as the lead. Tells who asked.", "question").add_argument("text")
    command = sub(escalate, "Ask for a decision through Mesh and the board. The task waits for an answer.", "task")
    decision(command, True)
    command.add_argument("--question", type=item_id, help="the member's question it answers")
    command.add_argument("--version", type=positive, help="refuse if somebody changed it since this version")
    command = sub(submit, "Attach your result and submit the task for review. Tells the reviewers and the lead.", "task")
    command.add_argument("location", help="a commit, patch or report that will not change")
    command.add_argument("--evidence", required=True, help="what you checked and the result")
    command.add_argument("--kind", default="commit", help="commit, file or link. The default is commit")
    sub(review, "Record your findings on a submitted version. Tells the lead.", "task", "version").add_argument("text")
    command = sub(attach, "Attach images to a project, lane or task: image files, standard input (-), or the image on the "
                          "clipboard of this computer. The board keeps the bytes, so anyone who works on the board can "
                          "look at them. Other files are not uploaded: submit a location for them.", "id")
    command.add_argument("files", nargs="*", metavar="FILE", help="PNG, JPEG, GIF, WebP, BMP, TIFF or HEIC files, or - for "
                                                                  "standard input. At most 20 MiB each")
    command.add_argument("--clipboard", action="store_true", help="the image on this computer's clipboard (not an ssh host's)")
    command.add_argument("--name", help="the file name of an image from standard input or the clipboard")
    command.add_argument("--title", help="what the image is called. The default is its file name")
    command.add_argument("--description", help="what it shows. Use - for stdin")
    command = sub(attachment, "Save an attached image to a file, and print the path. Look at it from there. Artifact IDs are in "
                              "project show.", "artifact")
    command.add_argument("--output", metavar="PATH", help="a file or a folder. The default is the stored name in this folder")
    sub(team, "Start a team that you lead, or change its size.", "project").add_argument(
        "--wip", type=positive, required=True, help="how many tasks may be in progress at once")
    sub(join, "Join the team of a project. Tells the lead.", "project")
    command = sub(assign, "Assign a task to a Mesh agent, including human or yourself (me), name the lead of a lane, "
                          "or give a team member a role.")
    command.add_argument("project", type=item_id, metavar="ID",
                         help="task ID, lane ID to name its lead, or project ID for a team role")
    command.add_argument("member", nargs="?", metavar="TARGET", help="Mesh name or address, or a member number with ROLE")
    command.add_argument("role", nargs="?", choices=ROLES)
    command.add_argument("--lane", type=item_id, help="restrict a team role to this lane")
    command.add_argument("--anyone", action="store_true", help="clear a task assignment or a lane lead")
    command.add_argument("--version", type=positive, help="refuse if somebody changed it since this version")
    command = sub(merge, "Merge projects into one: the lanes, tasks, comments and artifacts of each SOURCE move to TARGET "
                         "with their IDs, and the source projects are removed. Refused for a source that has a team, a "
                         "coordinator, open reminders or claimed tasks.", "target")
    command.add_argument("sources", type=item_id, nargs="+", metavar="SOURCE")
    command.add_argument("--join-lanes", action="store_true",
                         help="merge a source lane into the lane of the target that has the same title, ignoring case")
    command = sub(merge_lanes, "Merge lanes of one project into one: the tasks, comments and artifacts of each SOURCE_LANE "
                               "move to TARGET_LANE and the source lanes are removed.", name="merge-lanes")
    command.add_argument("target", type=item_id, metavar="TARGET_LANE")
    command.add_argument("sources", type=item_id, nargs="+", metavar="SOURCE_LANE")
    command = sub(compacting, "Throw away the history of a project and keep what it did: its lanes, tasks, artifacts and "
                              "the last comment of a closed task without one. Comments, events, dependencies, watches, "
                              "reminders and claims go, for good. Refused while the project has a team, a coordinator or "
                              "claimed tasks. Finish it first. This cannot be undone.", "project", name="compact")
    command.add_argument("--dry-run", action="store_true", help="only report what it would keep and throw away")
    sub(finish, "Release the lead and the team of a finished project. Tells the members.", "project")
    sub(wait, "Wait for unread changes of a project. Run it in the background.", "project").add_argument(
        "--timeout", type=float, metavar="SECONDS", help="stop waiting after this time. The default is never")
    sub(ack, "Mark the changes up to an event as read.", "project", "event")
    command = sub(api, "Run any other board operation, such as recover, remind, history or search.")
    command.add_argument("operation")
    command.add_argument("fields", nargs="*", metavar="KEY=VALUE")
    return top


def main(argv):
    os.umask(0o077)
    wanted, op = output.requested(argv), None
    try:
        top = parser()
        args = top.parse_args(argv)
        wanted = output.human(args)
        if args.skill:
            print(SKILL.read_text().rstrip())
            return 0
        if not args.op:
            top.print_help()
            return 0
        op = args.op
        inputs = [key for key in ("text", "description", "evidence", "questions") if getattr(args, key, None) == "-"]
        if getattr(args, "files", None) == ["-"]:
            inputs.append("files")
        if len(inputs) > 1:
            raise Failure("Only one argument can read from stdin")
        if inputs and inputs[0] != "files":
            setattr(args, inputs[0], sys.stdin.read())
        if op in ("escalate", "task"):
            if args.text is not None:
                args.questions = [{"type": "text", "prompt": args.text}]
            if args.questions is not None:
                args.questions = jsonx.encode(questions.validate(args.questions))
        if args.op == "move" and args.status.replace("-", " ") not in STATUSES:
            raise Failure(f"Choose a status: {', '.join(STATUSES)}. Use project api update for superseded.")
        hosts = holders(args)
        if len(hosts) > 1:
            raise Failure(f"One command works on one board, and these are on {' and '.join(sorted(hosts))}.")
        args.board = next(iter(hosts), None)
        board = Board(args.repository, args.board)
        data = args.run(board, args)
        data = elsewhere(data, board.host) if "board" in board.scope else data
        human.show(op, data if args.op == "api" else compact(data), wanted)
        return 0
    except (Failure, MeshError, OSError, ValueError) as error:
        human.show(op, {"error": str(error)}, wanted, error=True)
        return 2
    except KeyboardInterrupt:
        return 130
