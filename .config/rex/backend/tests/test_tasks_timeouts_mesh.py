"""Time limits between two computers: real daemons, stores and board clocks. Only rex and the wall clock are fake."""
import fcntl
import os
import signal
import subprocess
import sys
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_tasks_mesh as rig  # noqa: E402

# The store and its clock read the time plus the seconds in a file, also while they run. Mesh keeps the real time.
AHEAD = """
import sys, time
from pathlib import Path
ahead, now = Path(__file__).with_name("ahead"), time.time_ns
def moved():
    # sys.argv is not set yet while this file loads.
    return now() + (int(ahead.read_text()) * 10**9 if getattr(sys, "argv", [])[1:2] == ["tasks"] else 0)
time.time_ns, time.time = moved, lambda: moved() / 1e9
"""
MINUTE = 60
# The clock looks at the time every second.
LOOK = 3
# What tells the three notices apart: who is next, who holds the task, and that it is over.
NEXT, HOLDS, REOPENED = "the lead is told", "agent-builder holds it", "reopened"


class TimeLimits(rig.TwoComputers):
    # The rig brings its own tests, which run where they are.
    for name in [name for name in dir(rig.TwoComputers) if name.startswith("test")]:
        locals()[name] = None
    del name

    def setUp(self):
        self.ahead = 0
        super().setUp()
        self.addCleanup(self.stop_clocks)
        self.number = self.project("a", "agent-lead", "create", "Search")["id"]
        self.project("a", "agent-lead", "api", "coordinate", f"id={self.number}")
        lane = self.project("a", "agent-lead", "lane", self.number, "Index")["id"]
        self.task = self.project("a", "agent-lead", "task", lane, "Build index", "--ready")["id"]
        self.assertTrue(self.project("b", "agent-builder", "claim", f"{self.number}@a")["claimed"])
        self.board = self.clones["a"].resolve() / ".tasks"

    def node(self, *args, **options):
        folder = self.root / "time"
        if not folder.exists():
            folder.mkdir()
            (folder / "sitecustomize.py").write_text(AHEAD)
            (folder / "ahead").write_text("0")
        super().node(*args, **options)

    def env(self, host, **extra):
        return super().env(host, PYTHONPATH=str(self.root / "time"), **extra)

    def later(self, minutes):
        self.ahead += round(minutes * MINUTE)
        draft = self.root / "time/new"
        draft.write_text(str(self.ahead))
        draft.replace(self.root / "time/ahead")

    def clocks(self):
        """The clocks of this board and no other."""
        rows = subprocess.run(["ps", "-axww", "-o", "pid=,command="], capture_output=True, text=True, check=True).stdout
        return [int(row.split()[0]) for row in rows.splitlines() if row.endswith(f" tasks --supervise {self.board}")]

    def stop_clocks(self):
        for pid in self.clocks():
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def show(self):
        return self.project("a", "agent-lead", "show", self.task)["item"]

    def notices(self, host, agent):
        """Unread mail without the check-ins that a lead gets every ten minutes anyway."""
        return [row for row in self.run_mesh(host, "inbox", agent=agent) if "Lead check-in" not in row["message"]]

    def told(self, host, agent, words):
        """The one notice that arrives, and nothing else."""
        rows = self.wait_for(lambda: self.notices(host, agent), len, 15)
        self.run_mesh(host, "ack", agent=agent)
        self.assertEqual([row["from"] for row in rows], ["project@a"], rows)
        text = rows[0]["message"]
        self.assertIn(f"#{self.task}", text)
        self.assertIn(words, text)
        self.assertEqual("reopened" in text, words == REOPENED, text)

    def quiet(self, *who):
        time.sleep(LOOK)
        for host, agent in who or (("a", "agent-lead"), ("b", "agent-builder")):
            self.assertEqual(self.notices(host, agent), [], agent)

    def test_an_unchanged_task_warns_the_owner_then_the_lead_and_reopens(self):
        before = self.show()
        self.assertEqual(before["limit_minutes"], 60)
        self.assertNotIn("timeout_stage", before)
        self.later(58)
        self.quiet()
        self.later(3)
        self.told("b", "agent-builder", NEXT)
        self.quiet()
        warned = self.show()
        self.assertEqual((warned["timeout_stage"], warned["version"], warned["status_since"]),
                         ("owner", before["version"], before["status_since"]))

        # Talking about it is no change.
        self.project("b", "agent-builder", "comment", f"{self.task}@a", "Still here")
        self.later(8)
        self.quiet()
        self.later(3)
        self.told("a", "agent-lead", HOLDS)
        self.quiet()
        warned = self.show()
        self.assertEqual((warned["timeout_stage"], warned["status"], warned["version"]),
                         ("lead", "in progress", before["version"]))

        self.later(8)
        self.quiet()
        self.assertEqual(self.show()["status"], "in progress")
        self.later(3)
        self.told("b", "agent-builder", REOPENED)
        self.told("a", "agent-lead", REOPENED)
        self.quiet()
        after = self.show()
        self.assertEqual(after["status"], "todo")
        for key in ("owner_block", "limit_minutes", "timeout_stage", "timeout_due"):
            self.assertNotIn(key, after)
        self.later(30)
        self.quiet(("b", "agent-builder"))
        # A new claim has a whole hour again.
        claimed = self.project("b", "agent-builder", "claim", f"{self.number}@a")
        self.assertEqual(claimed["task"]["id"], f"{self.task}@a")
        self.later(50)
        self.quiet(("b", "agent-builder"))

    def test_a_new_status_cancels_the_escalation(self):
        self.later(61)
        self.told("b", "agent-builder", NEXT)
        self.project("b", "agent-builder", "move", f"{self.task}@a", "in review")
        self.assertNotIn("timeout_stage", self.show())
        self.later(25)
        self.quiet()
        task = self.show()
        self.assertEqual((task["status"], task["owner_agent"]), ("in review", "agent-builder"))
        # The review has an hour of its own, and starts with the owner again.
        self.later(36)
        self.told("b", "agent-builder", NEXT)
        self.quiet()
        self.assertEqual(self.show()["timeout_stage"], "owner")
        # At the last step, too.
        self.later(11)
        self.told("a", "agent-lead", HOLDS)
        self.project("b", "agent-builder", "move", f"{self.task}@a", "done")
        self.later(11)
        self.quiet()
        self.assertEqual(self.show()["status"], "done")

    def test_a_restarted_clock_skips_no_grace_beside_an_earlier_one(self):
        # A clock of an earlier release holds this lock for as long as it has work.
        with open(self.board / ".clock", "a") as earlier:
            fcntl.flock(earlier, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.later(61)
            self.show()
            self.told("b", "agent-builder", NEXT)
            self.stop_clocks()
            self.wait_for(self.clocks, lambda pids: not pids)
            # Everything was due long ago, but the lead has not heard of it.
            self.later(300)
            self.show()
            self.told("a", "agent-lead", HOLDS)
            self.quiet()
            self.assertEqual((self.show()["status"], self.show()["timeout_stage"]), ("in progress", "lead"))
            self.assertEqual(len(self.clocks()), 1)
            self.later(11)
            self.told("a", "agent-lead", REOPENED)
            self.told("b", "agent-builder", REOPENED)
            self.quiet()
            self.assertEqual(self.show()["status"], "todo")

    def test_an_owner_whose_computer_was_away_gets_one_warning(self):
        self.run_mesh("b", "stop")
        self.later(61)
        self.wait_for(self.show, lambda task: task.get("timeout_stage") == "owner")
        time.sleep(LOOK)
        self.run_mesh("b", "start")
        self.wait_for(lambda: self.roster("a"), lambda rows: len(rows) == 2, 30)
        self.later(1)
        self.told("b", "agent-builder", NEXT)
        self.later(1)
        self.quiet()


if __name__ == "__main__":
    unittest.main()
