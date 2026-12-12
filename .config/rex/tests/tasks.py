"""Regression checks for Rex agent task scheduling and audit history."""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

PLUGIN = Path(__file__).resolve().parents[1] / "plugins/tasks"
sys.path.insert(0, str(PLUGIN))
from store import STATUSES, Tracker, connect


class TrackerTests(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        env = patch.dict(os.environ, XDG_STATE_HOME=home.name)
        env.start()
        self.addCleanup(env.stop)
        self.db = connect()
        self.addCleanup(self.db.close)
        self.tracker = Tracker(self.db, "block:planning", "Planner")
        self.project = self.create("project", "First")
        self.lane = self.create("lane", "Build", self.project)

    def api(self, op, **args):
        return self.tracker.run(dict(op=op, **args))

    def create(self, kind, title, parent=None, **fields):
        if parent:
            fields["parent"] = parent
        return self.api("create", kind=kind, title=title, **fields)["id"]

    def task(self, title, lane=None, **fields):
        return self.create("task", title, lane or self.lane, **fields)

    def state(self, item):
        return self.api("get", id=item)["effective_status"]

    def test_timeline_attributes_handoffs_and_contributions_at_the_time_they_happened(self):
        task = self.task("Build index", status="todo")
        self.api("claim", project=self.project)
        self.api("update", id=task, status="todo")
        self.tracker.block, self.tracker.agent = "block:remote@worker", "Planner"
        self.api("claim", project=self.project)
        note = self.api("create", kind="comment", parent=task, description="Patch ready\nfor review")["id"]
        self.api("attach", id=task, location="index.patch", title="Index patch")
        self.tracker.block, self.tracker.agent = "block:review", "Reviewer"
        self.api("update", id=task, title="Rebuild index")
        self.api("update", id=task, status="done")
        rows = self.api("timeline", id=task)["items"]
        self.assertTrue(all(r["subject_id"] == task and r["action"] != "state" for r in rows))
        self.assertEqual(rows[0]["task_owner"], {"agent": "Planner", "block_id": "block:remote@worker"})
        self.assertEqual(rows[0]["subject_title"], "Rebuild index")
        handoff = next(r for r in rows if r["category"] == "handoff")
        self.assertEqual(handoff["previous_owner"], {"agent": "Planner", "block_id": "block:planning"})
        self.assertEqual(handoff["block_id"], "block:remote@worker")
        comment = next(r for r in rows if r["item"] == note)
        self.assertEqual((comment["subject_title"], comment["detail"]), ("Build index", "Patch ready for review"))
        self.assertEqual(self.api("event", id=comment["id"])["changes"]["description"]["after"], "Patch ready\nfor review")
        artifact = next(r for r in rows if r["category"] == "artifact")
        self.assertEqual((artifact["subject_title"], artifact["detail"]), ("Build index", "Index patch · index.patch"))
        args = dict(id=self.project, actor_event=handoff["id"], limit=1)
        first = self.api("screen", tab="timeline", **args)
        self.assertEqual(first["items"][0]["id"], artifact["id"])
        self.api("create", kind="comment", parent=task, description="Newer contribution")
        second = self.api("timeline", cursor=first["next_cursor"], **args)
        self.assertEqual(second["items"][0]["id"], comment["id"])
        scoped = self.api("timeline", id=self.lane, actor_event=handoff["id"])
        self.assertEqual([r["id"] for r in scoped["items"]], [artifact["id"], comment["id"], handoff["id"]])
        with self.assertRaisesRegex(ValueError, "agent event"):
            self.api("timeline", actor_event=99999)

    def test_timeline_coordination_dependency_and_archive(self):
        a, b = self.task("Implement"), self.task("Verify")
        self.api("depend", id=b, requires=a)
        self.api("update", id=a, title="Implement v2")
        self.api("coordinate", id=self.project)
        self.tracker.block, self.tracker.agent = "block:next", "Integrator"
        self.api("coordinate", id=self.project, version=self.api("get", id=self.project)["version"])
        self.api("delete", id=self.project)
        rows = self.api("timeline", id=self.project)["items"]
        self.assertEqual([r["kind"] for r in rows if r["action"] == "deleted"], ["project"])
        link = next(r for r in rows if r["action"] == "depend")
        self.assertEqual(link["detail"], f"#{a} Implement")
        self.assertNotIn("v2", link["detail"])
        takeover = next(r for r in rows if r["category"] == "handoff")
        self.assertEqual(takeover["detail"], "Planner → Integrator")
        self.assertTrue(all(r["archived"] for r in rows))

    def test_dependency_blocking_replacement_and_reopening(self):
        a, b, c = [self.task(t, status="todo") for t in "ABC"]
        self.api("depend", id=a, requires=b)
        self.api("update", id=a, status="blocked")
        self.assertEqual(self.state(a), "unmet prerequisites")
        self.api("update", id=b, status="superseeded", superseded_by=c)
        self.assertEqual(self.state(a), "unmet prerequisites")
        self.api("update", id=c, status="cancelled")
        self.assertEqual(self.state(a), "unmet prerequisites")
        self.api("update", id=c, status="done")
        self.assertEqual(self.state(a), "blocked")
        self.api("update", id=a, status="done")
        self.assertEqual(self.state(self.project), "done")
        self.api("update", id=c, status="todo")
        self.assertEqual(self.state(self.lane), "open")
        self.assertEqual(self.state(self.project), "open")

    def test_status_rules_and_version_conflicts(self):
        a = self.task("A")
        for status in sorted(STATUSES - {"superseded"}):
            self.assertEqual(self.api("update", id=a, status=status)["effective_status"], status)
        version = self.api("get", id=a)["version"]
        for fields in [dict(status="unmet prerequisites"), dict(status="superseded"),
                       dict(status="superseded", superseded_by=a), dict(superseded_by=a),
                       dict(color="red"), dict(title=""), dict(version=version - 1, title="Lost edit")]:
            with self.assertRaises(ValueError):
                self.api("update", id=a, **fields)
            self.assertEqual(self.api("get", id=a)["version"], version)
        self.api("update", id=a, title="New", version=version)
        self.assertEqual(self.api("get", id=a)["title"], "New")

    def test_project_prerequisites_cycles_and_atomic_rollback(self):
        other = self.create("project", "Second")
        lane = self.create("lane", "Ship", other)
        waiting = self.task("Deliver", lane, status="todo")
        root = self.task("Build", status="todo")
        self.api("depend", id=other, requires=self.project)
        revision = self.api("revision")
        for args in [dict(id=root, requires=waiting), dict(id=self.project, requires=other)]:
            with self.assertRaisesRegex(ValueError, "cycle"):
                self.api("depend", **args)
        self.assertEqual(self.api("revision"), revision)
        self.assertFalse(self.api("claim", project=other)["claimed"])
        self.assertEqual(self.api("dependencies", id=waiting)["items"][0]["id"], self.project)
        self.api("update", id=root, status="done")
        self.assertEqual(self.state(waiting), "todo")
        self.api("update", id=root, status="in review")
        self.assertEqual(self.state(waiting), "unmet prerequisites")
        self.api("undepend", id=other, requires=self.project)
        self.assertEqual(self.state(waiting), "todo")

    def test_comments_history_pagination_and_deletion(self):
        task = self.task("Plan", color="#2266aa", icon="◈")
        for parent in [self.project, self.lane, task]:
            comment = self.api("create", kind="comment", parent=parent, description="First line\nSecond line")
            self.tracker.agent, self.tracker.block = "Reviewer", "block:review"
            self.api("update", id=comment["id"], description="Reviewed")
            event = self.api("history", id=parent, limit=1)["items"][0]
            self.assertEqual(event["changes"]["description"]["before"], "First line\nSecond line")
            self.assertEqual((event["agent"], event["block_id"]), ("Reviewer", "block:review"))
        tasks = [task] + [self.task(str(i)) for i in range(7)]
        options = dict(kind="task", project=self.project, lane=self.lane, limit=3)
        ids = []
        while True:
            page = self.api("list", **options)
            ids.extend(item["id"] for item in page["items"])
            if "next_cursor" not in page:
                break
            options["cursor"] = page["next_cursor"]
        self.assertEqual(ids, tasks)
        newest = self.api("history", id=self.project, limit=2)
        older = self.api("history", id=self.project, limit=2, cursor=newest["next_cursor"])
        self.assertGreater(newest["items"][-1]["id"], older["items"][0]["id"])
        other = self.create("project", "Other")
        external = self.task("External", self.create("lane", "Other lane", other), status="todo")
        self.api("depend", id=external, requires=task)
        self.api("delete", id=self.project)
        self.assertEqual(self.state(external), "todo")
        self.assertEqual(self.api("list", kind="task", project=self.project)["count"], 0)
        self.assertEqual(self.api("history", id=task)["items"][0]["action"], "deleted")
        self.assertEqual(self.api("event", id=event["id"]), event)
        with self.assertRaisesRegex(ValueError, "No matching history entry"):
            self.api("event", id=999999)
        self.assertTrue(self.api("screen", id=task)["deleted"])
        with self.assertRaises(ValueError):
            self.api("update", id=task, title="Too late")

    def test_concurrent_claims_and_actor_identity(self):
        task = self.task("Only ready task", status="todo")
        self.task("Backlog")
        blocked = self.task("Waiting", status="todo")
        self.api("depend", id=blocked, requires=task)
        def claim(index):
            response = subprocess.run([sys.executable, str(PLUGIN / "store.py"), f"block:{index}", f"Agent {index}"],
                                      input=json.dumps(dict(op="claim", project=self.project, lane=self.lane)),
                                      text=True, check=True, capture_output=True)
            return json.loads(response.stdout)
        with ThreadPoolExecutor(max_workers=8) as pool:
            won = [r["task"] for r in pool.map(claim, range(8)) if r["claimed"]]
        self.assertEqual([r["id"] for r in won], [task])
        row = won[0]
        self.assertEqual((row["owner_agent"], row["owner_block"]), (row["agent"], row["block_id"]))
        self.assertEqual(self.api("update", id=task, status="todo")["owner_block"], "")
        with self.assertRaises(ValueError):
            Tracker(self.db).run(dict(op="update", id=task, status="done"))

    def test_live_screen_handles_empty_and_changed_revisions(self):
        first = self.api("screen", id=self.lane)
        self.assertEqual(first["count"], 0)
        self.assertEqual(self.api("screen", id=self.lane, since=first["revision"]), self.api("revision"))
        row = self.task("New", status="done")
        updated = self.api("screen", id=self.lane, since=first["revision"])
        self.assertEqual(updated["item"]["effective_status"], "done")
        self.assertEqual(updated["items"][0]["id"], row)

    def test_tree_pages_follow_hierarchy_and_keep_ancestors(self):
        second = self.create("project", "Second")
        lane2 = self.create("lane", "Design", self.project)
        design = self.task("Mockup", lane2)
        build = self.task("Build it")
        expected = [self.project, self.lane, build, lane2, design, second]
        tree = dict(tab="tree", limit=2)
        first = self.api("screen", **tree)
        middle = self.api("screen", cursor=first["next_cursor"], **tree)
        last = self.api("screen", cursor=middle["next_cursor"], **tree)
        self.assertEqual([r["id"] for page in (first, middle, last) for r in page["items"]], expected)
        self.assertEqual([r["id"] for r in middle["context"]], [self.project, self.lane])
        self.assertEqual([r["id"] for r in last["context"]], [self.project, lane2])
        self.assertNotIn("next_cursor", last)
        def visible(**args):
            return [r["id"] for r in self.api("screen", tab="tree", **args)["items"]]
        self.assertEqual(visible(folded=str(self.lane)), [self.project, self.lane, lane2, design, second])
        self.assertEqual(visible(folded=str(self.project)), [self.project, second])
        self.api("delete", id=self.project)
        self.assertEqual(visible(cursor=build), [second])

    def test_preview_updates_on_comments_and_history(self):
        task = self.task("Run", status="todo")
        for parent in (self.project, self.lane, task):
            for i in range(3):
                self.api("create", kind="comment", parent=parent, description=f"{parent} note {i}")
        first = self.api("screen", tab="tree")
        self.api("update", id=task, status="done")
        updated = self.api("screen", tab="tree", since=first["revision"])
        self.assertGreater(updated["revision"], first["revision"])
        for item in updated["items"]:
            self.assertEqual([c["body"] for c in item["recent_comments"]],
                             [f'{item["id"]} note {i}' for i in (2, 1)])
            self.assertEqual(item["recent_history"][0]["status"], "done")
            detail = self.api("screen", tab="details", id=item["id"])["item"]
            self.assertEqual(detail["recent_history"], item["recent_history"])
            self.assertEqual(detail["recent_history"][0]["block_id"], self.tracker.block)
        text = "界" * 241
        comment = self.api("create", kind="comment", parent=task, description=text)
        excerpt = self.api("screen", tab="details", id=task)["item"]["recent_comments"][0]
        self.assertEqual(excerpt["body"], text[:240])
        self.assertTrue(excerpt["truncated"])
        self.assertEqual(self.api("get", id=comment["id"])["description"], text)


if __name__ == "__main__":
    unittest.main()
