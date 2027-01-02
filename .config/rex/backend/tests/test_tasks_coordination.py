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
from rexbackend.tasks import coordination as notices, engine, files, local_request, reminders, system, timeouts  # noqa: E402
from rexbackend.tasks.values import Failure  # noqa: E402

LEAD, PEER, OBSERVER = "block:lead", "block:peer@test", "block:reader"


def tracker(db, block, pane="Pane"):
    return engine.new(db, block, "Lead" if block == LEAD else "Peer", pane)


def actors(db):
    return tracker(db, LEAD), tracker(db, PEER), tracker(db, OBSERVER)


class LeadClockTests(unittest.TestCase):
    lead = "block:12345678-1234-1234-1234-000000000001"
    replacement = "block:12345678-1234-1234-1234-000000000002@peer"

    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = os.path.realpath(directory.name) + "/.tasks"
        clock = patch.object(reminders.time, "time", return_value=1000)
        self.now = clock.start()
        self.addCleanup(clock.stop)
        # Time limits have their own tests in test_tasks_timeouts.py. Here only the lead has deadlines.
        untimed = patch.object(timeouts, "timed", return_value=False)
        untimed.start()
        self.addCleanup(untimed.stop)
        self.calls, self.questions = [], []
        self.project = self.action("create", kind="project", title="Delivery")["id"]
        self.lane = self.action("create", kind="lane", title="Main", parent=self.project)["id"]

    def action(self, op, who=None, pane="Pane", **args):
        def execute(db):
            t = tracker(db, who or self.lead, pane)
            t.viewer = who == OBSERVER
            return t.run(dict(op=op, **args))
        return files.transaction(self.path, engine.is_write(op), execute)

    def enroll(self, who, role, **args):
        member = self.action("join", who, project=self.project)["member"]
        self.action("assign", project=self.project, member=member, role=role, **args)
        return member

    def submit(self, task, attempt=1):
        self.action("attach", id=task, location="commit:%d" % attempt)
        return self.action("update", id=task, status="in review")["version"]

    def tick(self, seconds=reminders.LEAD_INTERVAL, send=None):
        def deliver(block, message, payload=None):
            if payload:
                self.questions.append((message, payload))
                return True
            self.calls.append((block, message))
            return send() if send else True
        self.now.return_value += seconds
        return reminders.tick(self.path, deliver)

    def reviewed_task(self):
        self.action("team", project=self.project, wip=1)
        task = self.action("create", kind="task", parent=self.lane, title="Build", status="todo")["id"]
        self.action("claim", project=self.project)
        version = self.submit(task)
        for role in ("reviewer", "ux"):
            member = self.enroll("block:" + role, role)
            review = self.action("review", "block:" + role, id=task, version=version, description="Checked")
            self.action("assign", project=self.project, member=member, role="remove")
        return task, review["version"]

    def test_recheck_each_project_before_claiming_the_next_notice(self):
        self.action("coordinate", id=self.project)
        self.action("create", kind="task", parent=self.lane, title="First", status="todo")
        project = self.action("create", kind="project", title="Other")["id"]
        self.action("coordinate", self.replacement, id=project)
        lane = self.action("create", kind="lane", parent=project, title="Main")["id"]
        task = self.action("create", kind="task", parent=lane, title="Second", status="todo")["id"]
        record = Path(self.path, str(project), str(lane), str(task), "task.json")

        def block_second():
            record.write_text(json.dumps(dict(json.loads(record.read_text()), status="blocked")))
            return True

        self.tick(send=block_second)
        self.assertEqual(self.action("get", id=task)["effective_status"], "blocked")
        self.assertEqual([block for block, _ in self.calls], [self.lead])

    def test_renaming_the_lead_preserves_the_deadline_and_completed_handoff(self):
        self.reviewed_task()
        self.assertIsNone(self.tick())
        self.action("team", project=self.project, wip=1, pane="Renamed")
        self.assertIsNone(self.tick())
        self.assertEqual(len(self.calls), 1)
        self.action("join", PEER, project=self.project)
        self.now.return_value += reminders.LEAD_INTERVAL - 1
        self.action("team", project=self.project, wip=1, pane="Renamed again")
        self.assertEqual(reminders.next_wake(self.path), 1)

    def test_a_held_review_check_retries_once_the_draft_clears(self):
        self.reviewed_task()
        self.assertEqual(self.tick(send=lambda: "held"), 30)
        self.action("team", project=self.project, wip=1, pane="Renamed")
        self.assertEqual(self.tick(29), 1)
        self.assertIsNone(self.tick(1))
        self.assertIsNone(self.tick())
        self.assertEqual(len(self.calls), 2)
        self.assertEqual(self.calls[0], self.calls[1])

    def test_ack_cancels_the_held_review_without_accelerating_other_work(self):
        _, cursor = self.reviewed_task()
        self.action("join", PEER, project=self.project)
        self.assertEqual(self.tick(send=lambda: "held"), 30)
        self.action("ack", project=self.project, cursor=cursor)
        self.assertEqual(self.tick(reminders.LEAD_INTERVAL - 1), 1)
        self.assertEqual(len(self.calls), 1)
        self.tick(1, send=lambda: "held")
        self.assertEqual(self.tick(reminders.LEAD_INTERVAL - 1), 1)
        self.assertEqual(len(self.calls), 2, "A pending member alone keeps the ordinary cadence")

    def test_rework_cancels_a_held_review_before_the_next_submission(self):
        task, _ = self.reviewed_task()
        self.assertEqual(self.tick(send=lambda: "held"), 30)
        self.action("update", id=task, status="in progress")
        self.assertIsNone(reminders.next_wake(self.path))
        version = self.submit(task, 2)
        self.enroll(PEER, "reviewer")
        self.action("review", PEER, id=task, version=version, description="Rechecked")
        self.assertEqual(self.tick(reminders.LEAD_INTERVAL - 1), 1)
        self.assertEqual(len(self.calls), 1)
        self.assertIsNone(self.tick(1))
        self.assertEqual(len(self.calls), 2)

    def test_held_receipt_after_takeover_cannot_change_the_new_leads_deadline(self):
        self.reviewed_task()

        def takeover():
            self.action("recover", self.replacement, project=self.project,
                        version=self.action("get", id=self.project)["version"], description="New lead")
            return "held"

        self.tick(send=takeover)
        self.assertEqual(self.tick(reminders.LEAD_INTERVAL - 1), 1)
        self.assertIsNone(self.tick(1))
        self.assertEqual([block for block, _ in self.calls], [self.lead, self.replacement])

    def test_a_lost_receipt_never_retries_the_review(self):
        self.reviewed_task()

        def lost_receipt():
            raise RuntimeError("Unknown delivery outcome")

        self.assertEqual(self.tick(send=lambda: "held"), 30)
        self.assertIsNone(self.tick(30, send=lost_receipt))
        self.assertIsNone(self.tick())
        self.assertEqual(len(self.calls), 2)

    def test_a_persistent_draft_stops_retrying_the_review_after_ten_minutes(self):
        self.reviewed_task()
        self.assertEqual(self.tick(send=lambda: "held"), 30)
        for _ in range(19):
            self.assertEqual(self.tick(30, send=lambda: "held"), 30)
        self.assertIsNone(self.tick(30, send=lambda: "held"))
        self.assertIsNone(self.tick())
        self.assertEqual(len(self.calls), 21)

    def test_a_held_reminder_retries_until_the_draft_clears(self):
        for text in ("First", "Second"):
            self.action("remind", project=self.project, delay=0, description=text)
        self.assertEqual(self.tick(0, send=lambda: "held"), 30)
        self.assertEqual(len(self.calls), 2, "One attempt each, however many sends a tick allows")
        self.assertEqual(self.tick(29), 1)
        self.assertEqual(len(self.calls), 2)
        self.assertIsNone(self.tick(1))
        self.assertIsNone(self.tick())
        self.assertEqual(self.calls[2:], self.calls[:2])
        rows = self.action("reminders", project=self.project)["items"]
        self.assertEqual([(r["recipients"], r["queued"]) for r in rows], [(1, 1), (1, 1)])

    def test_a_held_reminder_stops_after_ten_minutes_a_lost_receipt_or_a_read_inbox(self):
        def remind():
            self.calls.clear()
            self.action("remind", project=self.project, delay=0, description="Ping")
            self.assertEqual(self.tick(0, send=lambda: "held"), 30)

        def lost_receipt():
            raise RuntimeError("Unknown delivery outcome")

        remind()
        for _ in range(19):
            self.assertEqual(self.tick(30, send=lambda: "held"), 30)
        self.assertIsNone(self.tick(30, send=lambda: "held"))
        self.assertEqual(len(self.calls), 21)
        remind()
        self.assertIsNone(self.tick(30, send=lost_receipt))
        self.assertEqual(len(self.calls), 2)
        remind()
        self.action("ack", cursor=self.action("inbox")["items"][-1]["id"])
        self.assertIsNone(self.tick(30))
        self.assertEqual(len(self.calls), 1)

    def test_quiet_until_a_member_or_question_needs_the_lead(self):
        self.action("team", project=self.project, wip=1)
        builder = self.action("join", PEER, project=self.project)
        self.tick()
        self.assertEqual(len(self.calls), 1, "A waiting member needs an assignment")
        self.action("assign", project=self.project, member=builder["member"], role="builder")
        self.assertIsNone(reminders.next_wake(self.path))
        task = self.action("create", kind="task", parent=self.lane, title="Build", status="todo")["id"]
        self.action("claim", PEER, project=self.project)
        self.tick()
        self.tick()
        self.assertEqual(len(self.calls), 3, "A teammate is working")
        self.action("update", PEER, id=task, status="blocked")
        self.assertIsNone(reminders.next_wake(self.path))
        question = self.action("ask", PEER, id=task, description="Choose a release")
        self.tick()
        self.assertEqual(len(self.calls), 4, "A blocked teammate asked a question")
        self.action("request_decision", id=task, question=question["id"], questions=[{"type": "text", "prompt": "Please choose"}],
                    version=self.action("get", id=task)["version"])
        self.assertIsNone(self.tick(), "Only the user can answer the escalated question")
        self.assertEqual(len(self.questions), 1)
        self.assertEqual(self.questions[0][1]["type"], "question")
        self.assertIn("Please choose", self.questions[0][0])
        other = self.action("ask", PEER, id=task, description="Which build?")
        self.assertIsNotNone(reminders.next_wake(self.path))
        self.action("answer", id=other["id"], description="The first")
        self.assertIsNone(self.tick())
        self.assertEqual(len(self.calls), 4)

    def test_quiet_holds_keep_ordinary_reminders_and_direct_decisions(self):
        self.action("team", project=self.project, wip=2)
        first = self.action("create", kind="task", parent=self.lane, title="One", status="todo")["id"]
        self.action("claim", project=self.project)
        self.assertIsNone(reminders.next_wake(self.path), "The lead alone has nobody to check")
        second = self.action("create", kind="task", parent=self.lane, title="Two", status="todo")
        self.action("block", OBSERVER, id=second["id"], version=second["version"])
        self.assertIsNone(reminders.next_wake(self.path))
        self.action("remind", project=self.project, delay=1, description="Explicit")
        self.assertIsNone(self.tick(1))
        self.assertTrue(self.calls)
        self.assertTrue(all("Explicit" in text for _, text in self.calls))
        self.calls.clear()
        held = self.action("get", id=second["id"])
        self.action("decide", OBSERVER, id=held["id"], version=held["version"], description="Proceed",
                    recipient_version=held["recipient_version"])
        self.assertIsNone(self.tick(0), "The lead queue is reserved until the lead is free")
        self.assertEqual(len(self.calls), 1)
        self.assertIn("User decision", self.calls[0][1])
        self.action("cancel", id=first)
        self.assertEqual(self.tick(reminders.LEAD_INTERVAL - 1), 1)
        self.tick(1)
        self.assertIn("Lead check-in", self.calls[1][1])

    def test_ready_work_respects_wip_dependencies_and_other_projects_scopes(self):
        self.action("team", project=self.project, wip=1)
        first = self.action("create", kind="task", parent=self.lane, title="Slot", status="todo")["id"]
        self.action("claim", project=self.project)
        self.action("update", id=first, status="blocked")
        task = self.action("create", kind="task", parent=self.lane, title="Build", status="todo")["id"]
        self.assertIsNone(reminders.next_wake(self.path), "A held slot counts against WIP")
        self.action("team", project=self.project, wip=2)
        self.assertIsNotNone(reminders.next_wake(self.path))
        self.action("depend", id=task, requires=first)
        self.assertIsNone(reminders.next_wake(self.path))
        other = self.action("create", kind="project", title="Other")["id"]
        lane = self.action("create", kind="lane", parent=other, title="Other")["id"]
        holder = self.action("create", PEER, kind="task", parent=lane, title="Writer", status="in progress")["id"]
        self.action("scope", id=holder, repo="repo", path="src")
        self.action("scope", id=task, repo="repo", path="src/lib")
        self.action("undepend", id=task, requires=first)
        self.assertIsNone(self.tick(), "A writer in another project still owns the file")
        self.action("unscope", id=holder, repo="repo", path="src")
        self.tick()
        self.assertEqual(len(self.calls), 1)
        self.action("depend", id=self.project, requires=other)
        self.assertIsNone(reminders.next_wake(self.path), "Inherited prerequisites apply too")
        self.action("update", id=holder, status="done")
        self.assertIsNotNone(reminders.next_wake(self.path))

    def test_ordinary_coordinator_quiets_and_rearms_after_handoff(self):
        self.action("coordinate", id=self.project)
        task = self.action("create", kind="task", parent=self.lane, title="Solo", status="in progress")["id"]
        self.assertIsNone(reminders.next_wake(self.path))
        self.action("update", id=task, status="in review")
        self.assertIsNone(self.tick(), "An ordinary project has no formal review requirement")
        self.action("coordinate", self.replacement, id=self.project,
                    version=self.action("get", id=self.project)["version"])
        self.tick()
        self.assertEqual([block for block, _ in self.calls], [self.replacement])
        for state in ("blocked", "backlog", "done"):
            self.action("update", id=task, status=state)
            self.assertIsNone(self.tick())
        self.action("update", id=task, status="todo")
        self.assertIsNotNone(reminders.next_wake(self.path))
        self.action("uncoordinate", self.replacement, id=self.project)
        self.assertIsNone(self.tick())
        self.assertEqual(len(self.calls), 1)

    def test_roster_changes_wake_and_retire_the_clock(self):
        self.action("team", project=self.project, wip=1)
        signal = Path(self.path, ".clock")
        with patch("rexbackend.tasks.repository.board", return_value=self.path), patch.object(system, "detach") as start:
            member = local_request(PEER, "Peer", {"op": "join", "project": self.project}, "Peer")
            start.assert_called_once()
            self.assertIsNotNone(reminders.next_wake(self.path))
            signal.write_text("sleeping")
            local_request(self.lead, "Lead", {"op": "assign", "project": self.project,
                                             "member": member["member"], "role": "reviewer"}, "Lead")
            self.assertIsNone(reminders.next_wake(self.path))
            self.assertNotEqual(signal.read_text(), "sleeping")
            start.assert_called_once()

    def test_resume_prepares_the_clock_lock_before_launching_the_supervisor(self):
        self.action("coordinate", id=self.project)
        self.action("create", kind="task", parent=self.lane, title="Build", status="todo")
        with patch.object(system, "detach") as start:
            reminders.ensure_clock(self.path, False)
            start.assert_called_once()
            self.assertTrue(Path(self.path, ".clock").is_file())

    def test_file_edits_reconciled_by_a_poll_can_restart_a_quiet_clock(self):
        self.action("coordinate", id=self.project)
        task = self.action("create", kind="task", parent=self.lane, title="Build", status="blocked")["id"]
        record = Path(self.path, str(self.project), str(self.lane), str(task), "task.json")
        values = json.loads(record.read_text())
        values["status"] = "todo"
        record.write_text(json.dumps(values))
        with patch("rexbackend.tasks.repository.board", return_value=self.path), patch.object(system, "detach") as start:
            local_request(self.lead, "Lead", {"op": "screen", "tab": "tree"}, "Lead")
            self.assertIsNotNone(reminders.next_wake(self.path))
            start.assert_called_once()

    def test_lead_waiting_on_a_reviewed_submission_stays_quiet(self):
        self.action("team", project=self.project, wip=1)
        reviewer = self.enroll("block:review", "reviewer")
        ux = self.enroll("block:ux", "ux", lane=self.lane)
        task = self.action("create", kind="task", parent=self.lane, title="Build", status="todo")["id"]
        self.action("claim", project=self.project)
        version = self.submit(task)
        self.action("review", "block:review", id=task, version=version, description="Checked")
        self.tick()
        self.assertEqual(len(self.calls), 1, "The UX review is still missing")
        review = self.action("review", "block:ux", id=task, version=version, description="Checked")
        self.action("ack", project=self.project, cursor=review["version"])
        for member in (reviewer, ux):
            self.action("assign", project=self.project, member=member, role="remove")
        self.assertIsNone(reminders.next_wake(self.path))
        # A previous clock left an overdue check behind. Revalidate it before delivery.
        state_file = Path(self.path, ".board.json")
        state = json.loads(state_file.read_text())
        state["coordinators"][0]["check_at"] = self.now.return_value
        state_file.write_text(json.dumps(state))
        self.assertIsNone(self.tick(reminders.LEAD_INTERVAL * 3))
        self.assertEqual(len(self.calls), 1)

    def test_review_scope_and_handoff_follow_the_current_lead(self):
        self.action("team", project=self.project, wip=1)
        other = self.action("create", kind="lane", parent=self.project, title="Other")["id"]
        self.enroll("block:review", "reviewer")
        ux = self.enroll("block:ux", "ux", lane=other)
        task = self.action("create", kind="task", parent=self.lane, title="Build", status="todo")["id"]
        self.action("claim", project=self.project)
        version = self.submit(task)
        review = self.action("review", "block:review", id=task, version=version, description="Checked")
        self.action("ack", cursor=review["version"])
        self.assertIsNone(reminders.next_wake(self.path), "No UX review in this lane")
        self.action("assign", project=self.project, member=ux, role="ux", lane=self.lane)
        self.assertIsNotNone(reminders.next_wake(self.path))
        review = self.action("review", "block:ux", id=task, version=version, description="Checked")
        self.action("ack", cursor=review["version"])
        self.assertIsNone(reminders.next_wake(self.path))
        self.action("recover", self.replacement, project=self.project,
                    version=self.action("get", id=self.project)["version"], description="New lead")
        self.assertIsNone(self.tick())
        self.assertIsNone(self.tick())
        self.assertEqual([block for block, _ in self.calls], [self.replacement])

    def test_unseen_final_review_gets_one_handoff_per_submission(self):
        self.action("team", project=self.project, wip=1)
        self.enroll(PEER, "reviewer")
        task = self.action("create", kind="task", parent=self.lane, title="Build", status="todo")["id"]
        self.action("claim", project=self.project)
        for attempt in (1, 2):
            version = self.submit(task, attempt)
            self.assertIsNotNone(reminders.next_wake(self.path))
            review = self.action("review", PEER, id=task, version=version, description="Checked")
            self.assertIsNone(self.tick())
            self.assertEqual(len(self.calls), attempt)
            inbox = self.action("inbox", project=self.project, limit=100)
            self.assertIn(review["version"], [event["id"] for event in inbox["items"]])
            self.action("create", kind="comment", parent=task, description="Still waiting")
            self.assertIsNone(self.tick())
            self.assertEqual(len(self.calls), attempt)
            if attempt == 1:
                self.action("update", id=task, status="in progress")


class CoordinationTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.tmp = os.path.realpath(directory.name)

    def test_records_without_names_or_parents(self):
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

        with patch.object(timeouts, "timed", return_value=False), \
                patch.object(reminders.time, "time", return_value=1000) as now:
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

    def test_detached_clock_holds_its_lock(self):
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
            fd = os.open(path + reminders.LOCK, os.O_RDWR | os.O_CREAT, 0o600)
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
        self.assertTrue(held(), "the detached clock holds its lock")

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
