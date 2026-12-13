"""Transactional JSON API for the Rex agent task tracker."""
import json
import re
import sys
from datetime import datetime, timezone
from graphlib import CycleError, TopologicalSorter
from files import DEFAULTS, connect

import coordination
import reminders
import repository
import scheduling
import timeline
import transport
from task_values import event_record, fail, number, page_size

CLOSED = {"done", "cancelled", "superseded"}
STATUSES = CLOSED | {"backlog", "todo", "blocked", "in progress", "in review", "integrating"}
KINDS = {"project", "lane", "task", "comment"}
READS = {"search", "reminders", "get", "list", "dependencies", "revision", "history", "timeline", "event", "screen"} | coordination.READS | scheduling.READS
PAGING = {"limit", "cursor"}
FIELDS = {"title", "description", "color", "icon", "status", "superseded_by"}
OPTIONS = {
    "create": FIELDS | {"kind", "parent"}, "update": FIELDS | {"id", "version"},
    "delete": {"id", "version"},
    "depend": {"id", "requires"}, "undepend": {"id", "requires"},
    "get": {"id"}, "list": PAGING | {"kind", "parent", "project", "lane", "status"},
    "dependencies": PAGING | {"id"}, "history": PAGING | {"id"}, "event": {"id", "live"},
    "timeline": PAGING | {"id", "actor_event"},
    "search": PAGING | {"id", "tab", "actor_event", "query", "hide_finished"},
    "screen": PAGING | {"id", "tab", "since", "since_watch", "folded", "actor_event", "timeout", "hide_finished"},
    "revision": {"id", "since", "timeout"},
    **coordination.OPTIONS, **scheduling.OPTIONS, **reminders.OPTIONS,
}


def clean(value, key):
    if not isinstance(value, str):
        fail(f"{key} must be text")
    if key == "pane_name":
        # Terminal titles can include control characters or a Codex activity spinner.
        value = re.sub(r"[\x00-\x1f\x7f-\x9f]+", " ", value).strip()
        return re.sub(r"^[\u2800-\u28ff]\s+", "", value)
    if key in {"title", "agent", "icon"}:
        value = value.strip()
        if any(ord(c) < 32 or 127 <= ord(c) <= 159 for c in value):
            fail(f"{key} must be a single line")
    if key in {"agent", "title"} and not value:
        fail(f"{key} cannot be empty")
    if key == "color" and value and not re.fullmatch(r"#[0-9a-fA-F]{6}", value):
        fail("color must be #RRGGBB or empty")
    return value


def status(value):
    if value == "superseeded":
        return "superseded"
    if value not in STATUSES:
        fail("status must be one of " + ", ".join(sorted(STATUSES)))
    return value


class Tracker:
    def __init__(self, db, block="", agent="", pane_name=""):
        self.db, self.block, self.agent = db, block, agent
        self.pane_name = clean(pane_name, "pane_name")

    def item(self, item_id, kinds=KINDS, archived=False):
        row = self.db.items.get(number(item_id, "id"))
        if not row or row["kind"] not in kinds or (row["deleted"] and not archived):
            fail("No matching item #" + str(item_id))
        return dict(row)

    def rows(self, kind, **matches):
        return (r for r in self.db.items.values() if r["kind"] == kind and not r["deleted"]
                and all(r[k] == v for k, v in matches.items()))

    def log(self, row, action, changes):
        self.db.revision += 1
        event = {k: row[k] for k in ("project", "lane", "parent", "kind")}
        event.update(id=self.db.revision, item=row["id"], action=action, agent=self.agent,
                     pane_name=self.pane_name, block_id=self.block, changes=changes,
                     at=datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z"))
        self.db.events[event["id"]] = event
        self.db.items[row["id"]].update(version=event["id"], block_id=self.block,
                                        agent=self.agent, pane_name=self.pane_name)
        return event["id"]

    def archive_file(self, item_id, index):
        _, kind, project, lane, parent, title = index
        row = dict(DEFAULTS)
        for event in self.db.events.values():
            if event["item"] == item_id:
                row.update({k: pair[1] for k, pair in event["changes"].items() if k in DEFAULTS})
        row.update(id=item_id, kind=kind, project=project, lane=lane, parent=parent, title=title, deleted=1)
        self.db.items[item_id] = row
        self.db.state.setdefault("removed_files", {})[str(item_id)] = row
        if kind == "project":
            for reminder in self.db.state["reminders"]:
                if reminder["project"] == item_id and reminder["status"] == "scheduled":
                    reminder["status"] = "cancelled"
        self.log(row, "deleted", {"deleted": [0, 1]})

    def record_file_edit(self, row, new):
        # Recover previous values from the audit so manual renames and priority
        # edits keep historical titles and queue cursors meaningful.
        fields = FIELDS | {"parent", "project", "lane", "priority"}
        previous = {}
        if not new:
            for event in self.db.events.values():
                if event["item"] == row["id"]:
                    previous.update({k: v[1] for k, v in event["changes"].items() if k in fields})
        changes = {k: [previous.get(k), row[k]] for k in fields if row[k] != previous.get(k)}
        self.fields({k: row[k] for k in FIELDS if k in {"title", "description", "color", "icon"}
                     and (row["kind"] != "comment" or k == "description")}, row)
        if row["kind"] == "task":
            status(row["status"])
            self.fields({"status": row["status"]}, row)
            if row["superseded_by"] is not None:
                self.item(row["superseded_by"], {"task"}, archived=True)
            scheduling.check_reservation(self, row)
        actor = Tracker(self.db, row["block_id"] or "files", row["agent"] or "File edit", row["pane_name"]) if new else self
        actor.log(row, "created" if new else "updated", changes)

    def change(self, item, fields, action):
        changes = {k: [item[k], v] for k, v in fields.items() if item[k] != v}
        if changes:
            row = self.db.items[item["id"]]
            row.update(fields)
            if {"status", "owner_block"} & changes.keys():
                scheduling.check_reservation(self, row)
            self.log(row, action, changes)
        return bool(changes)

    def inputs(self):
        edges = {i: [] for i in self.db.items}
        inherited = {}
        for link in self.db.state["dependencies"]:
            dep, req = (self.db.items[link[k]] for k in ("dependent", "prerequisite"))
            if not dep["deleted"] and not req["deleted"]:
                edges[dep["id"]].append((req, "requires"))
                if dep["kind"] == "project":
                    inherited.setdefault(dep["id"], []).append((req, "project requires"))
        for row in self.db.items.values():
            if row["deleted"]:
                continue
            if row["kind"] in {"lane", "task"}:
                edges[row["parent"]].append((row, "child"))
            if row["kind"] == "task":
                edges[row["id"]].extend(inherited.get(row["project"], ()))
            if row["superseded_by"]:
                replacement = self.db.items[row["superseded_by"]]
                if not replacement["deleted"]:
                    edges[row["id"]].append((replacement, "replacement"))
        return edges

    def refresh(self, roots):
        edges = self.inputs()
        affected = set(roots)
        graph = TopologicalSorter({i: [r["id"] for r, _ in dependencies]
                                   for i, dependencies in edges.items()})
        try:
            order = list(graph.static_order())
        except CycleError:
            fail("This change creates a dependency cycle")
        for i in order:
            links = edges[i]
            if i not in affected and not any(r["id"] in affected for r, _ in links):
                continue
            affected.add(i)
            item = self.db.items[i]
            if item["deleted"] or item["kind"] == "comment":
                continue
            children = [r for r, relation in links if relation == "child"]
            total = len(children)
            completed = sum(r["effective_status"] in CLOSED for r in children)
            unmet = any(not r["satisfied"] for r, rel in links if rel in {"requires", "project requires"})
            waiting = any(not r["satisfied"] for r, rel in links if rel == "replacement")
            state = item["status"]
            if item["kind"] in {"project", "lane"}:
                state = "done" if total and total == completed else "open"
            if unmet and (item["kind"] == "project" or state not in CLOSED):
                state = "unmet prerequisites"
            satisfied = state == "done" or (state == "superseded" and not waiting)
            self.change(item, {"effective_status": state, "satisfied": int(satisfied),
                               "total": total, "completed": completed}, "state")

    def fields(self, args, item):
        kind = item["kind"]
        fields = {}
        for key in FIELDS & args.keys():
            if key in {"status", "superseded_by"}:
                if kind != "task":
                    fail(f"{key} applies only to tasks")
                if key == "status":
                    fields[key] = status(args[key])
                else:
                    fields[key] = self.item(args[key], {"task"})["id"]
            else:
                if kind == "comment" and key != "description":
                    fail("Comments use description for the body")
                fields[key] = clean(args[key], key)
        if kind == "comment" and not fields.get("description", item.get("description", "")).strip():
            fail("A comment needs a body")
        if kind != "comment" and not fields.get("title", item.get("title", "")):
            fail("A title is required")
        if kind == "task":
            state = fields.get("status", item.get("status", "backlog"))
            if state == "superseded":
                if not fields.get("superseded_by", item.get("superseded_by")):
                    fail("A superseded task needs superseded_by")
            elif "superseded_by" in fields:
                fail("Set status to superseded when specifying superseded_by")
            else:
                fields["superseded_by"] = None
        return fields

    def create(self, args):
        kind = args.get("kind")
        if kind not in KINDS:
            fail("Choose project, lane, task or comment")
        data = {"kind": kind, "block_id": self.block, "agent": self.agent}
        if kind == "project":
            if "parent" in args:
                fail("A project has no parent")
        else:
            parents = {"lane": {"project"}, "task": {"lane"}, "comment": {"project", "lane", "task"}}
            parent = self.item(args.get("parent"), parents[kind])
            data.update(parent=parent["id"], project=parent["project"], lane=parent["lane"])
        if kind == "task":
            data["status"] = "backlog"
        data.update(self.fields(args, data))
        if kind == "task" and data["status"] in {"in progress", "in review", "integrating"}:
            data.update(owner_block=self.block, owner_agent=self.agent, owner_pane_name=self.pane_name)
        item_id = max(self.db.state.get("item_floor", 0), max(self.db.items, default=0)) + 1
        row = dict(DEFAULTS, parent=None, project=None, lane=None, id=item_id)
        row.update(data)
        if kind in {"project", "lane"}:
            row[kind] = item_id
        self.db.items[item_id] = row
        row = self.item(item_id)
        self.log(row, "created", {k: [None, v] for k, v in row.items() if v not in ("", None, 0)})
        if kind != "comment":
            self.refresh([item_id])
        return self.item(item_id)

    def delete_project(self, item):
        if item["kind"] != "project":
            fail("Only projects can be deleted")
        pid = item["id"]
        for reminder in self.db.state["reminders"]:
            if reminder["project"] == pid and reminder["status"] == "scheduled":
                reminder["status"] = "cancelled"
        affected = [i for i, links in self.inputs().items() if self.db.items[i]["project"] != pid
                    and any(r["project"] == pid for r, _ in links)]
        links = self.db.state["dependencies"]
        for link in links.copy():
            dep, req = (self.db.items[link[k]] for k in ("dependent", "prerequisite"))
            if req["project"] == pid and dep["project"] != pid and not dep["deleted"]:
                self.log(dep, "undepend", {"requires": [req["id"], None]})
                links.remove(link)
        for row in sorted(self.db.items.values(), key=lambda r: r["id"]):
            if row["project"] == pid and not row["deleted"]:
                self.change(row, {"deleted": 1}, "deleted")
        self.refresh(affected)
        return {"deleted": pid}

    def mutate(self, op, args):
        if op == "create":
            return self.create(args)
        item = self.item(args.get("id"))
        if "version" in args and number(args["version"], "version") != item["version"]:
            fail("Version changed. Read the item and retry")
        if op == "delete":
            return self.delete_project(item)
        if op == "update":
            if not (FIELDS & args.keys()):
                fail("Specify a field to update")
            fields = self.fields(args, item)
            if "status" in fields and fields["status"] in {"todo", "backlog"}:
                fields.update(owner_block="", owner_agent="", owner_pane_name="")
            elif fields.get("status") == "blocked" and item["status"] in CLOSED:
                fields.update(owner_block="", owner_agent="", owner_pane_name="")
            elif fields.get("status") in {"in progress", "in review", "integrating"} and (
                    not item["owner_block"] or item["status"] in CLOSED):
                fields.update(owner_block=self.block, owner_agent=self.agent, owner_pane_name=self.pane_name)
            changed = self.change(item, fields, "updated")
            if changed and {"status", "superseded_by"} & args.keys():
                self.refresh([item["id"]])
        else:
            if item["kind"] not in {"task", "project"}:
                fail("Dependencies belong to tasks or projects")
            req = self.item(args.get("requires"), {item["kind"]})["id"]
            pair = dict(dependent=item["id"], prerequisite=req)
            links = self.db.state["dependencies"]
            changed = (op == "depend") != (pair in links)
            if changed:
                if op == "depend":
                    links.append(pair)
                else:
                    links.remove(pair)
                self.log(item, op, {"requires": [None, req] if op == "depend" else [req, None]})
                # Project prerequisites are also inputs of every task in that project.
                roots = [item["id"]]
                if item["kind"] == "project":
                    roots.extend(r["id"] for r in self.rows("task", project=item["id"]))
                self.refresh(roots)
        return self.item(item["id"])

    def page(self, rows, args, *, newest=False, order=None):
        limit = page_size(args)
        key = order or (lambda row: row["id"])
        if "cursor" in args:
            cursor = number(args["cursor"], "cursor")
            if order:
                boundary = key(self.item(cursor, archived=True))
            else:
                boundary = cursor
            rows = (r for r in rows if (key(r) < boundary if newest else key(r) > boundary))
        result = sorted(rows, key=key, reverse=newest)[:limit + 1]
        page = {"items": [dict(r) for r in result[:limit]], "count": min(limit, len(result))}
        if len(result) > limit:
            page["next_cursor"] = result[limit - 1]["id"]
        return page

    def listing(self, args):
        kind = args.get("kind")
        if kind not in KINDS:
            fail("Specify the kind to list")
        fields = {k: number(args[k], k) for k in ("parent", "project", "lane") if k in args}
        if "status" in args:
            value = args["status"]
            if value == "superseeded":
                value = "superseded"
            if value not in STATUSES | {"open", "unmet prerequisites"}:
                fail("Unknown status")
            fields["effective_status"] = value
        rows = self.rows(kind, **fields)
        if args.get("hide_finished"):
            rows = (r for r in rows if r["effective_status"] not in CLOSED)
        return self.page(rows, args, newest=kind == "comment")

    def projects(self, args):
        rows = self.rows("project")
        if args.get("hide_finished"):
            rows = (r for r in rows if r["effective_status"] not in CLOSED)
        page = self.page(rows, args, order=lambda r: (r["effective_status"] in CLOSED, -r["id"]))
        coordination.mark_watches(self, page["items"])
        return page

    def scoped_events(self, args):
        rows = self.db.events.values()
        if "id" not in args:
            return rows
        item = self.item(args["id"], archived=True)
        if item["kind"] in {"project", "lane"}:
            return (e for e in rows if e[item["kind"]] == item["id"])
        return (e for e in rows if item["id"] in (e["parent"], e["item"]))

    def history(self, args):
        page = self.page(self.scoped_events(args), args, newest=True)
        page["items"] = [event_record(row) for row in page["items"]]
        return page

    def prerequisites(self, item):
        return [dict(id=r["id"], kind=r["kind"], title=r["title"], effective_status=r["effective_status"],
                     satisfied=r["satisfied"], relation=rel)
                for r, rel in self.inputs()[item["id"]] if rel in {"requires", "project requires"}]

    def dependencies(self, args):
        return self.page(self.prerequisites(self.item(args.get("id"), {"task", "project"})), args)

    def activity(self, item):
        comments = self.page(self.rows("comment", parent=item["id"]), {"limit": 2}, newest=True)
        excerpts = [dict(agent=r["agent"], block_id=r["block_id"], pane_name=r["pane_name"], body=r["description"])
                    for r in comments["items"]]
        for excerpt in excerpts:
            if len(excerpt["body"]) > 240:
                excerpt["body"] = excerpt["body"][:240]
                excerpt["truncated"] = True
        if excerpts:
            item["recent_comments"] = excerpts
        events = self.history({"id": item["id"], "limit": 2})["items"]
        item["recent_history"] = []
        for event in events:
            change = event["changes"].get("effective_status") or event["changes"].get("status") or {}
            entry = {k: event[k] for k in ("action", "kind", "item", "agent", "block_id", "pane_name", "at")}
            if change.get("after"):
                entry["status"] = change["after"]
            item["recent_history"].append(entry)

    def tree(self, args, project=None):
        limit = page_size(args)
        branches = clean(args.get("folded", ""), "folded")
        folded = {number(int(s), "folded ID") for s in branches.split(",") if s}
        def route(row):
            return tuple(dict.fromkeys(v for v in (row["project"], row["lane"], row["id"]) if v))

        rows = [r for r in self.db.items.values() if r["kind"] != "comment" and not r["deleted"]
                and (project is None or r["project"] == project)
                and not (args.get("hide_finished") and r["effective_status"] in CLOSED)
                and folded.isdisjoint(route(r)[:-1])]
        last_child = {}
        for r in rows:
            last_child[r["parent"]] = max(last_child.get(r["parent"], 0), r["id"])
        if "cursor" in args:
            cursor = self.item(args["cursor"], {"project", "lane", "task"}, archived=True)
            if project is not None and cursor["project"] != project:
                fail("Cursor belongs to another project")
        result = self.page(rows, args, order=route)
        context = []
        if result["items"]:
            context = [self.item(i) for i in route(result["items"][0])[:-1]]
        if context:
            result["context"] = context
        for item in context + result["items"]:
            self.tree_properties(item)
            if item["parent"]:
                item["last_child"] = last_child.get(item["parent"]) == item["id"]
        return result

    def tree_properties(self, item):
        if item["effective_status"] == "unmet prerequisites":
            # The tree needs one name and the total. Full records page through every prerequisite.
            blocked = sorted((r for r in self.prerequisites(item) if not r["satisfied"]),
                             key=lambda r: (r["kind"] == "project", r["id"]))
            if blocked:
                first = blocked[0]
                item["blocker"] = dict(id=first["id"], kind=first["kind"], title=first["title"][:160], count=len(blocked))
        if item["kind"] == "project":
            item["coordinator"] = coordination.coordinator(self, item["id"])
        self.activity(item)

    def search(self, args):
        needle = clean(args.get("query"), "query").strip().casefold()
        if not needle:
            fail("Enter a search query")
        if args.get("tab") == "tree":
            project = self.item(args["id"], {"project"})["id"] if "id" in args else None
            def matches(r):
                subject = self.db.items[r["parent"]] if r["kind"] == "comment" else r
                if r["deleted"] or (project and r["project"] != project):
                    return False
                if args.get("hide_finished") and subject["effective_status"] in CLOSED:
                    return False
                fields = (r["kind"], "#" + str(r["id"]), r["title"], r["description"], r["effective_status"],
                          r["agent"], r["owner_agent"], r["pane_name"], r["owner_pane_name"])
                return needle in " ".join(fields).casefold()
            result = self.page(filter(matches, self.db.items.values()), args)
            for item in result["items"]:
                self.tree_properties(item)
            coordination.mark_watches(self, result["items"])
            return result

        # Scoped screens own their visibility rules, ordering and opaque cursors
        # (especially watches and ready work). Scan past empty batches on the board host.
        page = {key: val for key, val in args.items() if key != "query"}
        while True:
            data = self.read("screen", page)
            if data.get("deleted"):
                fail("Record was deleted")
            matches = [row for row in data.get("items", []) if any(
                needle in str(row.get(key) or "").casefold() for key in (
                    "title", "description", "kind", "id", "effective_status", "agent", "owner_agent",
                    "pane_name", "owner_pane_name", "at", "block_id", "action", "changes", "summary",
                    "detail", "subject_title", "category", "notification", "path", "repo", "location", "relation"))]
            cursor = data.get("next_cursor")
            if matches or cursor is None:
                result = {"items": matches, "count": len(matches)}
                if cursor is not None:
                    result["next_cursor"] = cursor
                return result
            page["cursor"] = cursor

    def read(self, op, args):
        if op == "search":
            return self.search(args)
        if op == "get":
            item = self.item(args.get("id"))
            if item["kind"] == "project":
                item["coordinator"] = coordination.coordinator(self, item["id"])
            return item
        if op == "list":
            return self.listing(args)
        if op == "history":
            return self.history(args)
        if op == "timeline":
            return timeline.page(self, args)
        if op == "event":
            row = self.db.events.get(number(args.get("id"), "id"))
            if row is None:
                fail("No matching history entry")
            event = event_record(row)
            if args.get("live"):
                event["revision"] = self.db.revision
            return event
        if op == "dependencies":
            return self.dependencies(args)
        revision = self.db.revision
        revisions = {"revision": revision}
        since = args.get("since")
        if since is not None and (type(since) is not int or since < 0):
            fail("since must be a nonnegative event ID")
        if since is not None and since < revision:
            scope = {"id": args["id"]} if "id" in args else {}
            events = timeline.page(self, dict(scope, limit=1), after=since)["items"]
            if events:
                revisions["activity"] = {k: events[0][k] for k in (
                    "id", "agent", "pane_name", "summary", "subject_id", "subject_title")}
        if op == "revision":
            return revisions
        _, watch_revision = coordination.watch_state(self)
        if watch_revision:
            revisions["watch_revision"] = watch_revision
        if args.get("since") == revision and args.get("since_watch", 0) == watch_revision:
            return revisions
        page = {k: args[k] for k in PAGING & args.keys()}
        header = None
        if "id" in args:
            header = self.item(args["id"], archived=True)
            if header["deleted"]:
                return dict(revisions, deleted=True)
            page["id"] = header["id"]
        tab = args.get("tab", "details" if header and header["kind"] == "comment" else "work" if header else "tree")
        project_view = not header or header["kind"] == "project"
        if tab == "projects" and not header:
            result = self.projects(args)
        elif tab == "tree" and project_view:
            result = self.tree(args, header["id"] if header else None)
            coordination.mark_watches(self, result.get("context", []) + result["items"])
        elif tab == "ready" and project_view:
            if header:
                page["project"] = header["id"]
            result = scheduling.ready_page(self, page)
            coordination.mark_watches(self, result["items"])
        elif tab in {"scopes", "conflicts"} and header:
            result = scheduling.run(self, tab, page)
        elif tab == "inbox" and project_view:
            if header:
                page["project"] = header["id"]
            result = coordination.notification_page(self, page)
        elif tab == "artifacts" and header:
            result = coordination.artifact(self, "artifacts", page)
        elif tab == "details" and header:
            self.activity(header)
            result = {}
        elif tab == "timeline":
            if "actor_event" in args:
                page["actor_event"] = args["actor_event"]
            result = timeline.page(self, page)
        elif tab == "history":
            result = self.history(page)
        elif tab == "dependencies":
            result = self.dependencies(page)
        else:
            if tab == "comments" and header:
                kind = "comment"
            elif tab == "work" and (not header or header["kind"] != "comment"):
                kind = {"project": "lane", "lane": "task", "task": "comment"}[header["kind"]] if header else "project"
            else:
                fail("Unknown view")
            if header:
                page["parent"] = header["id"]
            result = self.listing(dict(page, kind=kind, hide_finished=args.get("hide_finished")))
        result.update(revisions)
        if header:
            coordination.mark_watches(self, [header])
            if header["kind"] == "project":
                header["coordinator"] = coordination.coordinator(self, header["id"])
            result["item"] = header
        return result

    def run(self, request):
        if not isinstance(request, dict):
            fail("Expected a JSON object")
        args = request.copy()
        op = args.pop("op", None)
        if op not in OPTIONS:
            fail("Choose an operation: " + ", ".join(sorted(OPTIONS)))
        unknown = args.keys() - OPTIONS[op]
        if unknown:
            fail("Unknown field for " + op + ": " + ", ".join(sorted(unknown)))
        if "hide_finished" in args and type(args["hide_finished"]) is not bool:
            fail("hide_finished must be a boolean")
        if op == "wait":
            return coordination.wait_for_inbox(self, args)
        if op in {"screen", "revision"} and "timeout" in args:
            coordination.wait_for_revision(self, args, op == "screen")
        write = op not in READS
        if write:
            if not self.block.startswith("block:") or not self.block[6:]:
                fail("A mutation needs its originating Rex block")
            self.agent = clean(self.agent, "agent")
        with self.db.transaction(write):
            if op in reminders.OPTIONS:
                return reminders.run(self, op, args)
            if op in scheduling.OPTIONS:
                return scheduling.run(self, op, args)
            if op in coordination.OPTIONS:
                return coordination.run(self, op, args)
            return self.mutate(op, args) if write else self.read(op, args)


def local_request(block, agent, request, pane_name=""):
    if not isinstance(request, dict):
        fail("Expected a JSON object")
    directory = request.pop("directory", None)
    directory = request.pop("repository", None) or directory
    db = connect(repository.board(directory))
    try:
        tracker = Tracker(db, block, agent, pane_name)
        op = request.get("op") if isinstance(request, dict) else None
        if op in {"wait", "screen", "revision"}:
            reminders.ensure_clock(db)
            return tracker.run(request)
        result = tracker.run(request)
        reminders.ensure_clock(db, schedule_changed=op in {"remind", "cancel_reminder", "delete"})
        return result
    finally:
        db.close()


if __name__ == "__main__":
    serving = sys.argv[1:] == ["--stdio"]
    protocol = transport.PROTOCOL
    try:
        request = json.load(sys.stdin)
        if serving:
            if isinstance(request, dict) and request.get("protocol") == 1:
                protocol = 1
            result = {"protocol": protocol, "result": local_request(*transport.receive(request))}
        else:
            if not isinstance(request, dict):
                fail("Expected a JSON object")
            board = request.pop("board", "local")
            pane_name = request.pop("pane_name", "")
            block, agent = (sys.argv[1:] + ["", ""])[:2]
            viewer = sys.argv[3:] == ["--viewer"]
            if board == "local":
                # Viewers opened before repository routing still send their original source block.
                if not request.get("repository") and not request.get("directory") and agent.endswith(" (board)") and transport.BLOCK.fullmatch(block):
                    request["directory"] = repository.pane_directory(block)
                result = local_request(block, agent, request, pane_name)
                if viewer:
                    import socket
                    result["route"] = {"origin": socket.gethostname().split(".")[0]}
            else:
                result = transport.forward(board, block, agent, request, viewer=viewer, pane_name=pane_name)
        print(json.dumps(result, ensure_ascii=False))
    except (ValueError, TypeError, OSError) as exc:
        if serving:
            print(json.dumps({"protocol": protocol, "error": str(exc)}))
            sys.exit(0)
        print(str(exc), file=sys.stderr)
        sys.exit(1)
