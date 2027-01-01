"""One request runs against one locked board snapshot. The caller commits on success."""
import re
from collections import deque
from itertools import islice

from . import assignment, attachments, coordination, decisions, restructure, scheduling, system, team, timeline, timeouts
from .values import (DEFAULTS, add_event, assign, clean, copy, event_record, events, fail, first, is_int,
                     item_record, lua_string, next_id, number, ordered, page_size, pair, prefix, same, trim,
                     casefold, version)


def words(text):
    return set(text.split())


KINDS = words("project lane task comment")
BRANCHES = words("project lane task")
TASKS = {"task"}
PROJECTS = {"project"}
CLOSED = words("done cancelled superseded")
ACTIVE = {"in progress", "in review", "integrating"}
STATUSES = {"backlog", "todo", "blocked", decisions.PENDING} | CLOSED | ACTIVE

FIELDS = "title description color icon status superseded_by " + " ".join(timeouts.NAMES)
EDITABLE = words(FIELDS)
PAGING = "limit cursor"
OPTIONS = {
    "create": "kind parent ttl questions assignee lead request_id request_since " + FIELDS, "update": "id version " + FIELDS,
    "delete": "id version", "cancel": "id version",
    "depend": "id requires", "undepend": "id requires", "get": "id", "show": "id",
    "list": "kind parent project lane status " + PAGING,
    "dependencies": "id " + PAGING, "history": "id " + PAGING, "event": "id live",
    "timeline": "id actor_event " + PAGING, "search": "id tab actor_event query hide_finished " + PAGING,
    "screen": "id tab since since_watch folded actor_event timeout hide_finished " + PAGING,
    "revision": "id since timeout",
    "give": "id assignee version",
    "merge_projects": "id from version join_lanes", "merge_lanes": "id from version", "compact": "id version dry_run",
    "claim": "project lane task", "queue": "project lane revision " + PAGING, "prioritize": "id priority version",
    "scope": "id repo path version", "unscope": "id repo path version", "scopes": "id " + PAGING,
    "conflicts": "id " + PAGING,
    "watch": "id since", "unwatch": "id", "watches": PAGING, "inbox": "project " + PAGING, "wait": "timeout project " + PAGING,
    "ack": "cursor project", "attach": "id location kind title description version",
    "detach": "id artifact version",
    "attach_image": "id name data upload title description version", "attachment_part": "upload offset data",
    "attachment": "artifact id offset length",
    "artifacts": "id " + PAGING, "coordinate": "id version", "uncoordinate": "id version",
    "brief": "project " + PAGING,
    "remind": "project due delay description", "reminders": "project " + PAGING, "cancel_reminder": "id",
}
OPTIONS.update(team.OPTIONS)
OPTIONS.update(decisions.OPTIONS)
OPTIONS.update(timeouts.OPTIONS)
OPTIONS = {op: words(keys) for op, keys in OPTIONS.items()}
WRITES = words("create update delete cancel depend undepend give claim prioritize scope unscope watch unwatch ack "
               "attach detach attach_image attachment_part coordinate uncoordinate remind cancel_reminder merge_projects "
               "merge_lanes compact") | (
                   set(team.OPTIONS) | set(decisions.OPTIONS) | set(timeouts.OPTIONS))
SCHEDULED = words("claim queue prioritize scope unscope scopes conflicts")
COORDINATED = words("watch unwatch watches inbox wait ack attach detach artifacts coordinate uncoordinate brief")
REMINDERS = words("remind reminders cancel_reminder")
FILE_FIELDS = words(FIELDS + " parent project lane priority")
REQUEST = re.compile(r"[A-Za-z0-9-]{16,80}")
# The list is read with every board, so it stays short. A repeat that may have been dropped is refused.
REQUESTS_KEPT = 200


def is_write(op):
    return op in WRITES


def show_lists(item):
    """The lists displayed by project show, also used to continue long lists."""
    kind, key = item["kind"], item["id"]
    if kind not in ("lane", "task"):
        return {}
    lists = {"comments": dict(op="list", kind="comment", parent=key), "artifacts": dict(op="artifacts", id=key)}
    if kind == "lane":
        lists["tasks"] = dict(op="list", kind="task", lane=key)
    else:
        lists.update(needs=dict(op="dependencies", id=key), paths=dict(op="scopes", id=key),
                     conflicts=dict(op="conflicts", id=key))
    return lists


def ascending(a, b):
    return a["id"] < b["id"]


def descending(a, b):
    return a["id"] > b["id"]


def status(value):
    if value == "superseeded":
        return "superseded"
    if value not in STATUSES:
        fail("status must be one of backlog, blocked, cancelled, done, in progress, in review, integrating, "
             "needs decision, superseded, todo")
    return value


def actor(db, block, agent, pane_name, pane_program=""):
    if pane_name is None:
        pane_name = ""
    # A display hint from the originating terminal, independent of the label.
    # Older events and callers may have no program information.
    if (not isinstance(pane_program, str) or len(pane_program) > 32
            or not pane_program.isascii() or not pane_program.isalnum()):
        pane_program = ""
    return Tracker(db, block or "", agent or "", clean(pane_name, "pane_name"), pane_program)


def new(db, block, agent, pane_name, pane_program=""):
    # A restored item can predate priority, ownership and snapshot pane names.
    managed = {row["project"] for row in db.state.get("teams", [])}
    for row in db.items.values():
        for key, default in DEFAULTS.items():
            if key not in row:
                row[key] = default
        if row.get("kind") == "task" and row.get("status") == "":
            row["status"] = "backlog"
        if (row.get("kind") == "task" and row.get("project") in managed and "ttl" not in row
                and row.get("status") not in CLOSED and not row.get("deleted")):
            row.update(decisions.budget(decisions.DEFAULT_TTL))
    for key in ("dependencies", "task_scopes", "reminders"):
        if db.state.get(key) is None:
            db.state[key] = []
    return actor(db, block, agent, pane_name, pane_program)


def cancel_reminders(db, project):
    for reminder in db.state["reminders"]:
        if reminder.get("project") == project and reminder.get("status") == "scheduled":
            reminder["status"] = "cancelled"


def visible(row, args):
    return not args.get("hide_finished") or row.get("effective_status") not in CLOSED


def tree_order(a, b):
    if a["project"] != b["project"]:
        return a["project"] < b["project"]
    if a.get("lane") != b.get("lane"):
        return (a.get("lane") or 0) < (b.get("lane") or 0)
    if a["kind"] != b["kind"]:
        return a["kind"] != "task"
    return a["id"] < b["id"]


def recompute(t, item, links):
    if item.get("deleted") != 0 or item["kind"] == "comment":
        return
    total, completed, unmet, waiting = 0, 0, False, False
    for link in links:
        row = link["row"]
        if link["relation"] == "child":
            # Named-host setup also creates lanes for people who only review.
            # Count a team lane from the moment it has work, even after release.
            if item["kind"] == "project" and not row["total"] and team.policy(t, item["id"]):
                continue
            total += 1
            if row.get("effective_status") in CLOSED:
                completed += 1
        elif link["relation"] == "replacement":
            waiting = row.get("satisfied") == 0
        elif row.get("satisfied") == 0:
            unmet = True
    state = item.get("status")
    if item["kind"] in ("project", "lane"):
        state = "done" if total > 0 and completed == total else "open"
    if unmet and (item["kind"] == "project" or state not in CLOSED):
        state = "unmet prerequisites"
    satisfied = state == "done" or (state == "superseded" and not waiting)
    t.change(item, {"effective_status": state, "satisfied": 1 if satisfied else 0,
                    "total": total, "completed": completed}, "state")


SEARCH_KEYS = ("title", "description", "kind", "id", "effective_status", "agent", "owner_agent",
               "pane_name", "owner_pane_name", "at", "block_id", "action", "changes", "summary", "detail",
               "subject_title", "category", "notification", "path", "repo", "location", "relation",
               "decision_request", "project_title", "assignee", "lead")


def contains(text, needle):
    return needle in casefold(text)


def search_literal(value):
    """The displayed dictionary text, so searches such as "'after': 'done'" and
    "'before': None" keep working."""
    if value is None:
        return "None"
    if isinstance(value, bool):
        return "True" if value else "False"
    if isinstance(value, str):
        quote = '"' if "'" in value and '"' not in value else "'"
        escaped = value.replace("\\", "\\\\").replace(quote, "\\" + quote)
        out = []
        for char in escaped:
            code = ord(char)
            if code < 32 or code == 127:
                out.append({"\n": "\\n", "\t": "\\t", "\r": "\\r"}.get(char, "\\x%02x" % code))
            else:
                out.append(char)
        return quote + "".join(out) + quote
    if isinstance(value, list):
        return "[" + ", ".join(search_literal(entry) for entry in value) + "]"
    if not isinstance(value, dict):
        return lua_string(value)
    keys = sorted(value)
    if len(keys) == 2 and value.get("before") is not None and value.get("after") is not None:
        keys = ["before", "after"]
    elif (len(keys) == (3 if value.get("watch") is not None else 2) and value.get("subject") is not None
          and value.get("direct") is not None):
        keys = ["subject", "direct"] + (["watch"] if value.get("watch") is not None else [])
    return "{" + ", ".join(search_literal(key) + ": " + search_literal(value.get(key)) for key in keys) + "}"


def is_item(row):
    return (isinstance(row, dict) and row.get("kind") in KINDS and row.get("id") is not None
            and row.get("version") is not None and row.get("deleted") is not None)


def response(result):
    if is_item(result):
        return item_record(result)
    for key in ("item", "task"):
        if is_item(result.get(key)):
            result[key] = item_record(result[key])
    for rows in (result.get("items") or [], result.get("context") or []):
        if isinstance(rows, list):
            for index, row in enumerate(rows):
                if is_item(row):
                    rows[index] = item_record(row)
    return result


class Tracker:
    viewer = False

    def __init__(self, db, block, agent, pane_name, pane_program=""):
        self.pane_program = pane_program
        self.registration = None
        self.db, self.block, self.agent, self.pane_name = db, block, agent, pane_name

    def item(self, item_id, allowed=None, archived=False):
        row = self.db.items.get(number(item_id, "id"))
        if (row is None or row.get("kind") not in (allowed or KINDS)
                or (row.get("deleted") != 0 and not archived)):
            fail("No matching item #%s" % lua_string(item_id))
        return copy(row)

    def rows(self, kind, filters=None):
        out = []
        for row in self.db.items.values():
            if row.get("kind") == kind and row.get("deleted") == 0 and (
                    not filters or all(same(row.get(key), value) for key, value in filters.items())):
                out.append(copy(row))
        return out

    def log(self, row, action, changes, touch=True):
        """Record an event. Without touch the item keeps its version, so reviews and version checks still hold."""
        event_id = next_id(self.db.revision)
        event = {"project": row.get("project"), "lane": row.get("lane"), "parent": row.get("parent"),
                 "kind": row.get("kind"), "id": event_id, "item": row.get("id"), "action": action,
                 "agent": self.agent, "pane_name": self.pane_name, "block_id": self.block,
                 "changes": changes, "at": system.utc_stamp()}
        if self.pane_program:
            event["pane_program"] = self.pane_program
        add_event(self.db, event)
        if not touch:
            return event_id
        target = self.db.items[row["id"]]
        target["pane_program"] = self.pane_program
        target["version"], target["block_id"], target["agent"], target["pane_name"] = (
            event_id, self.block, self.agent, self.pane_name)
        return event_id

    def change(self, item, values, action):
        row = self.db.items[item["id"]]
        if "owner_block" in values and "owner_program" not in values:
            values["owner_program"] = self.pane_program if values["owner_block"] else ""
        changes = {}
        for key, value in values.items():
            # A user handoff has a different author and assignee. Keep a complete owner snapshot.
            if not same(row.get(key), value) or (action == "decided" and values["owner_block"] and key.startswith("owner_")):
                changes[key] = pair(row.get(key), value)
        if not changes:
            return False
        for key, change in changes.items():
            assign(row, key, change[1])
        if "status" in changes or "owner_block" in changes:
            scheduling.check_reservation(self, row)
        self.log(row, action, changes)
        return True

    def fields(self, args, item):
        out = {}
        for key, value in args.items():
            if key in EDITABLE:
                if key in ("status", "superseded_by"):
                    if item.get("kind") != "task":
                        fail(key + " applies only to tasks")
                    if key == "status":
                        out["status"] = status(value)
                    else:
                        out["superseded_by"] = self.item(value, TASKS)["id"]
                elif key in timeouts.NAMES:
                    out.update(timeouts.chosen(item, {key: value}))
                else:
                    if item.get("kind") == "comment" and key != "description":
                        fail("Comments use description for the body")
                    out[key] = clean(value, key)
        if item.get("kind") == "comment":
            if trim(first(out.get("description"), first(item.get("description"), ""))) == "":
                fail("A comment needs a body")
        elif first(out.get("title"), first(item.get("title"), "")) == "":
            fail("A title is required")
        if item.get("kind") == "task":
            if first(out.get("status"), item.get("status")) == "superseded":
                if first(out.get("superseded_by"), item.get("superseded_by")) is None:
                    fail("A superseded task needs superseded_by")
            elif out.get("superseded_by") is not None:
                fail("Set status to superseded when specifying superseded_by")
            else:
                out["superseded_by"] = None
        return out

    def record_file_edit(self, row, is_new):
        previous, changes = {}, {}
        if not is_new:
            for event in events(self.db, row["id"]):
                for key, change in (event.get("changes") or {}).items():
                    if key in FILE_FIELDS:
                        assign(previous, key, change[1])
        for key in FILE_FIELDS:
            if not same(row.get(key), previous.get(key)):
                changes[key] = pair(previous.get(key), row.get(key))
        text = {"description": row.get("description")}
        if row["kind"] != "comment":
            text["title"], text["icon"], text["color"] = row.get("title"), row.get("icon"), row.get("color")
        if row["kind"] in timeouts.HOLDERS:
            text.update((key, row[key]) for key in timeouts.NAMES if key in row)
        self.fields(text, row)
        if row["kind"] == "task":
            self.fields({"status": status(row.get("status"))}, row)
            if row.get("superseded_by") is not None:
                self.item(row["superseded_by"], TASKS, True)
            scheduling.check_reservation(self, row)
        author = self
        if is_new:
            author = actor(self.db, row["block_id"] if row.get("block_id") != "" else "files",
                           row["agent"] if row.get("agent") != "" else "File edit",
                           row.get("pane_name"), row.get("pane_program"))
        author.log(row, "created" if is_new else "updated", changes)

    def archive_file(self, item_id, index):
        row = copy(DEFAULTS)
        for event in events(self.db, item_id):
            for key, change in (event.get("changes") or {}).items():
                if key in DEFAULTS or key == "superseded_by":
                    assign(row, key, change[1])
        row["id"], row["kind"] = item_id, index[1]
        assign(row, "project", index[2])
        assign(row, "lane", index[3])
        assign(row, "parent", index[4])
        assign(row, "title", index[5] if len(index) > 5 else None)
        row["deleted"] = 1
        self.db.items[item_id] = row
        if row["kind"] == "project":
            cancel_reminders(self.db, item_id)
        self.log(row, "deleted", {"deleted": pair(0, 1)})
        state = self.db.state
        if state.get("removed_files") is None:
            state["removed_files"] = {}
        state["removed_files"][str(item_id)] = item_record(row)

    def inputs(self):
        """Directed edges point to inputs. Project prerequisites also constrain
        each task, while lane/project completion depends on children."""
        items, edges, inherited = self.db.items, {}, {}
        for item_id in items:
            edges[item_id] = []

        def link(dependent, row, relation):
            edges[dependent].append({"row": row, "relation": relation})

        for dependency in self.db.state["dependencies"]:
            dep, req = items.get(dependency.get("dependent")), items.get(dependency.get("prerequisite"))
            if dep and req and dep.get("deleted") == 0 and req.get("deleted") == 0:
                link(dep["id"], req, "requires")
                if dep["kind"] == "project":
                    inherited.setdefault(dep["id"], []).append(req)
        for row in items.values():
            if row.get("deleted") == 0:
                if row["kind"] in ("lane", "task"):
                    link(row.get("parent"), row, "child")
                if row["kind"] == "task":
                    for req in inherited.get(row.get("project"), []):
                        link(row["id"], req, "project requires")
                replacement = items.get(row.get("superseded_by"))
                if replacement and replacement.get("deleted") == 0:
                    link(row["id"], replacement, "replacement")
        return edges

    def refresh(self, roots):
        edges = self.inputs()
        ids = sorted(self.db.items)
        affected, count, dependents, ready = set(roots), {}, {}, []
        for item_id in ids:
            links = edges[item_id]
            count[item_id] = len(links)
            if not links:
                ready.append(item_id)
            for link in links:
                dependents.setdefault(link["row"]["id"], []).append(item_id)
        # Validate the entire graph before emitting any derived state events.
        index = 0
        while index < len(ready):
            item_id = ready[index]
            index += 1
            for dependent in dependents.get(item_id, []):
                if item_id in affected:
                    affected.add(dependent)
                count[dependent] -= 1
                if count[dependent] == 0:
                    ready.append(dependent)
        if len(ready) != len(ids):
            fail("This change creates a dependency cycle")
        for item_id in ready:
            if item_id in affected:
                recompute(self, self.db.items[item_id], edges[item_id])

    def create(self, args, *, decision_answers=None, mesh_reply=None):
        kind = args.get("kind")
        if kind not in KINDS:
            fail("Choose project, lane, task or comment")
        row = copy(DEFAULTS)
        row["kind"], row["block_id"], row["agent"] = kind, self.block, self.agent
        # These come from a verified handoff, never from a create request.
        if mesh_reply is not None:
            row["mesh_reply"] = mesh_reply
        if decision_answers is not None:
            row["decision_answers"] = decision_answers
        if kind == "project":
            if args.get("parent") is not None:
                fail("A project has no parent")
        else:
            parents = {"lane": PROJECTS, "task": {"lane"}, "comment": BRANCHES}
            parent = self.item(args.get("parent"), parents[kind])
            row["parent"], row["project"] = parent["id"], parent.get("project")
            assign(row, "lane", parent.get("lane"))
        request = args.get("request_id")
        if request is not None:
            if kind != "comment":
                fail("request_id applies only to comments")
            if not isinstance(request, str) or not REQUEST.fullmatch(request):
                fail("request_id must be 16 to 80 letters, digits or hyphens")
            text = system.sha256(clean(args.get("description", ""), "description"))
            posted = self.posted(row["parent"], request, text)
            if posted:
                return posted
        # Only a repeat says since when it may be here: the board's revision before the first try.
        since = args.get("request_since")
        if since is not None:
            if request is None or not is_int(since) or since < 0:
                fail("request_since must be a revision, with a request_id")
            if since < (self.db.state.get("comment_requests_dropped") or 0):
                fail("Too many comments since the first try. Check them before you post again.")
        if kind == "task":
            row["status"] = "backlog"
        for key, value in self.fields(args, row).items():
            assign(row, key, value)
        decisions.initialize(self, row, args)
        if "assignee" in args:
            row.update(assignment.fields(self, row, args["assignee"]))
        if args.get("lead"):
            if kind != "lane":
                fail("Only a lane has a lead")
            row.update(assignment.lead_fields(args["lead"]))
        if kind == "task" and row["status"] in ACTIVE:
            row["owner_block"], row["owner_agent"], row["owner_pane_name"] = self.block, self.agent, self.pane_name
            row["owner_program"] = self.pane_program
        last = self.db.state.get("item_floor") or 0
        for item_id in self.db.items:
            last = max(last, item_id)
        row["id"] = next_id(last)
        if kind in ("project", "lane"):
            row[kind] = row["id"]
        self.db.items[row["id"]] = row
        changes = {}
        for key, value in row.items():
            if not same(value, "") and not same(value, 0):
                changes[key] = pair(None, value)
        event_id = self.log(row, "created", changes)
        if request is not None:
            requests = self.db.state.get("comment_requests") or []
            requests.append({"request": request, "comment": row["id"], "parent": row["parent"],
                             "block": self.pane(), "text": text, "revision": event_id})
            if len(requests) > REQUESTS_KEPT:
                self.db.state["comment_requests_dropped"] = requests[-REQUESTS_KEPT - 1]["revision"]
            self.db.state["comment_requests"] = requests[-REQUESTS_KEPT:]
        if kind != "comment":
            self.refresh([row["id"]])
        return self.item(row["id"])

    def pane(self):
        """The author's block without its computer. The same pane can come over another route the next time."""
        return self.block.split("@")[0]

    def posted(self, parent, request, text):
        """The comment made by an earlier try of the same request, whose answer got lost. The board's state keeps this,
        so it outlives edits and a removed file and appears in no reply. A deleted comment is only named."""
        for old in self.db.state.get("comment_requests") or []:
            if old["request"] != request:
                continue
            if old["parent"] != parent or old["block"] != self.pane():
                fail("This request_id belongs to another comment")
            answer = {"repeated": True, "same_text": old["text"] == text}
            row = self.db.items.get(old["comment"])
            if row is None or row.get("deleted") != 0:
                return dict(answer, id=old["comment"], kind="comment", parent=parent, deleted=1)
            return dict(self.item(row["id"]), **answer)
        return None

    def delete_project(self, item):
        if item["kind"] != "project":
            fail("Only projects can be deleted")
        db, pid, affected = self.db, item["id"], []
        removed = {key for key, row in db.items.items() if row.get("project") == pid}
        for item_id, links in self.inputs().items():
            if db.items[item_id].get("project") != pid:
                for link in links:
                    if link["row"].get("project") == pid:
                        affected.append(item_id)
                        break
        db.swept.update(attachments.named(a.get("location")) for a in db.state.get("artifacts") or []
                        if a.get("item") in removed)
        db.swept.discard(None)
        links = []
        for link in db.state["dependencies"]:
            dep, req = db.items.get(link.get("dependent")), db.items.get(link.get("prerequisite"))
            if dep and req and req.get("project") == pid and dep.get("project") != pid and dep.get("deleted") == 0:
                self.log(dep, "undepend", {"requires": pair(req["id"], None)})
            if link.get("dependent") not in removed and link.get("prerequisite") not in removed:
                links.append(link)
        db.state["dependencies"] = links
        for name, field in (("watches", "item"), ("task_scopes", "task"), ("artifacts", "item"),
                            ("coordinators", "project"), ("project_read_positions", "project"),
                            ("reminders", "project"), ("teams", "project"), ("comment_requests", "comment"),
                            ("inquiry_receipts", "comment")):
            rows = db.state.get(name) or []
            if name == "reminders" and rows:
                db.state["reminder_floor"] = max(db.state.get("reminder_floor", 0), max(r["id"] for r in rows))
            db.state[name] = [r for r in rows if r.get(field) not in removed]

        # Keep only the structural keys needed to resume a tree cursor or close
        # an open record. IDs and revisions must never point at different work.
        restructure.bury(db, removed)
        db.purged_events.update(k for k, e in db.events.items() if e.get("project") == pid or e.get("item") in removed)
        for key in db.purged_events:
            db.events.pop(key, None)
        db.state["reminder_deliveries"] = [d for d in db.state.get("reminder_deliveries", [])
                                           if d.get("event") not in db.purged_events]
        db.revision = db.state["event_floor"] = next_id(db.revision)
        self.refresh(affected)
        return {"deleted": pid}

    def update(self, item, args, action="updated"):
        if not any(key in EDITABLE for key in args):
            fail("Specify a field to update")
        values = self.fields(args, item)
        if item["kind"] == "task":
            decisions.transition(item, values, action == timeouts.RESET)
            # A returned claim reopens the queue. Exhausted returns go to the user.
            state = values.get("status")
            if (state in CLOSED or (state == decisions.PENDING and item["status"] != decisions.PENDING)
                    or (state in ("todo", "backlog") and scheduling.holding(item))):
                values.update(assignment.CLEAR)
        state = values.get("status")
        if state in ("todo", "backlog") or (state == "blocked" and item.get("status") in CLOSED):
            values["owner_block"], values["owner_agent"], values["owner_pane_name"] = "", "", ""
        elif state in ACTIVE and (item.get("owner_block") == "" or item.get("status") in CLOSED):
            assignment.check(self, item)
            values["owner_block"], values["owner_agent"], values["owner_pane_name"] = (
                self.block, self.agent, self.pane_name)
        if self.change(item, values, action) and (args.get("status") is not None
                                                     or args.get("superseded_by") is not None):
            self.refresh([item["id"]])

    def dependency(self, item, op, args):
        if item["kind"] not in ("task", "project"):
            fail("Dependencies belong to tasks or projects")
        req = self.item(args.get("requires"), {item["kind"]})["id"]
        links = self.db.state["dependencies"]
        found = next((i for i, link in enumerate(links)
                      if link.get("dependent") == item["id"] and link.get("prerequisite") == req), None)
        if op == "depend":
            if found is not None:
                return
            links.append({"dependent": item["id"], "prerequisite": req})
            self.log(item, op, {"requires": pair(None, req)})
        else:
            if found is None:
                return
            del links[found]
            self.log(item, op, {"requires": pair(req, None)})
        roots = [item["id"]]
        if item["kind"] == "project":
            roots += [task["id"] for task in self.rows("task", {"project": item["id"]})]
        self.refresh(roots)

    def cancel(self, item):
        if item["kind"] == "task":
            tasks = [item]
        elif item["kind"] == "lane":
            tasks = self.rows("task", {"parent": item["id"]})
        else:
            fail("Only a task or lane can be cancelled")
        for task in tasks:
            if task.get("status") not in CLOSED:
                self.update(self.item(task["id"]), {"status": "cancelled"})

    def mutate(self, op, args):
        if op == "create":
            return timeouts.annotate(self.db, self.create(args))
        item = self.item(args.get("id"))
        version(item, args)
        if op == "delete":
            return self.delete_project(item)
        if op in ("merge_projects", "merge_lanes", "compact"):
            result = getattr(restructure, op)(self, item, args)
            if "item" in result:
                timeouts.annotate(self.db, result["item"])
            return result
        if op == "cancel":
            self.cancel(item)
        elif op == "update":
            self.update(item, args)
        elif op == "give":
            assignment.give(self, item, args)
        else:
            self.dependency(item, op, args)
        return timeouts.annotate(self.db, self.item(item["id"]))

    def page(self, rows, args, newest=False, order=None):
        limit = page_size(args)
        before = order or (descending if newest else ascending)
        boundary = None
        if args.get("cursor") is not None:
            cursor = number(args["cursor"], "cursor")
            boundary = self.item(cursor, None, True) if order else {"id": cursor}
        selected = [row for row in rows if boundary is None or before(boundary, row)]
        selected = ordered(selected, before)
        result = [copy(row) for row in selected[:limit]]
        page = {"items": result, "count": len(result)}
        if len(selected) > limit:
            page["next_cursor"] = result[limit - 1]["id"]
        return page

    def listing(self, args):
        if args.get("kind") not in KINDS:
            fail("Specify the kind to list")
        filters = {}
        for key in ("parent", "project", "lane"):
            if args.get(key) is not None:
                filters[key] = number(args[key], key)
        if args.get("status") is not None:
            state = "superseded" if args["status"] == "superseeded" else args["status"]
            if state not in STATUSES and state not in ("open", "unmet prerequisites"):
                fail("Unknown status")
            filters["status" if state == decisions.PENDING else "effective_status"] = state
        rows = [row for row in self.rows(args["kind"], filters) if visible(row, args)]
        page = self.page(rows, args, args["kind"] == "comment")
        if args["kind"] == "task":
            for item in page["items"]:
                timeouts.annotate(self.db, item)
        return page

    def projects(self, args):
        rows = [row for row in self.rows("project") if visible(row, args)]

        def order(a, b):
            a_closed, b_closed = a.get("effective_status") in CLOSED, b.get("effective_status") in CLOSED
            if a_closed != b_closed:
                return not a_closed
            return a["id"] > b["id"]
        page = self.page(rows, args, False, order)
        coordination.mark_watches(self, page["items"])
        return page

    def live_project(self, row):
        # Older boards and projects removed outside the viewer can still
        # contain archived records and events on disk.
        project = self.db.items.get(row.get("project"))
        return project is not None and not project.get("deleted")

    def scoped_events(self, args):
        all_events = (e for e in events(self.db) if self.live_project(e))
        if args.get("id") is None:
            return list(all_events)
        item = self.item(args["id"], None, True)
        container = item["kind"] in ("lane", "project")
        if container:
            return [e for e in all_events if e.get(item["kind"]) == item["id"]]
        return [e for e in all_events if e.get("parent") == item["id"] or e.get("item") == item["id"]]

    def history(self, args):
        page = self.page(self.scoped_events(args), args, True)
        page["items"] = [event_record(event) for event in page["items"]]
        return page

    def prerequisites(self, item, edges=None):
        rows = []
        for link in (edges if edges is not None else self.inputs())[item["id"]]:
            if link["relation"] in ("requires", "project requires"):
                r = link["row"]
                rows.append({"id": r["id"], "kind": r["kind"], "title": r.get("title"),
                             "effective_status": r.get("effective_status"), "satisfied": r.get("satisfied"),
                             "relation": link["relation"]})
        return rows

    def dependencies(self, args):
        return self.page(self.prerequisites(self.item(args.get("id"), {"task", "project"})), args)

    def relations(self, item):
        """Both ends of each link in this snapshot, without the list preview limit."""
        edges = self.inputs()
        rows = []

        def add(row, relation, scope=None):
            entry = {key: row[key] for key in ("id", "kind", "title", "effective_status", "satisfied")}
            entry["relation"] = relation
            if relation in ("requires", "project requires", "required by"):
                dependent, prerequisite = (row, item) if relation == "required by" else (item, row)
                entry["unmet"] = dependent["effective_status"] == "unmet prerequisites" and not prerequisite["satisfied"]
            if scope:
                entry.update({key: value for key, value in scope.items()
                              if key in ("repo", "path") or key.startswith("owner_")})
            rows.append(entry)

        for link in edges[item["id"]]:
            if link["relation"] != "child":
                add(link["row"], link["relation"])
        # A project link is inherited by its tasks. Show the referring project
        # just once on the other end, not one row for every task in it.
        reverse = {"requires": "required by", "replacement": "replaces"}
        for dependent, links in edges.items():
            for link in links:
                if link["row"]["id"] == item["id"] and link["relation"] in reverse:
                    add(self.db.items[dependent], reverse[link["relation"]])
        if item["kind"] == "task":
            for scope in scheduling.conflicts(self, item["id"]):
                add(self.db.items[scope["task"]], "conflict", scope)

        def order(row):
            # Put what holds this task up first, then the work waiting on it.
            if row.get("unmet"):
                rank = 1 if row["relation"] == "required by" else 0
            else:
                rank = 2 if row["relation"] == "conflict" else 3
            return rank, row["relation"], row["id"], row.get("repo", ""), row.get("path", "")

        return sorted(rows, key=order)

    def activity(self, item, comments, history, include_timeline=False):
        decisions.context(self, item)
        comments = self.page(comments, {"limit": 2}, True)
        if comments["count"] > 0:
            item["recent_comments"] = []
            for r in comments["items"]:
                body, truncated = prefix(r.get("description") or "", 240)
                entry = {"agent": r.get("agent"), "block_id": r.get("block_id"), "pane_name": r.get("pane_name"),
                         "body": body}
                if r.get("pane_program"):
                    entry["pane_program"] = r["pane_program"]
                if truncated:
                    entry["truncated"] = True
                item["recent_comments"].append(entry)
        # The audit index is already in ID order. Read this record's events
        # once for both the API's raw history and the viewer's timeline.
        if include_timeline:
            visible = filter(timeline.visible, reversed(history))
            item["recent_activity"] = [timeline.contribution(self, event, details=True) for event in islice(visible, 6)]
            if next(visible, None):
                item["more_activity"] = True
        item["recent_history"] = []
        for event in islice(reversed(history), 2):
            e = event_record(event)
            change = e["changes"].get("effective_status") or e["changes"].get("status") or {}
            state = change.get("after")
            entry = {"action": e.get("action"), "kind": e.get("kind"), "item": e.get("item"),
                     "agent": e.get("agent"), "block_id": e.get("block_id"), "pane_name": e.get("pane_name"),
                     "at": e.get("at"), "pane_program": e.get("pane_program")}
            if state is not None and state != "":
                entry["status"] = state
            item["recent_history"].append({k: v for k, v in entry.items() if v is not None})

    def tree_activity(self, rows):
        """Collect the visible rows' previews in one pass over each source."""
        if not rows:
            return
        comments = {row["id"]: [] for row in rows}
        history = {row["id"]: deque(maxlen=2) for row in rows}
        for row in self.db.items.values():
            if row["kind"] == "comment" and not row["deleted"] and row.get("parent") in comments:
                comments[row["parent"]].append(row)
        for event in events(self.db):
            if self.live_project(event):
                # The parent can also be the lane or project. Count it once.
                for key in {event.get(field) for field in coordination.ANCESTORS}:
                    if key in history:
                        history[key].append(event)
        edges = None
        for item in rows:
            if item.get("effective_status") == "unmet prerequisites" and edges is None:
                edges = self.inputs()
            self.tree_properties(item, edges)
            self.activity(item, comments[item["id"]], history[item["id"]])

    def tree_properties(self, item, edges):
        if item.get("effective_status") == "unmet prerequisites":
            found, count = None, 0
            for r in self.prerequisites(item, edges):
                if r["satisfied"] == 0:
                    count += 1
                    if (found is None or (r["kind"] == "task" and found["kind"] == "project")
                            or (r["kind"] == found["kind"] and r["id"] < found["id"])):
                        found = r
            if found:
                item["blocker"] = {"id": found["id"], "kind": found["kind"],
                                   "title": prefix(found["title"], 160)[0], "count": count}
        timeouts.annotate(self.db, item)
        if item["kind"] == "project":
            item["coordinator"] = coordination.coordinator(self, item["id"])

    def tree(self, args, project):
        folded = set()
        fold_list = args.get("folded")
        if fold_list is None:
            fold_list = ""
        for token in [part for part in clean(fold_list, "folded").split(",") if part]:
            text = trim(token)
            digits = text[1:] if text.startswith("+") else text
            value = int(digits) if digits.isdigit() and digits.isascii() else None
            folded.add(number(value, "folded ID"))
        rows, last_child = [], {}
        for row in self.db.items.values():
            if (row["kind"] != "comment" and row.get("deleted") == 0
                    and (not project or row.get("project") == project) and visible(row, args)
                    and not ((row["kind"] != "project" and row.get("project") in folded)
                             or (row["kind"] == "task" and row.get("lane") in folded))):
                rows.append(row)
                if row.get("parent") is not None:
                    last_child[row["parent"]] = max(last_child.get(row["parent"], 0), row["id"])
        if args.get("cursor") is not None:
            cursor = self.item(args["cursor"], BRANCHES, True)
            if project and cursor.get("project") != project:
                fail("Cursor belongs to another project")
        result = self.page(rows, args, False, tree_order)
        timeline.project_feeds(self, result["items"])
        head = result["items"][0] if result["items"] else None
        if head and head["kind"] != "project":
            result["context"] = [self.item(head["project"])]
            if head["kind"] == "task":
                result["context"].append(self.item(head["lane"]))
        visible_rows = result.get("context", []) + result["items"]
        self.tree_activity(visible_rows)
        for item in visible_rows:
            if item.get("parent") is not None:
                item["last_child"] = last_child.get(item["parent"]) == item["id"]
        coordination.mark_watches(self, visible_rows)
        return result

    def search(self, args):
        needle = casefold(trim(clean(args.get("query"), "query")))
        if needle == "":
            fail("Enter a search query")
        if args.get("tab") == "tree":
            project = self.item(args["id"], PROJECTS)["id"] if args.get("id") is not None else None
            rows = []
            for row in self.db.items.values():
                subject = self.db.items.get(row.get("parent")) if row["kind"] == "comment" else row
                if (row.get("deleted") == 0 and (not project or row.get("project") == project)
                        and visible(subject or {}, args)):
                    text = " ".join(lua_string(part) for part in (
                        row["kind"], "#%d" % row["id"], row.get("title"), row.get("description"),
                        row.get("effective_status"), row.get("decision_request"), row.get("assignee"),
                        assignment.name(row.get("assignee")), row.get("lead"), assignment.name(row.get("lead")),
                        row.get("agent"), row.get("owner_agent"), row.get("pane_name"), row.get("owner_pane_name")))
                    if contains(text, needle):
                        rows.append(row)
            result = self.page(rows, args)
            self.tree_activity(result["items"])
            coordination.mark_watches(self, result["items"])
            return result
        # Each tab has its own visibility and continuation rules. Its first batch
        # of hits may be many pages beyond the current viewport.
        page = copy(args)
        page.pop("query", None)
        while True:
            data = self.screen(page)
            if data.get("deleted"):
                fail("Record was deleted")
            hits = []
            for row in data.get("items") or []:
                for key in SEARCH_KEYS:
                    value = row.get(key)
                    if value is None or value is False or (
                            not isinstance(value, bool) and isinstance(value, (int, float)) and value == 0):
                        continue
                    text = search_literal(value) if isinstance(value, (list, dict)) else lua_string(value)
                    if contains(text, needle) or key in ("assignee", "lead") and contains(assignment.name(text), needle):
                        hits.append(row)
                        break
            if hits or data.get("next_cursor") is None:
                out = {"items": hits, "count": len(hits)}
                if data.get("next_cursor") is not None:
                    out["next_cursor"] = data["next_cursor"]
                return out
            page["cursor"] = data["next_cursor"]

    def revision(self, args):
        revision = self.db.revision
        result = {"revision": revision}
        item = self.db.items.get(args.get("id"))
        if item and not self.live_project(item):
            return dict(result, deleted=True)
        since = args.get("since")
        if since is not None:
            if not is_int(since) or since < 0:
                fail("since must be a nonnegative event ID")
            if since < revision:
                found = timeline.page(self, {k: v for k, v in (("id", args.get("id")), ("limit", 1))
                                             if v is not None}, since)["items"]
                if found:
                    e = found[0]
                    result["activity"] = {"id": e["id"], "agent": e.get("agent"), "pane_name": e.get("pane_name"),
                                          "pane_program": e.get("pane_program", ""), "block_id": e.get("block_id"),
                                          "summary": e.get("summary"), "subject_id": e.get("subject_id"),
                                          "subject_title": e.get("subject_title")}
        return result

    def screen(self, args):
        revision = self.revision(args)
        _, watch_revision = coordination.watch_state(self)
        if watch_revision != 0:
            revision["watch_revision"] = watch_revision
        if args.get("since") == revision["revision"] and first(args.get("since_watch"), 0) == watch_revision:
            return revision
        page = {key: args[key] for key in ("limit", "cursor") if args.get(key) is not None}
        header = None
        if args.get("id") is not None:
            header = self.item(args["id"], None, True)
            if header.get("deleted") != 0:
                revision["deleted"] = True
                return revision
            page["id"] = header["id"]
        tab = args.get("tab")
        if tab is None:
            tab = "tree" if not header else ("details" if header["kind"] == "comment" else "work")
        project_view = not header or header["kind"] == "project"
        if project_view and tab in ("tree", "decisions"):
            revision["decision_count"] = sum(
                1 for row in self.db.items.values() if row.get("kind") == "task" and not row["deleted"]
                and row["status"] == decisions.PENDING and (not header or row["project"] == header["id"]))
        if tab == "projects" and not header:
            result = self.projects(args)
        elif tab == "tree" and project_view:
            result = self.tree(args, header and header["id"])
        elif tab == "decisions" and project_view:
            filters = {"status": decisions.PENDING}
            if header:
                filters["project"] = header["id"]
            result = self.page(self.rows("task", filters), page)
            for item in result["items"]:
                decisions.context(self, item)
        elif tab == "ready" and project_view:
            if header:
                page["project"] = header["id"]
            result = scheduling.ready_page(self, page)
            coordination.mark_watches(self, result["items"])
        elif tab in ("scopes", "conflicts") and header:
            result = scheduling.run(self, tab, page)
        elif tab == "inbox" and project_view:
            if header:
                page["project"] = header["id"]
            result = coordination.notification_page(self, page)
        elif tab == "artifacts" and header:
            result = coordination.run(self, "artifacts", page)
        elif tab == "details" and header:
            self.activity(header, self.rows("comment", {"parent": header["id"]}), self.scoped_events(page),
                          include_timeline=header["kind"] != "comment")
            if header["kind"] in ("task", "project"):
                header["relations"] = self.relations(header)
            result = {}
        elif tab == "timeline":
            if args.get("actor_event") is not None:
                page["actor_event"] = args["actor_event"]
            result = timeline.page(self, page)
        elif tab == "history":
            result = self.history(page)
        elif tab == "dependencies":
            result = self.dependencies(page)
        else:
            child_kind = {"project": "lane", "lane": "task", "task": "comment"}
            if tab == "comments" and header:
                page["kind"] = "comment"
            elif tab == "work" and (not header or header["kind"] != "comment"):
                page["kind"] = child_kind.get(header["kind"]) if header else "project"
            else:
                fail("Unknown view")
            if header:
                page["parent"] = header["id"]
            if args.get("hide_finished") is not None:
                page["hide_finished"] = args["hide_finished"]
            result = self.listing(page)
            for item in result["items"] if page["kind"] in timeouts.HOLDERS else ():
                timeouts.annotate(self.db, item)
        result.update(revision)
        if header:
            timeouts.annotate(self.db, header)
            coordination.mark_watches(self, [header])
            if header["kind"] == "project":
                header["coordinator"] = coordination.coordinator(self, header["id"])
            result["item"] = header
        return result

    def read(self, op, args):
        if op == "show":
            # Hold the lock for one snapshot instead of queuing five more
            # reads behind the board and any open decision editors.
            item = self.read("get", args)
            pages = {key: self.run(dict(request, limit=100)) for key, request in show_lists(item).items()}
            return {"item": item, "pages": pages}
        if op == "get":
            item = self.item(args.get("id"))
            decisions.context(self, item)
            if item["kind"] == "project":
                item["coordinator"] = coordination.coordinator(self, item["id"])
            return timeouts.annotate(self.db, item)
        if op == "event":
            row = self.db.events.get(number(args.get("id"), "id"))
            if not row or not self.live_project(row):
                fail("No matching history entry")
            event = event_record(row)
            if args.get("live"):
                event["revision"] = self.db.revision
            return event
        if op == "timeline":
            return timeline.page(self, args)
        if op == "list":
            return self.listing(args)
        if op == "dependencies":
            return self.dependencies(args)
        if op == "history":
            return self.history(args)
        if op == "revision":
            return self.revision(args)
        if op == "screen":
            return self.screen(args)
        if op == "search":
            return self.search(args)
        fail("Unknown read operation")

    def run(self, request):
        if not isinstance(request, dict):
            fail("Expected a JSON object")
        op = request.get("op")
        if op not in OPTIONS:
            fail("Choose an operation: " + ", ".join(sorted(OPTIONS)))
        args = {key: value for key, value in request.items() if key != "op"}
        unknown = sorted(str(key) for key in args if key not in OPTIONS[op])
        if unknown:
            fail("Unknown field for " + op + ": " + ", ".join(unknown))
        # A JSON null is a value of the wrong type, except for a watch's since.
        for key in sorted(key for key, value in args.items() if value is None):
            if op == "watch" and key == "since":
                del args[key]
            else:
                fail(key + " cannot be null")
        if args.get("limit") is not None:
            page_size(args)
        for key in ("cursor", "id", "actor_event", "from"):
            if args.get(key) is not None:
                number(args[key], key)
        for key in ("folded", "tab"):
            if args.get(key) is not None:
                clean(args[key], key)
        for key in ("hide_finished", "live", "join_lanes", "dry_run"):
            if args.get(key) is not None and not isinstance(args[key], bool):
                fail(key + " must be a boolean")
        if args.get("since_watch") is not None and (not is_int(args["since_watch"]) or args["since_watch"] < 0):
            fail("since_watch must be a nonnegative watch revision")
        if args.get("timeout") is not None and (not is_int(args["timeout"]) or not 0 <= args["timeout"] <= 60):
            fail("timeout must be 0 through 60 seconds")
        if is_write(op):
            if not isinstance(self.block, str) or not (self.block.startswith("block:") and len(self.block) > 6):
                fail("A mutation needs its originating Rex block")
            self.agent = clean(self.agent, "agent")
            if op in team.OPTIONS:
                return response(team.run(self, op, args))
            if op in decisions.OPTIONS:
                return response(decisions.run(self, op, args))
            if op in timeouts.OPTIONS:
                return response(timeouts.run(self, op, args))
            if self.db.state.get("teams"):
                team.guard(self, op, args)
        if op in REMINDERS:
            from . import reminders
            result = reminders.run(self, op, args)
        elif op in SCHEDULED:
            result = scheduling.run(self, op, args)
        elif op in attachments.OPS:
            result = attachments.run(self, op, args)
        elif op in COORDINATED:
            result = coordination.run(self, op, args)
        elif is_write(op):
            result = self.mutate(op, args)
        else:
            result = self.read(op, args)
        return response(result)
