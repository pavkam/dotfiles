"""Live viewer snapshots and project delivery across independently connected workers."""
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path
from threading import Barrier
from unittest.mock import patch

PLUGIN = Path(__file__).resolve().parents[1] / "plugins/tasks"
sys.path.insert(0, str(PLUGIN))
import reminders
from store import Tracker, connect


class DeliveryTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        subprocess.run(["git", "init", "-q", root.name], check=True)
        env = patch.dict(os.environ, REX_TASK_REPOSITORY=root.name, XDG_STATE_HOME=root.name)
        env.start()
        self.addCleanup(env.stop)
        self.db = connect()
        self.addCleanup(self.db.close)
        self.lead = Tracker(self.db, "block:lead", "Lead")
        self.worker = Tracker(self.db, "block:worker@lab", "Builder", "Build pane")
        self.outsider = Tracker(self.db, "block:other", "Other")
        self.project = self.lead.run(dict(op="create", kind="project", title="Launch"))["id"]
        self.lane = self.lead.run(dict(op="create", kind="lane", parent=self.project, title="Release"))["id"]
        self.task = self.lead.run(dict(op="create", kind="task", parent=self.lane, title="Ship", status="todo"))["id"]

    def schedule(self, **args):
        return self.lead.run(dict(op="remind", project=self.project, description="Post the delivery link", **args))

    def test_timer_uses_the_scheduled_repository(self):
        self.schedule(delay=180)
        database = self.db.execute("PRAGMA database_list").fetchone()[2]
        with patch("reminders.subprocess.Popen") as start:
            reminders.ensure_clock(self.db)
        self.assertEqual(start.call_args.args[0][-1], database)
        with tempfile.TemporaryDirectory() as elsewhere:
            result = subprocess.run([sys.executable, reminders.__file__, "--tick", database],
                                    cwd=elsewhere, env=dict(os.environ, REX_TASK_REPOSITORY=elsewhere),
                                    capture_output=True, text=True, check=True)
            self.assertGreater(json.loads(result.stdout)["delay"], 0)
            self.assertFalse((Path(elsewhere) / ".tasks").exists())

    def test_deadline_inbox_ack_and_queue_receipt(self):
        reminder = self.schedule(delay=0)
        self.worker.run(dict(op="claim", project=self.project))
        self.lead.run(dict(op="watch", id=self.project))
        sent = {}

        def submit(block, text):
            self.assertNotIn(block, sent)
            sent[block] = text
            return block == self.worker.block

        for _ in range(2):
            self.assertIsNone(reminders.tick(self.db, submit))
        self.assertEqual(set(sent), {self.lead.block, self.worker.block})
        self.assertIn("Post the delivery link", sent[self.worker.block])
        status = self.lead.run(dict(op="reminders", project=self.project))["items"][0]
        self.assertEqual((status["status"], status["recipients"], status["queued"]), ("sent", 2, 1))
        for t in (self.lead, self.worker):
            page = t.run(dict(op="wait", timeout=0))
            self.assertEqual([e["action"] for e in page["items"]], ["delivery reminder"])
            self.assertEqual(page["items"][0]["changes"]["description"]["after"], "Post the delivery link")
            notice = t.run(dict(op="screen", tab="inbox"))["items"][0]["notification"]
            self.assertTrue(notice["direct"])
            self.assertEqual("watch" in notice, t is self.lead)
            self.assertEqual(notice["subject"]["title"], "Launch")
            t.run(dict(op="ack", cursor=status["event"]))
            self.assertEqual(t.run(dict(op="inbox"))["count"], 0)
        self.assertEqual(self.outsider.run(dict(op="inbox"))["count"], 0)
        with self.assertRaisesRegex(ValueError, "matching inbox"):
            self.outsider.run(dict(op="ack", cursor=status["event"]))
        with self.assertRaisesRegex(ValueError, "already sent"):
            self.lead.run(dict(op="cancel_reminder", id=reminder["id"]))

    def test_deadlines_cancellation_paging_and_archiving(self):
        a = self.schedule(due="2030-05-01T11:00:00+01:00")
        b = self.schedule(due="2030-05-01T10:00:00Z")
        self.assertEqual(a["due"], b["due"])
        for args in ({}, {"due": "2030-01-01"}, {"delay": True}, {"delay": -5},
                     {"due": "2030-01-01T11:00:00Z", "delay": 1}):
            with self.assertRaises(ValueError):
                self.schedule(**args)
        for _ in range(2):
            self.assertEqual(self.lead.run(dict(op="cancel_reminder", id=a["id"]))["status"], "cancelled")
        first = self.lead.run(dict(op="reminders", project=self.project, limit=1))
        second = self.lead.run(dict(op="reminders", project=self.project, cursor=first["next_cursor"]))
        self.assertEqual([i["id"] for i in second["items"]], [b["id"]])
        self.lead.run(dict(op="delete", id=self.project))
        reminders.publish(self.db, b["due"] + 10)
        self.assertIsNone(reminders.next_wake(self.db))
        self.assertEqual(self.db.execute("SELECT count(*) FROM reminder_deliveries").fetchone()[0], 0)

    def test_two_waiting_views_see_one_claim_and_preserve_event_snapshot(self):
        event = self.worker.run(dict(op="history", id=self.task))["items"][0]
        baseline = self.worker.run(dict(op="event", id=event["id"], live=True))["revision"]
        barrier = Barrier(3)

        def waiter(request):
            with closing(connect()) as db:
                barrier.wait()
                return Tracker(db, "block:reader", "Reader").run(dict(request, since=baseline, timeout=4))

        with ThreadPoolExecutor(max_workers=2) as pool:
            board = pool.submit(waiter, dict(op="screen", tab="tree"))
            record = pool.submit(waiter, dict(op="revision", id=self.task))
            barrier.wait()
            time.sleep(0.1)
            self.worker.run(dict(op="claim", project=self.project))
            for reply in (board.result(timeout=2), record.result(timeout=2)):
                self.assertGreater(reply["revision"], baseline)
                self.assertEqual((reply["activity"]["summary"], reply["activity"]["agent"],
                                  reply["activity"]["subject_title"]), ("Claimed task", "Builder", "Ship"))
        self.assertEqual(self.worker.run(dict(op="event", id=event["id"])), event)
        other = self.outsider.run(dict(op="create", kind="project", title="Unrelated"))
        changed = self.worker.run(dict(op="screen", tab="details", id=self.task, since=other["version"] - 1))
        self.assertNotIn("activity", changed)

    def test_one_publication_with_concurrent_clocks(self):
        self.schedule(delay=0)
        gate = Barrier(2)

        def publish():
            with closing(connect()) as db:
                gate.wait()
                reminders.publish(db, int(time.time()))
        with ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(lambda _: publish(), range(2)))
        self.assertEqual(self.db.execute("SELECT count(*) FROM events WHERE action='delivery reminder'").fetchone()[0], 1)
        self.assertEqual(self.db.execute("SELECT count(*) FROM reminder_deliveries").fetchone()[0], 1)

    def test_remote_submission_checks_receipt_and_passes_message_as_data(self):
        block = "block:00000000-0000-0000-0000-000000000000"
        with patch.object(subprocess, "run") as run, patch("participant.settings", return_value={"ssh_config": "/config/ssh"}):
            run.return_value = subprocess.CompletedProcess([], 0, '{"queued":true}')
            self.assertTrue(reminders.notify(block + "@workstation", "Two\nlines"))
            argv = run.call_args.args[0]
            self.assertEqual(argv[:4], ["ssh", "-F", "/config/ssh", "-T"])
            self.assertEqual(argv[-2], "workstation")
            self.assertIn("rex do -b " + block + " task_message --args - --json", argv[-1])
            self.assertEqual(json.loads(run.call_args.kwargs["input"]), {"message": "Two\nlines"})
            run.return_value = subprocess.CompletedProcess([], 0, '{"queued":false}')
            self.assertFalse(reminders.notify(block, "Ping"))
            self.assertFalse(reminders.notify(block + "@-invalid", "Ping"))
            self.assertEqual(run.call_count, 2)


if __name__ == "__main__":
    unittest.main()
