"""Live viewer snapshots and project delivery across independently connected workers."""
import os
import subprocess
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from unittest.mock import patch

from task_cli import Tracker


class DeliveryTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        subprocess.run(["git", "init", "-q", root.name], check=True)
        env = patch.dict(os.environ, REX_TASK_REPOSITORY=root.name, XDG_STATE_HOME=root.name)
        env.start()
        self.addCleanup(env.stop)
        self.lead = Tracker("block:lead", "Lead")
        self.worker = Tracker("block:worker@lab", "Builder", "Build pane")
        self.outsider = Tracker("block:other", "Other")
        self.project = self.lead.run(dict(op="create", kind="project", title="Launch"))["id"]
        self.lane = self.lead.run(dict(op="create", kind="lane", parent=self.project, title="Release"))["id"]
        self.task = self.lead.run(dict(op="create", kind="task", parent=self.lane, title="Ship", status="todo"))["id"]

    def test_two_waiting_views_see_one_claim_and_preserve_event_snapshot(self):
        event = self.worker.run(dict(op="history", id=self.task))["items"][0]
        baseline = self.worker.run(dict(op="event", id=event["id"], live=True))["revision"]
        barrier = Barrier(3)

        def waiter(request):
            barrier.wait()
            return Tracker("block:reader", "Reader").run(dict(request, since=baseline, timeout=4))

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

if __name__ == "__main__":
    unittest.main()
