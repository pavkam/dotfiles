"""Coordination regressions across independent agents, restarts, and schema upgrades."""
import os
import tempfile
import time
import subprocess
import unittest
from concurrent.futures import ThreadPoolExecutor
from unittest.mock import patch

from task_cli import Tracker


class CoordinationTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        subprocess.run(["git", "init", "-q", tmp.name], check=True)
        env = patch.dict(os.environ, REX_TASK_REPOSITORY=tmp.name, XDG_STATE_HOME=tmp.name)
        env.start()
        self.addCleanup(env.stop)
        self.worker = Tracker("block:worker", "Builder")
        self.a = Tracker("block:a", "Lead")
        self.b = Tracker("block:b", "Reviewer")
        self.project = self.op(self.worker, "create", kind="project", title="Release")["id"]
        self.lane = self.op(self.worker, "create", kind="lane", parent=self.project, title="Design")["id"]
        self.task = self.op(self.worker, "create", kind="task", parent=self.lane, title="Implement")["id"]

    @staticmethod
    def op(tracker, op, **args):
        return tracker.run(dict(op=op, **args))

    def comment(self, parent, text):
        return self.op(self.worker, "create", kind="comment", parent=parent, description=text)

    def test_scoped_replay_independent_ack_and_deletion(self):
        for target in (self.project, self.lane, self.task):
            self.op(self.a, "watch", id=target)
        self.op(self.b, "watch", id=self.task)
        self.assertEqual(self.op(self.a, "inbox")["items"], [])
        lane_comment = self.comment(self.lane, "Design approved")
        task_comment = self.comment(self.task, "Review requested")
        self.op(self.a, "watch", id=self.project)  # Retries retain unread events.
        outside = self.op(self.worker, "create", kind="project", title="Other")
        with self.assertRaisesRegex(ValueError, "matching inbox"):
            self.op(self.a, "ack", cursor=outside["version"])
        first = self.op(self.a, "inbox", limit=1)
        self.assertEqual([e["item"] for e in first["items"]], [lane_comment["id"]])
        second = self.op(self.a, "inbox", cursor=first["next_cursor"])
        self.assertEqual([e["item"] for e in second["items"]], [task_comment["id"]])
        self.assertEqual(self.op(self.b, "inbox")["items"], second["items"])
        returning = Tracker("block:replacement", "Reviewer")
        self.op(returning, "watch", id=self.project, since=lane_comment["version"])
        self.assertEqual(self.op(returning, "inbox")["items"], second["items"])
        with self.assertRaisesRegex(ValueError, "since must"):
            self.op(returning, "watch", id=self.task, since=outside["version"] + 20)
        self.op(self.a, "ack", cursor=second["items"][0]["id"])
        self.assertEqual(self.op(self.a, "ack", cursor=first["next_cursor"])["acknowledged"], task_comment["version"])
        persisted = Tracker(self.a.block, self.a.agent)
        self.assertEqual(self.op(persisted, "inbox")["count"], 0)
        self.assertEqual(self.op(persisted, "watches")["count"], 3)
        self.assertEqual(self.op(self.b, "inbox")["count"], 1)
        self.op(self.worker, "delete", id=self.project)
        self.assertEqual(self.op(self.b, "inbox")["count"], 0)
        self.assertEqual(self.op(self.a, "watches")["count"], 0)
        for _ in range(2):
            self.op(self.b, "unwatch", id=self.task)
        self.assertEqual(self.op(self.b, "watches")["count"], 0)

    def test_notification_context_uses_historical_subject_and_matching_watch(self):
        self.op(self.a, "watch", id=self.project)
        first = self.comment(self.task, "First")
        self.op(self.a, "watch", id=self.task)
        second = self.comment(self.task, "Next")
        self.op(self.worker, "update", id=self.task, title="Renamed")
        page = self.op(self.a, "screen", tab="inbox", limit=2)
        self.assertEqual([e["item"] for e in page["items"]], [first["id"], second["id"]])
        notices = [e["notification"] for e in page["items"]]
        for notice in notices:
            self.assertEqual(notice["subject"], {"id": self.task, "kind": "task", "title": "Implement"})
            self.assertFalse(notice["direct"])
        self.assertEqual(notices[0]["watch"]["id"], self.project)
        self.assertEqual(notices[1]["watch"]["id"], self.task)
        self.op(self.worker, "delete", id=self.project)
        self.assertEqual(self.op(self.a, "screen", tab="inbox")["count"], 0)
        self.assertEqual(self.op(self.b, "screen", tab="inbox")["count"], 0)

    def test_inbox_wait_and_private_screen_revisions(self):
        old = self.op(self.a, "screen", tab="details", id=self.task)
        self.op(self.a, "watch", id=self.task)
        watched = self.op(self.a, "screen", tab="details", id=self.task, since=old["revision"])
        self.assertTrue(watched["item"]["watching"])
        self.assertEqual(self.op(self.b, "screen", tab="tree", since=old["revision"]), {"revision": old["revision"]})
        self.assertNotIn("item", self.op(self.a, "screen", id=self.task, since=watched["revision"],
                                         since_watch=watched["watch_revision"]))
        self.assertTrue(self.op(self.a, "wait", timeout=0)["timed_out"])

        def waiter():
            return self.op(Tracker(self.a.block, self.a.agent), "wait", timeout=3)

        with ThreadPoolExecutor(max_workers=1) as pool:
            waiting = pool.submit(waiter)
            time.sleep(0.12)
            self.comment(self.lane, "Elsewhere")
            self.comment(self.task, "Ready")
            delivered = waiting.result(timeout=5)
        self.assertFalse(delivered["timed_out"])
        self.assertEqual(delivered["count"], 1)
        self.assertEqual(delivered["items"][0]["block_id"], self.worker.block)
        before_ack = self.op(self.a, "screen", tab="inbox")
        self.op(self.a, "ack", cursor=before_ack["items"][0]["id"])
        after = self.op(self.a, "screen", tab="inbox", since=before_ack["revision"], since_watch=before_ack["watch_revision"])
        self.assertEqual(after["count"], 0)
        for bad in (-1, 61, True):
            with self.assertRaisesRegex(ValueError, "timeout"):
                self.op(self.a, "wait", timeout=bad)

    def test_artifact_provenance_retry_and_scoped_detach(self):
        self.op(self.a, "watch", id=self.lane)
        spec = dict(id=self.task, kind="patch", location="changes/ui.patch", title="UI patch", description="For review")
        first = self.op(self.worker, "attach", **spec)
        revision = self.op(self.a, "revision")
        self.assertEqual(first, self.op(self.b, "attach", **spec))
        self.assertEqual(self.op(self.a, "revision"), revision)
        with self.assertRaisesRegex(ValueError, "Version changed"):
            self.op(self.b, "attach", **dict(spec, title="Raced"), version=1)
        updated = self.op(self.b, "attach", **dict(spec, title="Reviewed patch"))
        self.assertEqual((updated["id"], updated["agent"], updated["block_id"]), (first["id"], self.b.agent, self.b.block))
        self.op(self.worker, "attach", id=self.task, kind="file", location="path with spaces/result.md")
        page = self.op(self.a, "screen", id=self.task, tab="artifacts", limit=1)
        self.assertEqual(page["items"], [updated])
        self.assertEqual(self.op(self.a, "artifacts", id=self.task, cursor=page["next_cursor"])["count"], 1)
        with self.assertRaisesRegex(ValueError, "No matching artifact"):
            self.op(self.worker, "detach", id=self.lane, artifact=first["id"])
        self.op(self.worker, "detach", id=self.task, artifact=first["id"])
        self.op(self.worker, "detach", id=self.task, artifact=first["id"])
        self.assertEqual(self.op(self.a, "artifacts", id=self.task)["count"], 1)
        self.assertEqual([e["action"] for e in self.op(self.a, "inbox")["items"]],
                         ["attached", "artifact updated", "attached", "detached"])
        self.assertEqual(self.op(self.worker, "attach", **spec)["id"], first["id"])

    def test_optional_coordinator_and_versioned_handoff(self):
        initial = self.op(self.a, "brief", project=self.project)
        self.assertIsNone(initial["coordinator"])
        self.assertEqual(initial["items"][0]["statuses"], {"backlog": 1})
        self.op(self.a, "coordinate", id=self.project)
        p = self.op(self.worker, "get", id=self.project)
        self.assertEqual(p["coordinator"]["block_id"], self.a.block)
        with self.assertRaisesRegex(ValueError, "Coordinated by"):
            self.op(self.b, "coordinate", id=self.project)
        with self.assertRaisesRegex(ValueError, "Version changed"):
            self.op(self.b, "coordinate", id=self.project, version=initial["version"])
        self.op(self.b, "coordinate", id=self.project, version=p["version"])
        self.assertEqual(self.op(self.b, "watches")["count"], 1)
        self.op(self.worker, "update", id=self.task, status="todo")
        self.assertTrue(self.op(self.worker, "claim", project=self.project)["claimed"])
        self.op(self.b, "uncoordinate", id=self.project)
        self.assertIsNone(self.op(self.a, "brief", project=self.project)["coordinator"])

    def test_reopening_completed_work_names_the_new_holder(self):
        self.op(self.worker, "update", id=self.task, status="in progress")
        self.op(self.worker, "update", id=self.task, status="done")
        reopened = self.op(self.b, "update", id=self.task, status="in progress")
        self.assertEqual((reopened["owner_block"], reopened["owner_agent"]), (self.b.block, self.b.agent))


if __name__ == "__main__":
    unittest.main()
