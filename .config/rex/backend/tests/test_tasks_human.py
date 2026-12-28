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
