"""project --human: JSON stays the default and the parseable one, --human is readable and safe to print.
The command as agents run it, with a private board and mesh. Only rex is fake."""
import contextlib
import importlib
import io
import json
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path[:0] = [str(Path(__file__).resolve().parent), str(Path(__file__).resolve().parents[1])]
rig = importlib.import_module("mesh_rig")
BACKEND, Cluster = rig.BACKEND, rig.Cluster
ACTION, PROJECT = (getattr(importlib.import_module("test_tasks_cli"), name) for name in ("ACTION", "PROJECT"))
human = importlib.import_module("rexbackend.tasks.human")

ESCAPE = "\x1b"


class Terminal(io.StringIO):
    def isatty(self):
        return True


class Views(unittest.TestCase):
    def shown(self, op, data, tty=False, **env):
        stream = Terminal() if tty else io.StringIO()
        # An ordinary terminal, whatever this shell says, unless a test asks for NO_COLOR or TERM=dumb.
        with mock.patch.dict("os.environ", {"TERM": "xterm", **env}), contextlib.redirect_stdout(stream):
            if "NO_COLOR" not in env:
                os.environ.pop("NO_COLOR", None)
            human.show(op, data, True)
        return stream.getvalue()

    def test_untrusted_text_is_cleaned_and_a_terminal_gets_colors(self):
        task = {"kind": "task", "id": 7, "title": "Fix \x1b[31mit\x1b]0;x\x07", "effective_status": "blocked",
                "owner_pane_name": "agent\u202e", "version": 3, "description": "line one\x1b[2J\nline two"}
        text = self.shown("show", {"item": task, "comments": [
            {"kind": "comment", "id": 9, "pane_name": "a\x07", "at": "2026-12-28T10:00:00Z", "description": "hi\x1b[0m\nthere"}]})
        self.assertNotIn(ESCAPE, text)
        self.assertNotIn("\u202e", text)
        for part in ("task #7", "Fix it", "blocked", "by agent", "v3", "line one", "line two", "comment #9", "2026-12-28", "there"):
            self.assertIn(part, text)
        self.assertIn(ESCAPE, self.shown("show", {"item": task}, tty=True))
        self.assertNotIn(ESCAPE, self.shown("show", {"item": task}, tty=True, NO_COLOR="1"))
        self.assertNotIn(ESCAPE, self.shown("show", {"item": task}, tty=True, TERM="dumb"))

    def test_merges_compactions_and_lane_leads_read_as_text(self):
        target = {"kind": "project", "id": 1, "title": "Target", "effective_status": "open"}
        text = self.shown("merge", {"merged": [{"project": 1, "from": 2, "lanes": 3, "tasks": 4}], "item": target})
        for part in ("merged project #2 into #1: 3 lanes, 4 tasks", "project #1", "Target"):
            self.assertIn(part, text)
        lane = {"kind": "lane", "id": 5, "title": "Docs", "effective_status": "open"}
        text = self.shown("merge-lanes", {"merged": [{"lane": 5, "from": 6, "tasks": 2}], "item": lane})
        self.assertIn("merged lane #6 into #5: 2 tasks", text)
        body = {"project": 1, "lanes": 2, "tasks": 9, "removed": {"comments": 5, "events": 40, "artifacts": 0, "links": 3, "other": 7}}
        text = self.shown("compact", {"compacted": body, "dry_run": True})
        for part in ("Would compact project #1 (dry run, nothing changed)", "kept 2 lanes and 9 tasks",
                     "would throw away 5 comments, 40 events, 0 detached artifacts, 3 dependencies"):
            self.assertIn(part, text)
        self.assertIn("Compacted project #1", self.shown("compact", {"compacted": body, "dry_run": False}))
        led = {"kind": "lane", "id": 5, "title": "Docs", "effective_status": "open", "lead": "docs-1234abcd-1234-1234-1234-123456789abc@hub"}
        roster = self.shown("show", {"item": target, "lanes": [led], "team": {"wip": 1, "used": 0, "lane_leads": [
            {"lane": 5, "title": "Docs", "lead": "docs@hub"}]}})
        self.assertIn("lead docs@hub", roster)
        self.assertIn("lane lead docs@hub", roster)

    def test_lists_events_and_the_rest(self):
        rows = [{"kind": "project", "id": 1, "title": "Search", "effective_status": "open", "total": 4, "completed": 1},
                {"board": "hub", "error": "Not reachable\x1b[1m"}]
        text = self.shown("list", rows)
        for part in ("project #1", "Search", "1/4 done", "hub", "Not reachable"):
            self.assertIn(part, text)
        self.assertNotIn(ESCAPE, text)
        waited = self.shown("wait", {"count": 1, "items": [{"id": 5, "at": "2026-12-28T10:00:00Z", "pane_name": "lead",
                                                            "action": "claimed", "kind": "task", "item": 7}]})
        for part in ("1 unread", "event #5", "lead", "claimed task #7"):
            self.assertIn(part, waited)
        self.assertIn("Nothing to claim", self.shown("queue", {"items": []}))
        told = self.shown("ask", {"kind": "comment", "id": 3, "description": "why?", "told": [
            {"to": "lead@a", "status": "received"}, {"to": "x", "status": "not sent", "reason": "Not on the mesh."}]})
        for part in ("comment #3", "why?", "lead@a", "not sent", "Not on the mesh."):
            self.assertIn(part, told)
        self.assertIn("flag", self.shown("api", {"flag": True}))
        self.assertIn("boom", self.shown("show", {"error": "boom"}, ))


class Decisions(Views):
    TEAM = {"wip": 2, "used": 1, "role": "lead", "lead": {"pane_name": "boss", "address": "boss@a"},
            "members": [{"member": 1, "pane_name": "dev", "role": "builder", "address": "dev@a"}],
            "decisions": [{"kind": "task", "id": 7, "title": "Drop it", "effective_status": "needs decision",
                           "decision_request": "Drop the old index?\x1b[31m I recommend yes."}],
            "questions": [{"id": 9, "task": 7, "pane_name": "dev", "description": "Keep v1?"}],
            "active": [{"id": 8, "title": "Build", "effective_status": "in review", "owner_pane_name": "dev",
                        "version": 4, "missing_reviews": ["reviewer"]}],
            "lead_queue": [{"kind": "task", "id": 10, "title": "Lead only", "effective_status": "todo"}],
            "next": [{"action": "await user decision", "task": 7}, {"action": "assign", "member": 1}]}

    def test_the_decision_and_the_team_state_are_shown(self):
        task = {"kind": "task", "id": 7, "title": "Drop it", "effective_status": "needs decision",
                "decision_request": "Drop the old index? I recommend yes."}
        for op, data in (("show", {"item": task}), ("escalate", task)):
            text = self.shown(op, data)
            self.assertIn("Waiting for the user", text, op)
            self.assertIn("Drop the old index? I recommend yes.", text, op)
        assigned = dict(task, assignee="dev-12345678-0000-0000-0000-000000000001@lab")
        for op, data in (("show", {"item": assigned}), ("escalate", assigned)):
            text = self.shown(op, data)
            self.assertIn("Waiting for dev@lab", text)
            self.assertNotIn("12345678", text)
        project = {"kind": "project", "id": 1, "title": "Search", "effective_status": "open"}
        for op, data in (("show", {"item": project, "team": self.TEAM}), ("team", {"team": self.TEAM}),
                         ("wait", {"count": 0, "items": [], "team": self.TEAM})):
            text = self.shown(op, data)
            self.assertNotIn(ESCAPE, text)
            for part in ("1/2 tasks in progress", "you are lead", "boss@a", "dev builder", "Waiting for the user",
                         "Drop the old index?", "question #9 on task #7", "Keep v1?", "needs review: reviewer",
                         "Lead queue", "Lead only", "next await user decision task #7", "next assign member 1"):
                self.assertIn(part, text, (op, part))

    def test_errors_are_red_with_the_command_name_on_stderr(self):
        for tty, colored in ((True, True), (False, False)):
            stream = Terminal() if tty else io.StringIO()
            with mock.patch.dict("os.environ", {"TERM": "xterm"}), contextlib.redirect_stderr(stream), \
                    contextlib.redirect_stdout(io.StringIO()) as out:
                os.environ.pop("NO_COLOR", None)
                human.show("show", {"error": "No matching item #9\x1b[0m"}, True, error=True)
            self.assertEqual(out.getvalue(), "")
            self.assertIn("project: error: No matching item #9", stream.getvalue())
            self.assertEqual(ESCAPE + "[31m" in stream.getvalue(), colored)
            self.assertEqual(stream.getvalue().count(ESCAPE), 2 if colored else 0)


class Flags(Cluster):
    def setUp(self):
        super().setUp()
        self.executable("mesh-rex", rig.REX)
        self.executable("rex", ACTION)
        self.node("a")
        self.repo = self.root / "repo"
        (self.repo / ".git").mkdir(parents=True)
        self.join("a", "agent-lead")

    def run_project(self, *args, code=0, folder=True, text=None):
        pane = self.pane("a", "agent-lead")
        where = ("--repository", self.repo) if folder else ()
        result = pane.run([sys.executable, PROJECT, *where, *args], self.env("a", REX_BLOCK=pane.block, STORE=str(BACKEND)), text)
        self.assertEqual(result.returncode, code, (args, result.stdout, result.stderr))
        return result

    def test_json_by_default_and_human_at_every_level(self):
        created = json.loads(self.run_project("create", "Search", "--wip", "1").stdout)
        self.assertEqual(created["title"], "Search")
        for args in (("list",), ("list", "--json"), ("--json", "list")):
            self.assertEqual([p["title"] for p in json.loads(self.run_project(*args).stdout)], ["Search"])
        for args in (("--human", "list"), ("list", "--human"), ("--json", "list", "--human"), ("list", "--json", "--human")):
            out = self.run_project(*args).stdout
            self.assertRaises(ValueError, json.loads, out)
            self.assertIn("project #", out)
            self.assertIn("Search", out)
            self.assertNotIn(ESCAPE, out)
        lane = json.loads(self.run_project("lane", created["id"], "Index").stdout)["id"]
        shown = self.run_project("--human", "show", lane).stdout
        self.assertIn("lane #", shown)
        self.assertIn("Index", shown)

    def test_human_reaches_no_request_and_text_after_dashes_is_data(self):
        project = json.loads(self.run_project("create", "Search").stdout)["id"]
        lane = json.loads(self.run_project("lane", project, "Index").stdout)["id"]
        self.run_project("comment", lane, "--human", "Keep")
        self.run_project("comment", lane, "--", "--human")
        texts = [c["description"] for c in json.loads(self.run_project("show", lane).stdout)["comments"]]
        self.assertEqual(texts, ["Keep", "--human"])
        found = json.loads(self.run_project("api", "search", "query=Search", "tab=tree").stdout)
        self.assertEqual(found["items"][0]["id"], project)
        self.assertIn("items", self.run_project("api", "search", "query=Search", "tab=tree", "--human").stdout)

    def test_errors_are_json_on_stdout_or_a_line_on_stderr(self):
        failed = self.run_project("show", "999", code=2)
        self.assertIn("No matching item #999", json.loads(failed.stdout)["error"])
        for args in (("--human", "show", "999"), ("show", "999", "--human"), ("--human", "claim"), ("move", "--human", "1", "bogus")):
            failed = self.run_project(*args, code=2)
            self.assertEqual(failed.stdout, "", args)
            self.assertTrue(failed.stderr.strip(), args)
            self.assertNotIn(ESCAPE, failed.stderr)
        self.assertIn("error", json.loads(self.run_project("--nope", code=2).stdout))


if __name__ == "__main__":
    unittest.main()
