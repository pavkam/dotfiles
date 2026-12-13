"""Exercise scheduling through the same SQLite transactions used by Rex actions."""
import os
import sqlite3
import sys
import tempfile
import subprocess
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Barrier
from unittest.mock import patch

PLUGIN = Path(__file__).resolve().parents[1] / "plugins/tasks"
sys.path.insert(0, str(PLUGIN))
from store import Tracker, connect


class SchedulingTests(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        subprocess.run(["git", "init", "-q", home.name], check=True)
        env = patch.dict(os.environ, REX_TASK_REPOSITORY=home.name, XDG_STATE_HOME=home.name)
        env.start()
        self.addCleanup(env.stop)
        db = connect()
        self.addCleanup(db.close)
        self.tracker = Tracker(db, "block:scheduler", "Scheduler")
        self.project, self.lane = self.plan("Build")

    def api(self, op, **args):
        return self.tracker.run(dict(op=op, **args))

    def plan(self, title):
        project = self.api("create", kind="project", title=title)["id"]
        lane = self.api("create", kind="lane", title="Work", parent=project)["id"]
        return project, lane

    def task(self, title, lane=None, status="todo"):
        return self.api("create", kind="task", title=title, parent=lane or self.lane, status=status)["id"]

    def queue_ids(self, **args):
        page = self.api("queue", project=self.project, **args)
        return [item["id"] for item in page["items"]]

    def test_priority_pages_match_claim_and_use_immutable_sort_keys(self):
        lane_b = self.api("create", kind="lane", title="Tests", parent=self.project)["id"]
        a = self.task("Older default")
        b = self.task("First urgent", lane_b)
        c = self.task("Second urgent")
        d = self.task("Low", lane_b)
        wait = self.task("Needs low")
        self.task("Backlog", status="backlog")
        self.api("depend", id=wait, requires=d)
        self.api("prioritize", id=b, priority=9)
        self.api("prioritize", id=c, priority=9)
        self.api("prioritize", id=d, priority=-3)
        self.assertEqual(self.queue_ids(), [b, c, a, d])
        self.assertEqual(self.queue_ids(lane=lane_b), [b, d])
        first = self.api("queue", project=self.project, limit=1)
        continued = dict(cursor=first["next_cursor"], revision=first["revision"])
        self.assertEqual(self.queue_ids(**continued), [c, a, d])
        self.assertEqual(self.api("claim", project=self.project)["task"]["id"], b)
        self.api("prioritize", id=b, priority=-50)
        with self.assertRaisesRegex(ValueError, "revision"):
            self.queue_ids(**continued)
        self.assertEqual(self.queue_ids(cursor=continued["cursor"]), [c, a, d])
        self.assertEqual(self.api("claim", project=self.project)["task"]["id"], c)
        other, foreign_lane = self.plan("Other")
        foreign = self.task("Foreign urgent", foreign_lane)
        self.api("prioritize", id=foreign, priority=10)
        with self.assertRaisesRegex(ValueError, "Cursor"):
            self.api("queue", project=other, cursor=continued["cursor"])
        with self.assertRaisesRegex(ValueError, "Lane"):
            self.api("queue", project=self.project, lane=foreign_lane)
        root = self.api("screen", tab="ready")
        self.assertEqual([row["id"] for row in root["items"]], [foreign, a, d])

    def test_scope_validation_idempotence_versions_and_audit(self):
        task = self.task("Declaration")
        first = self.api("scope", id=task, repo="Org/Lib", path="./src//[id]/")
        same = self.api("scope", id=task, repo="org/lib", path="src/[id]")
        self.assertEqual(first, same)
        self.api("scope", id=task, repo="org/lib", path="docs/with space")
        with self.assertRaisesRegex(ValueError, "Version"):
            self.api("unscope", id=task, repo="org/lib", path="src/[id]", version=first["version"])
        one = self.api("scopes", id=task, limit=1)
        two = self.api("scopes", id=task, cursor=one["next_cursor"], limit=1)
        self.assertEqual(one["items"], [dict(id=one["next_cursor"], task=task, repo="org/lib", path="src/[id]")])
        self.assertEqual(two["items"][0]["path"], "docs/with space")
        self.assertNotIn("next_cursor", two)
        version = self.api("get", id=task)["version"]
        removed = self.api("unscope", id=task, repo="org/lib", path="src/[id]", version=version)
        self.assertEqual(self.api("unscope", id=task, repo="org/lib", path="src/[id]"), removed)
        changed = self.api("prioritize", id=task, priority=-7, version=removed["version"])
        self.assertEqual(self.api("prioritize", id=task, priority=-7), changed)
        events = self.api("history", id=task)["items"]
        self.assertEqual([e["action"] for e in events[:4]], ["prioritized", "unscope", "scope", "scope"])
        self.assertEqual(events[0]["changes"]["priority"], {"before": 0, "after": -7})
        self.assertEqual(events[1]["changes"]["path"], {"before": "src/[id]", "after": None})
        self.assertTrue(all(e["block_id"] == "block:scheduler" for e in events[:4]))
        for path in ("", "/file", "x/../y", r"a\b", "C:etc", "./C:/file", "./~/work", "file\nname", 3):
            with self.subTest(path=path), self.assertRaises(ValueError):
                self.api("scope", id=task, repo="app", path=path)
        for repo in ("", "/app", "../app", "app.git/", "git@example.test:app", None):
            with self.subTest(repo=repo), self.assertRaises(ValueError):
                self.api("scope", id=task, repo=repo, path="src")
        for priority in (True, 2**31, -2**31 - 1, "3", 0.5):
            with self.subTest(priority=priority), self.assertRaises(ValueError):
                self.api("prioritize", id=task, priority=priority)
        with self.assertRaises(ValueError):
            self.api("scope", id=self.lane, repo="app", path=".")
        self.assertEqual(self.api("get", id=task), changed)

    def test_overlap_uses_named_repo_and_component_boundaries(self):
        active = self.task("Work on components")
        self.api("scope", id=active, repo="APP", path="src/_ui%")
        self.api("claim", project=self.project)
        project, lane = self.plan("Also edits app")
        waiting = self.task("Edit a component", lane)
        for path in ("src", "src/_ui%", "src/_ui%/button", "."):
            self.api("scope", id=waiting, repo="app", path=path)
        # All four declarations hit the same held scope. Give the caller one
        # entry and the address of its actual owner.
        blocked = self.api("conflicts", id=waiting)
        self.assertEqual(blocked["count"], 1)
        row = blocked["items"][0]
        self.assertEqual((row["task"], row["project"], row["lane"]), (active, self.project, self.lane))
        self.assertEqual((row["owner_agent"], row["owner_block"], row["path"]),
                         ("Scheduler", "block:scheduler", "src/_ui%"))
        self.api("prioritize", id=waiting, priority=100)
        nearby = self.task("Similar names", lane)
        for path in ("src/_ui%-old", "src/XuiMore", "src/_ui%2/button"):
            self.api("scope", id=nearby, repo="app", path=path)
        another = self.task("Different repo", lane)
        self.api("scope", id=another, repo="different", path=".")
        self.assertEqual(self.api("claim", project=project)["task"]["id"], nearby)
        self.assertEqual(self.api("claim", project=project)["task"]["id"], another)
        page = self.api("conflicts", id=waiting, limit=1)
        self.assertEqual(page["count"], 1)
        following = self.api("conflicts", id=waiting, cursor=page["next_cursor"])
        self.assertEqual([r["task"] for r in following["items"]], [nearby] * 3)
        self.assertEqual(self.api("claim", project=project), {"claimed": False})

    def test_reservations_survive_pauses_and_release_on_handoff_or_closure(self):
        active = self.task("Claimed")
        self.api("scope", id=active, repo="repo", path=".")
        self.api("claim", project=self.project)
        waiting = self.task("Waiting")
        self.api("scope", id=waiting, repo="repo", path="file")
        prereq = self.task("Reopened dependency", status="backlog")
        self.api("depend", id=active, requires=prereq)
        for state in ("in review", "integrating", "blocked", "in progress"):
            changed = self.api("update", id=active, status=state)
            self.assertEqual(changed["effective_status"], "unmet prerequisites")
            self.assertEqual(self.queue_ids(), [])
        self.api("undepend", id=active, requires=prereq)
        handed_off = self.api("update", id=active, status="backlog", version=self.api("get", id=active)["version"])
        self.assertEqual(handed_off["owner_block"], "")
        self.assertEqual(self.api("scopes", id=active)["items"][0]["path"], ".")
        self.api("claim", project=self.project)
        with self.assertRaisesRegex((ValueError, sqlite3.IntegrityError), "conflict"):
            self.api("update", id=active, status="in progress")
        self.assertEqual(self.api("get", id=active), handed_off)
        for state in ("done", "cancelled"):
            self.api("update", id=waiting, status=state)
            self.api("update", id=active, status="in progress")
            self.assertEqual(self.api("conflicts", id=waiting)["count"], 1)
            self.api("update", id=active, status="backlog")
            self.api("update", id=waiting, status="in progress")
        project, lane = self.plan("Another project")
        remote = self.task("Reuses repo", lane)
        self.api("scope", id=remote, repo="repo", path="file/sub")
        self.assertFalse(self.api("claim", project=project)["claimed"])
        self.api("delete", id=self.project)
        self.assertTrue(self.api("claim", project=project)["claimed"])

    def test_expanding_active_scope_rolls_back_with_owner_contact(self):
        a = self.task("Root")
        b = self.task("Independent")
        self.api("scope", id=a, repo="app", path="src/menu")
        self.api("claim", project=self.project)
        self.api("claim", project=self.project)
        before = self.api("revision")
        with self.assertRaisesRegex(ValueError, "block:scheduler"):
            self.api("scope", id=b, repo="app", path="src")
        self.assertEqual(self.api("revision"), before)
        self.assertEqual(self.api("scopes", id=b)["items"], [])
        self.api("scope", id=b, repo="app", path="src/tabs")
        self.assertEqual(self.api("conflicts", id=a)["count"], 0)

    def test_competing_project_claims_cannot_reserve_overlapping_files(self):
        project, lane = self.plan("Same checkout")
        a = self.task("Directory")
        b = self.task("Nested file", lane)
        self.api("scope", id=a, repo="shared", path="src")
        self.api("scope", id=b, repo="shared", path="src/lib/test.py")
        start = Barrier(2)

        def claim(project_id):
            db = connect()
            try:
                tracker = Tracker(db, f"block:{project_id}", f"Agent {project_id}")
                start.wait(timeout=5)
                return tracker.run({"op": "claim", "project": project_id})
            finally:
                db.close()

        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(claim, (self.project, project)))
        winners = [result["task"] for result in results if result["claimed"]]
        self.assertEqual(len(winners), 1)
        winner = winners[0]
        loser = b if winner["id"] == a else a
        held = self.api("conflicts", id=loser)["items"]
        self.assertEqual([(r["task"], r["owner_block"]) for r in held], [(winner["id"], winner["owner_block"])])


if __name__ == "__main__":
    unittest.main()
