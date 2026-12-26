"""Watches, inboxes, coordinators, artifacts, reminder delivery and the clock."""
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
import unittest
from unittest.mock import patch

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))
from rexbackend.tasks import coordination as notices, engine, files, reminders, system  # noqa: E402
from rexbackend.tasks.values import Failure  # noqa: E402

LEAD, PEER, OBSERVER = "block:lead", "block:peer@test", "block:reader"


def tracker(db, block):
    return engine.new(db, block, "Lead" if block == LEAD else "Peer", "Pane")


def actors(db):
    return tracker(db, LEAD), tracker(db, PEER), tracker(db, OBSERVER)


class CoordinationTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.tmp = os.path.realpath(directory.name)

    def test_legacy_board(self):
        db = files.Board("")
        db.state = {
            "coordinators": [{"project": 1, "block_id": LEAD, "agent": "Lead"}],
            "watches": [{"item": 1, "block_id": PEER}],
            "artifacts": [{"id": 1, "item": 1, "location": "result", "block_id": PEER, "agent": "Peer"}],
        }
        db.revision = 19
        db.items = {1: {"id": 1, "kind": "project", "project": 1, "title": "Now"},
                    2: {"id": 2, "kind": "comment", "project": 1, "parent": 1}}
        db.events = {19: {"id": 19, "item": 2, "kind": "comment", "project": 1, "action": "created"},
                     3: {"id": 3, "item": 1, "kind": "project", "project": 1, "action": "created",
                         "changes": {"title": [None, "At creation"]}}}
        t = tracker(db, PEER)
        self.assertEqual(notices.coordinator(t, 1)["pane_name"], "")
        history = notices.notification_page(t, {})
        self.assertEqual([e["id"] for e in history["items"]], [3, 19])
        self.assertEqual(history["items"][1]["notification"]["subject"], {"id": 1, "kind": "project", "title": "At creation"})
        self.assertEqual(history["items"][0]["pane_name"], "")
        self.assertIsNone(history["items"][0]["parent"])
        artifact = t.run({"op": "attach", "id": 1, "location": "result"})
        self.assertEqual(db.revision, 19)
        self.assertEqual([artifact[k] for k in ("kind", "pane_name", "title", "description")], ["link", "", "result", ""])

    def test_watches_coordinators_and_artifacts(self):
        path = self.tmp + "/coordination/.tasks"
        found = {}

        def first(db):
            a, b, r = actors(db)
            project = found["project"] = a.run({"op": "create", "kind": "project", "title": "Release"})["id"]
            lane = a.run({"op": "create", "kind": "lane", "parent": project, "title": "Design"})["id"]
            task = found["task"] = a.run({"op": "create", "kind": "task", "parent": lane, "title": "Build"})["id"]
            brief = a.run({"op": "brief", "project": project})
            self.assertIsNone(brief["coordinator"])
            self.assertEqual(brief["items"][0]["statuses"], {"backlog": 1})
            r.run({"op": "watch", "id": project})
            early = b.run({"op": "create", "kind": "comment", "parent": task, "description": "First"})["version"]
            r.run({"op": "watch", "id": task})
            later = found["later"] = b.run({"op": "create", "kind": "comment", "parent": task,
                                            "description": "Second"})["version"]
            b.run({"op": "update", "id": task, "title": "Renamed"})
            page = notices.notification_page(r, {"limit": 1})
            self.assertEqual(page["next_cursor"], early)
            self.assertEqual(page["items"][0]["notification"]["subject"], {"id": task, "kind": "task", "title": "Build"})
            self.assertEqual(page["items"][0]["notification"]["watch"]["id"], project)
            second = notices.notification_page(r, {"cursor": early, "limit": 1})["items"][0]
            self.assertEqual(second["id"], later)
            self.assertEqual(second["notification"]["watch"], {"id": task, "kind": "task", "title": "Renamed"})
            self.assertFalse(second["notification"]["direct"])
            r.run({"op": "watch", "id": task, "since": 0})
            self.assertEqual(notices.watch_state(r)[1], 2)
            with self.assertRaisesRegex(Failure, "since must"):
                r.run({"op": "watch", "id": task, "since": db.revision + 1})
            r.run({"op": "ack", "project": project, "cursor": later})
            self.assertEqual(notices.watch_state(r)[0], 0)
            other = a.run({"op": "create", "kind": "project", "title": "Other"})
            with self.assertRaisesRegex(Failure, "matching inbox"):
                r.run({"op": "ack", "cursor": other["version"]})

            a.run({"op": "coordinate", "id": project})
            revision = db.revision
            a.run({"op": "coordinate", "id": project})
            self.assertEqual(db.revision, revision)
            with self.assertRaisesRegex(Failure, "Coordinated by"):
                b.run({"op": "coordinate", "id": project})
            with self.assertRaisesRegex(Failure, "Version changed"):
                b.run({"op": "coordinate", "id": project, "version": 1})
            b.run({"op": "coordinate", "id": project, "version": a.item(project)["version"]})
            self.assertEqual(notices.coordinator(a, project)["block_id"], PEER)
            b.run({"op": "uncoordinate", "id": project})
            self.assertEqual(db.events[db.revision]["changes"]["coordinator_block_id"], [PEER, None])

            spec = {"op": "attach", "id": task, "location": "patches/fix.patch", "title": "Review"}
            attachment = a.run(dict(spec))
            revision = db.revision
            self.assertEqual(b.run(dict(spec)), attachment)
            self.assertEqual(db.revision, revision)
            spec["title"] = "Reviewed"
            self.assertEqual(b.run(dict(spec))["block_id"], PEER)
            with self.assertRaisesRegex(Failure, "No matching artifact"):
                b.run({"op": "detach", "id": lane, "artifact": attachment["id"]})
            with self.assertRaisesRegex(Failure, "single-line"):
                b.run({"op": "attach", "id": task, "location": "bad\npath"})
            for _ in range(2):
                b.run({"op": "detach", "id": task, "artifact": attachment["id"]})
            self.assertEqual(a.run({"op": "artifacts", "id": task})["count"], 0)
            self.assertEqual(b.run(dict(spec))["id"], attachment["id"])
            self.assertEqual(db.events[db.revision]["changes"]["artifact"], [None, attachment["id"]])
        files.transaction(path, True, first)

        def second(db):
            a, b, r = actors(db)
            cursor = a.item(found["task"])["version"]
            r.run({"op": "ack", "cursor": cursor})
            self.assertEqual(r.run({"op": "ack", "cursor": found["later"]})["acknowledged"], cursor)
            self.assertEqual(r.run({"op": "inbox"})["items"], [])
            self.assertGreater(b.run({"op": "inbox"})["count"], 0)
            a.run({"op": "delete", "id": found["project"]})
            r.run({"op": "unwatch", "id": found["task"]})
            self.assertEqual(r.run({"op": "watches"})["count"], 0)
            self.assertEqual(b.run({"op": "inbox"})["items"], [])
            for name in ("artifacts", "project_read_positions", "coordinators", "watches"):
                self.assertEqual(db.state[name], [])
        files.transaction(path, True, second)

    def test_delivery_retries(self):
        path = self.tmp + "/delivery/.tasks"
        found = {}

        def schedule_all(db):
            a, b, _ = actors(db)
            project = found["project"] = a.run({"op": "create", "kind": "project", "title": "Launch"})["id"]
            b.run({"op": "create", "kind": "comment", "parent": project, "description": "Contributed"})

            def schedule(**spec):
                spec.setdefault("description", "Post the link")
                return a.run(dict(spec, op="remind", project=project))
            absolute = schedule(due="2030-05-01T11:00:00+01:00")
            utc = schedule(due="2030-05-01T10:00:00Z")
            self.assertEqual(absolute["due"], 1903860000)
            self.assertEqual(utc["due"], absolute["due"])
            for r in (absolute, utc):
                for _ in range(2):
                    self.assertEqual(a.run({"op": "cancel_reminder", "id": r["id"]})["status"], "cancelled")
            for bad in [{}, {"delay": True}, {"delay": -1}, {"due": "2030-02-29T00:00Z"}, {"due": "2030-01-01T00:00"},
                        {"delay": 1, "due": "2030-01-01T00:00Z"}, {"delay": 0, "description": "é" * 4001}]:
                with self.assertRaises(Failure, msg=repr(bad)):
                    schedule(**bad)
            found["id"] = schedule(delay=0)["id"]
            a.run({"op": "watch", "id": project})
        files.transaction(path, True, schedule_all)
        calls = {}

        def submit(block, message):
            calls[block] = calls.get(block, 0) + 1
            assert "Project #%d Launch\nPost the link" % found["project"] in message
            # Re-enter from a second transaction while the first clock is dispatching.
            if block == LEAD:
                reminders.tick(path, submit)
                raise RuntimeError("Queue acknowledgement lost")
            return True
        self.assertIsNone(reminders.tick(path, submit))
        self.assertIsNone(reminders.tick(path, submit))
        self.assertEqual(calls, {LEAD: 1, PEER: 1})

        def check(db):
            a, b, r = actors(db)
            status = a.run({"op": "reminders", "project": found["project"], "cursor": found["id"] - 1})["items"][0]
            self.assertEqual([status["status"], status["recipients"], status["queued"]], ["sent", 2, 1])
            for t in (a, b):
                e = notices.notification_page(t, {})["items"][0]
                self.assertEqual(e["id"], status["event"])
                self.assertEqual(e["changes"]["description"], {"before": None, "after": "Post the link"})
                self.assertTrue(e["notification"]["direct"])
                self.assertEqual("watch" in e["notification"], t is a)
                t.run({"op": "ack", "cursor": e["id"]})
                self.assertEqual(t.run({"op": "inbox"})["items"], [])
            self.assertEqual(r.run({"op": "inbox"})["items"], [])
            with self.assertRaisesRegex(Failure, "matching inbox"):
                r.run({"op": "ack", "cursor": status["event"]})
            with self.assertRaisesRegex(Failure, "already sent"):
                a.run({"op": "cancel_reminder", "id": found["id"]})
        files.transaction(path, True, check)

    def test_lead_clock_and_decisions_follow_takeover(self):
        path = self.tmp + "/.tasks"
        lead = "block:12345678-1234-1234-1234-000000000001"
        replacement = "block:12345678-1234-1234-1234-000000000002@peer"
        calls = []

        def action(who, op, **args):
            def execute(db):
                t = tracker(db, who)
                t.viewer = who == OBSERVER
                return t.run(dict(op=op, **args))
            return files.transaction(path, engine.is_write(op), execute)

        def submit(block, message):
            calls.append((block, message))
            return "held" if len(calls) == 2 else True

        with patch.object(reminders.time, "time", return_value=1000) as now:
            project = action(lead, "create", kind="project", title="Delivery")["id"]
            lane = action(lead, "create", kind="lane", title="Main", parent=project)["id"]
            action(lead, "team", project=project, wip=1)
            task = action(lead, "create", kind="task", parent=lane, title="Build")
            self.assertIsNone(reminders.next_wake(path))
            action(lead, "update", id=task["id"], status="todo")
            action(PEER, "create", kind="comment", parent=task["id"], description="Contributor")
            revision = action(lead, "revision")["revision"]
            now.return_value += reminders.LEAD_INTERVAL - 1
            self.assertEqual(reminders.tick(path, submit), 1)
            self.assertFalse(calls)
            now.return_value += 1
            reminders.tick(path, submit)
            reminders.tick(path, submit)
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0][0], lead)
            self.assertIn("Redistribute", calls[0][1])
            self.assertEqual(action(lead, "revision")["revision"], revision)
            task = action(lead, "get", id=task["id"])
            action(OBSERVER, "block", id=task["id"], version=task["version"])
            task = action(lead, "get", id=task["id"])
            action(OBSERVER, "decide", id=task["id"], version=task["version"], description="Private answer",
                   recipient_version=task["recipient_version"])
            self.assertEqual(reminders.tick(path, submit), 30)
            self.assertNotIn("Private answer", calls[1][1])
            self.assertIn("Read comment", calls[1][1])
            action(replacement, "recover", project=project, version=action(lead, "get", id=project)["version"],
                   description="Handoff")
            now.return_value += 30
            reminders.tick(path, submit)
            self.assertEqual(calls[2], (replacement, calls[1][1]))
            now.return_value += reminders.LEAD_INTERVAL * 2
            reminders.tick(path, submit)
            self.assertEqual(len(calls), 4, "No backlog of missed checks")
            self.assertEqual(calls[3][0], replacement)
            action(replacement, "cancel", id=task["id"])
            self.assertIsNone(reminders.next_wake(path))
            action(replacement, "uncoordinate", id=project)
            self.assertIsNone(reminders.tick(path, submit))
            self.assertEqual(len(calls), 4)

    def test_clock_ticks_on_deadlines_and_signal_changes(self):
        path = self.tmp + "/timer/.tasks"
        os.makedirs(path)
        signal = path + "/.clock"
        system.atomic(signal, "old")
        delays, naps = [300, None], []
        ticks = []

        def fake_tick(board):
            ticks.append(board)
            return delays[len(ticks) - 1]

        def nap(seconds):
            naps.append(seconds)
            if len(naps) == 2:
                system.atomic(signal, "new")
        original = reminders.tick
        reminders.tick = fake_tick
        try:
            reminders.clock(path, sleep=nap)
        finally:
            reminders.tick = original
        self.assertEqual((ticks, naps), ([path, path], [1, 1]))

    def test_detached_clock_holds_the_legacy_lock(self):
        path = self.tmp + "/clock/.tasks"
        found = {}

        def setup(db):
            a = tracker(db, LEAD)
            found["project"] = a.run({"op": "create", "kind": "project", "title": "Headless"})["id"]
            found["later"] = a.run({"op": "remind", "project": found["project"], "delay": 240,
                                    "description": "Later"})["id"]
        files.transaction(path, True, setup)
        # Every background and tick process gets a rex that fails: no pane takes part.
        fake = Path(self.tmp) / "rex"
        fake.write_text("#!/bin/sh\nexit 1\n")
        fake.chmod(0o700)
        env = dict(os.environ, PATH=self.tmp + os.pathsep + os.environ["PATH"], PYTHONDONTWRITEBYTECODE="1")
        cli = [sys.executable, str(BACKEND), "tasks"]
        tick = subprocess.run(cli + ["--tick", path], env=env, capture_output=True, text=True, check=True)
        self.assertGreater(json.loads(tick.stdout)["delay"], 0)
        for _ in range(2):
            subprocess.run(cli + ["--resume", path], env=env, check=True)

        def held():
            fd = os.open(path + "/.clock", os.O_RDWR)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return False
            except OSError:
                return True
            finally:
                os.close(fd)
        deadline = time.time() + 5
        while not held() and time.time() < deadline:
            time.sleep(0.05)
        self.assertTrue(held(), "the detached clock holds the .clock lock")

        def replace(db):
            a = tracker(db, LEAD)
            a.run({"op": "cancel_reminder", "id": found["later"]})
            a.run({"op": "remind", "project": found["project"], "delay": 0, "description": "Now"})
        files.transaction(path, True, replace)
        wake = ("import sys; sys.path.insert(0, sys.argv[1])\n"
                "from rexbackend.tasks import reminders; reminders.ensure_clock(sys.argv[2], True)")
        subprocess.run([sys.executable, "-c", wake, str(BACKEND), path], env=env, check=True)
        for _ in range(100):
            state = json.loads(Path(path + "/.board.json").read_text())
            if state["reminders"][1]["status"] == "sent" and state["reminder_deliveries"][0]["status"] == "inbox":
                self.assertEqual(len(state["reminder_deliveries"]), 1)
                out = subprocess.run(cli + ["--tick", path], env=env, capture_output=True, text=True, check=True)
                self.assertEqual(json.loads(out.stdout), {"delay": None})
                for _ in range(50):
                    if not held():
                        return
                    time.sleep(0.1)
                self.fail("An idle reminder clock still holds its lock")
            time.sleep(0.15)
        self.fail("The detached clock did not publish the reminder")


if __name__ == "__main__":
    unittest.main()
