"""Time limits: when the board warns the owner and the lead, returns a task, and what it leaves alone."""
import contextlib
import fcntl
import io
import json
import os
from pathlib import Path
import re
import socketserver
import subprocess
import sys
from tempfile import TemporaryDirectory
import threading
import time
import unittest
from unittest.mock import patch

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))
from rexbackend import tasks  # noqa: E402
from rexbackend.tasks import engine, files, human, local_request, reminders, remote, system, timeouts  # noqa: E402
from rexbackend.tasks.values import Failure  # noqa: E402

LEAD, OWNER, OTHER, REVIEWER, USER = ("block:12345678-1234-1234-1234-00000000000%d" % i for i in range(1, 6))
NAMES = {LEAD: "the-lead", OWNER: "the-owner", OTHER: "the-other", REVIEWER: "the-reviewer", USER: "the-user"}
START = 1_800_000_000
HOUR, GRACE = 3600, timeouts.GRACE


class Rig(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = os.path.realpath(directory.name) + "/.tasks"
        self.now = START
        for name, value in (("time", lambda: self.now), ("time_ns", lambda: self.now * 10 ** 9)):
            clock = patch.object(time, name, value)
            clock.start()
            self.addCleanup(clock.stop)
        self.sent, self.answer = [], True
        self.project = self.act("create", kind="project", title="Delivery")["id"]
        self.lane = self.act("create", kind="lane", parent=self.project, title="Main")["id"]

    def act(self, op, who=LEAD, viewer=False, **args):
        def run(db):
            t = engine.new(db, who, NAMES[who], NAMES[who])
            t.viewer = viewer
            return t.run(dict(op=op, **args))
        return files.transaction(self.path, engine.is_write(op), run)

    def task(self, who=OWNER, state="in progress", **args):
        return self.act("create", who, kind="task", parent=self.lane, title="Build", status=state, **args)["id"]

    def get(self, item):
        return self.act("get", id=item)

    def at(self, seconds, answer=True):
        """Move to this many seconds after the start, let the clock run and give the messages it sent."""
        self.now, before = START + seconds, len(self.sent)

        def deliver(block, message, payload=None):
            if payload or "Lead check-in" in message:
                return True
            self.sent.append((block, message))
            return answer(block) if callable(answer) else answer
        while reminders.tick(self.path, deliver) == 0:
            pass
        return self.sent[before:]

    def who(self, seconds, **args):
        return [block for block, _ in self.at(seconds, **args)]

    def state(self):
        return json.loads(Path(self.path, ".board.json").read_text())

    def edit_state(self, change):
        state = self.state()
        change(state)
        Path(self.path, ".board.json").write_text(json.dumps(state))

    def actions(self, item):
        return [e["action"] for e in reversed(self.act("history", id=item, limit=100)["items"])]


class LaneLeadTests(Rig):
    def lead_of_lane(self, pane=REVIEWER):
        from rexbackend.mesh import hostname
        self.act("give", id=self.lane, assignee={"assignee": "dev@hub", "assignee_endpoint": "rex:" + pane,
                                                  "assignee_id": "id-dev", "assignee_host": hostname()})

    def test_the_lane_lead_gets_the_second_alert_and_the_project_lead_hears_of_blocks(self):
        self.act("coordinate", id=self.project)
        self.lead_of_lane()
        for state, heard in (("in progress", REVIEWER), ("in review", REVIEWER), ("blocked", LEAD)):
            with self.subTest(state):
                self.now = START
                task = self.task()
                if state != "in progress":
                    self.act("update", OWNER, id=task, status=state)
                self.assertNotIn("timeout_lead_next", self.get(task))
                [(block, _)] = self.at(HOUR)
                self.assertEqual(block, OWNER)
                self.assertTrue(self.get(task)["timeout_lead_next"])
                [(block, text)] = self.at(HOUR + GRACE)
                self.assertEqual(block, heard)
                self.assertIn("the-owner holds it", text)
                last = dict(self.at(HOUR + 2 * GRACE))
                self.assertEqual(set(last), {OWNER, heard})

    def test_a_lane_lead_outside_rex_leaves_the_project_lead_to_hear(self):
        self.act("coordinate", id=self.project)
        self.act("give", id=self.lane, assignee={"assignee": "editor@hub", "assignee_endpoint": "openclaw:editor",
                                                  "assignee_id": "id-editor", "assignee_host": "hub"})
        self.task()
        self.at(HOUR)
        self.assertEqual(self.who(HOUR + GRACE), [LEAD])


class StepTests(Rig):
    def test_a_message_sent_within_a_second_still_says_ten_minutes(self):
        self.act("coordinate", id=self.project)
        self.task()
        self.assertIn("In 10m the lead is told", self.at(HOUR + 0.4)[0][1])
        self.assertIn("In 10m the board reopens it", self.at(HOUR + GRACE + 1.4)[0][1])
        self.assertEqual([timeouts.left(START + 600, START + spent) for spent in (0, 29, 60, 61, 599, 700)],
                         ["10m", "10m", "9m", "9m", "1m", "1m"])

    def test_the_task_says_whether_the_next_alert_goes_to_a_separate_lead(self):
        task = self.task()
        self.at(HOUR)
        self.assertNotIn("timeout_lead_next", self.get(task))
        self.act("coordinate", id=self.project)
        self.assertTrue(self.get(task)["timeout_lead_next"])
        [row] = [r for r in self.act("screen", tab="tree")["items"] if r["id"] == task]
        self.assertTrue(row["timeout_lead_next"])
        self.at(HOUR + GRACE)
        self.assertEqual(self.get(task)["timeout_stage"], "lead")
        self.assertNotIn("timeout_lead_next", self.get(task))
        self.act("coordinate", OWNER, id=self.project, version=self.get(self.project)["version"])
        mine = self.task()
        self.at(3 * HOUR)
        self.assertEqual(self.get(mine)["timeout_stage"], "owner")
        self.assertNotIn("timeout_lead_next", self.get(mine))

    def test_owner_then_lead_then_todo_in_each_timed_status(self):
        self.act("coordinate", id=self.project)
        for state in ("in progress", "in review", "blocked"):
            with self.subTest(state):
                self.now = START
                task = self.task()
                if state != "in progress":
                    self.act("update", OWNER, id=task, status=state)
                self.assertEqual(self.who(HOUR - 1), [])
                [(block, text)] = self.at(HOUR)
                self.assertEqual(block, OWNER)
                self.assertIn("Task #%d “Build” has been %s for 1h. The limit is 1h." % (task, state), text)
                self.assertIn("In 10m the lead is told", text)
                item = self.get(task)
                self.assertEqual((item["timeout_stage"], item["timeout_due"], item["limit_minutes"]),
                                 ("owner", START + HOUR + GRACE, 60))
                self.assertEqual(self.who(HOUR + GRACE - 1), [])
                [(block, text)] = self.at(HOUR + GRACE)
                self.assertEqual(block, LEAD)
                self.assertIn("the-owner holds it and was told, without a change", text)
                self.assertEqual(self.get(task)["timeout_stage"], "lead")
                self.assertEqual(self.who(HOUR + 2 * GRACE - 1), [])
                last = dict(self.at(HOUR + 2 * GRACE))
                self.assertEqual(set(last), {OWNER, LEAD})
                self.assertIn("reopened it as todo. Your claim has expired", last[OWNER])
                self.assertIn("reopened it as todo. The claim of the-owner has expired", last[LEAD])
                item = self.get(task)
                self.assertEqual((item["status"], item["effective_status"], item["owner_block"], item["owner_program"]),
                                 ("todo", "todo", "", ""))
                self.assertFalse({"timeout_stage", "timeout_due", "limit_minutes", "status_since"} & set(item))
                self.assertEqual(self.who(HOUR + 9 * GRACE), [])
                self.act("cancel", id=task)

    def test_comments_and_edits_do_not_buy_time_but_a_new_status_does(self):
        self.act("coordinate", id=self.project)
        task = self.task()
        self.now = START + 1800
        self.act("create", OWNER, kind="comment", parent=task, description="Halfway")
        self.act("update", OWNER, id=task, title="Build", description="More")
        self.act("update", OWNER, id=task, status="in progress")
        self.assertEqual(self.who(HOUR), [OWNER])
        self.act("create", OWNER, kind="comment", parent=task, description="Nearly")
        self.act("update", OWNER, id=task, status="blocked")
        self.assertNotIn("timeout_stage", self.get(task))
        self.act("update", OWNER, id=task, status="in progress")
        self.assertEqual(self.who(HOUR + 5 * GRACE), [], "A new entry has a full hour")
        self.assertEqual(self.who(2 * HOUR), [OWNER])

    def test_every_grace_lasts_after_an_outage(self):
        self.act("coordinate", id=self.project)
        task, late = self.task(), 40 * HOUR
        self.assertEqual(self.who(late), [OWNER])
        self.assertEqual(self.who(late + GRACE - 1), [])
        self.assertEqual(self.who(2 * late), [LEAD])
        self.assertEqual(self.who(2 * late + GRACE - 1), [])
        self.assertEqual(self.get(task)["status"], "in progress")
        self.assertEqual(set(self.who(3 * late)), {OWNER, LEAD})
        self.assertEqual(self.get(task)["status"], "todo")

    def test_never_times_holds_decisions_prerequisites_integration_or_open_work(self):
        self.act("coordinate", id=self.project)
        held, asked, waiting = self.task(), self.task(), self.task()
        self.act("block", USER, viewer=True, id=held, version=self.get(held)["version"])
        self.act("request_decision", id=asked, version=self.get(asked)["version"],
                 questions=[{"type": "text", "prompt": "Which?"}])
        self.act("depend", id=waiting, requires=self.task(state="backlog"))
        others = [self.task(state=state) for state in ("integrating", "todo", "backlog")]
        self.assertEqual(self.who(100 * HOUR), [])
        for item in (held, asked, waiting, *others):
            self.assertFalse({"timeout_due", "limit_minutes", "status_since"} & set(self.get(item)), item)
        self.assertEqual(self.state()["timeouts"], [])

    def test_a_met_prerequisite_starts_a_new_hour(self):
        self.act("coordinate", id=self.project)
        task, needed = self.task(), self.task(state="backlog")
        self.assertEqual(self.who(HOUR), [OWNER])
        self.act("depend", id=task, requires=needed)
        self.assertEqual(self.who(3 * HOUR), [])
        self.act("update", id=needed, status="done")
        self.assertEqual(self.who(4 * HOUR - 1), [])
        self.assertEqual(self.who(4 * HOUR), [OWNER])

    def test_missing_owner_or_lead(self):
        task = self.task()
        self.assertEqual(self.who(HOUR), [OWNER])
        self.assertIn("you get a last notice", self.sent[-1][1])
        self.assertEqual(self.who(HOUR + GRACE), [OWNER], "Nobody leads, so the owner hears both")
        self.assertEqual(self.who(HOUR + 2 * GRACE), [OWNER])
        self.assertEqual(self.get(task)["status"], "todo")
        self.act("cancel", id=task)
        self.now, self.sent = START, []
        task = self.task(state="blocked")
        self.assertEqual(self.who(9 * HOUR), [], "Nobody to tell, so nothing happens")
        self.assertNotIn("limit_minutes", self.get(task))
        self.act("coordinate", id=self.project)
        self.assertEqual(self.who(9 * HOUR), [LEAD])
        self.assertIn("It has no owner", self.sent[-1][1])
        self.assertEqual(self.who(9 * HOUR + GRACE), [LEAD])
        self.assertEqual(self.who(9 * HOUR + 2 * GRACE), [LEAD])
        self.assertIn("It had no owner", self.sent[-1][1])

    def test_a_lead_with_a_claim_gets_each_message_once(self):
        self.act("coordinate", id=self.project)
        self.task(LEAD)
        for step in range(3):
            self.assertEqual(self.who(HOUR + step * GRACE), [LEAD])

    def test_a_new_lead_gets_a_full_grace_and_a_new_owner_a_full_course(self):
        self.act("coordinate", id=self.project)
        task = self.task()
        self.at(HOUR)
        self.assertEqual(self.who(HOUR + GRACE), [LEAD])
        self.now += GRACE - 1
        self.act("coordinate", OTHER, id=self.project, version=self.get(self.project)["version"])
        self.assertEqual(reminders.next_wake(self.path), 0, "The new lead hears at once")
        changed = HOUR + 2 * GRACE - 1
        self.assertEqual(self.who(changed), [OTHER])
        self.assertEqual(self.who(changed + GRACE - 1), [])
        self.assertEqual(self.get(task)["status"], "in progress")
        record = Path(self.path, str(self.project), str(self.lane), str(task), "task.json")
        record.write_text(json.dumps(dict(json.loads(record.read_text()), owner_block=REVIEWER)))
        self.assertEqual(self.who(changed + GRACE), [REVIEWER], "Nobody warned this owner yet")
        self.assertEqual(self.who(changed + 2 * GRACE), [OTHER])

    def test_the_last_return_asks_the_user_and_keeps_the_claim(self):
        self.act("coordinate", id=self.project)
        task = self.task(ttl=1)
        for step in range(2):
            [(_, text)] = self.at(HOUR + step * GRACE)
            self.assertIn("the task needs a decision by the user", text)
            self.assertNotIn("reopen", text)
        last = dict(self.at(HOUR + 2 * GRACE))
        self.assertTrue(all("was not reopened" in text for text in last.values()), last)
        item = self.get(task)
        self.assertEqual((item["status"], item["ttl"], item["owner_block"]), ("needs decision", 0, OWNER))
        self.assertRegex(item["decision_request"],
                         r"^Time limit passed while in progress, which used the last return \(\d\)\. How should the lead proceed\?$")
        self.assertEqual(self.who(99 * HOUR), [])

    def test_a_reset_frees_the_slot_and_files_and_keeps_the_evidence(self):
        self.act("team", project=self.project, wip=1)
        for who, role in ((OWNER, "builder"), (REVIEWER, "reviewer")):
            self.act("assign", project=self.project, member=self.act("join", who, project=self.project)["member"], role=role)
        first = self.act("create", kind="task", parent=self.lane, title="One")["id"]
        self.act("scope", id=first, repo="repo", path="src")
        self.act("update", id=first, status="todo")
        self.assertEqual(self.act("claim", OWNER, project=self.project)["task"]["limit_minutes"], 60)
        self.act("attach", OWNER, id=first, location="commit:1")
        self.now += HOUR
        version = self.act("update", OWNER, id=first, status="in review")["version"]
        self.act("review", REVIEWER, id=first, version=version, description="Checked")
        self.at(2 * HOUR)
        self.at(2 * HOUR + GRACE)
        item = self.get(first)
        self.assertEqual((item["version"], item["agent"], item["block_id"]), (version, "the-owner", OWNER))
        brief = self.act("brief", project=self.project)
        self.assertEqual(brief["team"]["active"][0]["missing_reviews"], [], "A notice leaves the review valid")
        self.assertEqual(brief["items"][0]["time_limits"]["review_minutes"], 60)
        self.at(2 * HOUR + 2 * GRACE)
        self.assertEqual(self.act("brief", project=self.project)["team"]["used"], 0)
        self.assertEqual(self.act("artifacts", id=first)["items"][0]["location"], "commit:1")
        self.assertEqual(self.get(first)["ttl"], 2)
        self.assertEqual(self.act("claim", OWNER, project=self.project)["task"]["id"], first)

    def test_a_reviewed_version_can_be_integrated_after_a_warning(self):
        self.act("team", project=self.project, wip=1)
        self.act("assign", project=self.project, role="reviewer",
                 member=self.act("join", REVIEWER, project=self.project)["member"])
        task = self.task(LEAD, state="todo")
        self.act("claim", project=self.project)
        self.act("attach", id=task, location="commit:1")
        version = self.act("update", id=task, status="in review")["version"]
        self.act("review", REVIEWER, id=task, version=version, description="Checked")
        self.assertIn(LEAD, self.who(HOUR))
        item = self.act("update", id=task, status="integrating", version=version)
        self.assertEqual(self.act("update", id=task, status="done", version=item["version"])["status"], "done")


    def test_fractions_of_a_second_never_shorten_a_step(self):
        self.act("coordinate", id=self.project)
        with patch.object(system, "utc_stamp", return_value="2027-01-15T08:00:00.941Z"):
            self.task()
        self.now = START + 0.941
        self.assertEqual(self.who(HOUR + 0.941), [])
        self.assertEqual(self.who(HOUR + 1.2), [OWNER])
        self.assertEqual(self.who(HOUR + GRACE + 1.1), [])
        self.assertEqual(self.who(HOUR + GRACE + 2), [LEAD])

    def test_commands_for_another_computer_name_this_one(self):
        away = OWNER + "@hub"
        NAMES[away] = "the-owner"
        self.addCleanup(NAMES.pop, away)
        self.act("coordinate", id=self.project)
        task = self.task(away)
        home = remote.hostname()
        [(_, text)] = self.at(HOUR)
        self.assertIn("project move %d@%s todo" % (task, home), text)
        self.assertIn("Task #%d@%s" % (task, home), text)
        with patch.object(remote, "ask", return_value={"status": "received"}) as ask:
            self.assertTrue(remote.notify(away, text))
            self.assertNotIn("Add @", ask.call_args.kwargs["message"])
            remote.notify(away, "Read task #12")
            self.assertIn("Add @" + home, ask.call_args.kwargs["message"])
        [(_, text)] = self.at(HOUR + GRACE)
        self.assertIn("project move %d todo" % task, text)


class LimitTests(Rig):
    def minutes(self, item, **values):
        return self.act("update", id=item, **{key + "_minutes": value for key, value in values.items()})

    def test_a_lane_inherits_from_the_project_and_zero_goes_back(self):
        standard = {"blocked_minutes": 60, "progress_minutes": 60, "review_minutes": 60}
        self.assertEqual(self.get(self.project)["time_limits"], standard)
        self.assertNotIn("progress_minutes", self.get(self.project))
        item = self.minutes(self.project, progress=90, blocked=5)
        self.assertEqual((item["progress_minutes"], item["time_limits"]),
                         (90, dict(standard, progress_minutes=90, blocked_minutes=5)))
        lane = self.minutes(self.lane, progress=20)
        self.assertEqual(lane["time_limits"], dict(standard, progress_minutes=20, blocked_minutes=5))
        self.assertNotIn("blocked_minutes", lane)
        lane = self.minutes(self.lane, progress=0)
        self.assertNotIn("progress_minutes", lane)
        self.assertEqual(lane["time_limits"]["progress_minutes"], 90)
        self.assertEqual(self.minutes(self.project, progress=0, blocked=0)["time_limits"], standard)
        new = self.act("create", kind="lane", parent=self.project, title="New", review_minutes=7, blocked_minutes=0)
        self.assertEqual((new["review_minutes"], new["time_limits"]), (7, dict(standard, review_minutes=7)))
        self.assertNotIn("blocked_minutes", new)
        self.assertEqual(self.act("event", id=lane["version"])["changes"]["progress_minutes"], {"before": 20, "after": None})

    def test_refuses_other_values_and_items(self):
        task, revision = self.task(), self.act("revision")["revision"]
        for value in (-1, True, False, 1.5, "60", timeouts.MOST + 1):
            for item in (self.project, self.lane):
                with self.assertRaisesRegex(Failure, "must be 1 through 525600"):
                    self.minutes(item, review=value)
        note = self.act("create", kind="comment", parent=task, description="Note")
        for item in (task, note["id"]):
            with self.assertRaisesRegex(Failure, "projects and lanes"):
                self.minutes(item, review=5)
        self.assertEqual(self.act("revision")["revision"], revision + 1)

    def test_a_changed_limit_counts_at_every_stage(self):
        self.act("coordinate", id=self.project)
        task = self.task()
        self.minutes(self.lane, progress=10)
        self.assertEqual(reminders.next_wake(self.path), 300)
        self.assertEqual(self.who(600), [OWNER])
        self.minutes(self.lane, progress=11)
        self.assertNotIn("timeout_stage", self.get(task), "Not over the new limit yet")
        self.assertEqual(self.who(660), [OWNER])
        self.minutes(self.lane, progress=5)
        self.assertEqual(self.get(task)["timeout_stage"], "owner", "Still over, so the course goes on")
        self.assertEqual(self.who(660 + GRACE), [LEAD])
        self.minutes(self.project, progress=600)
        self.minutes(self.lane, progress=0)
        self.assertEqual(self.who(600 * 60 - 1), [])
        self.assertEqual(self.get(task)["status"], "in progress")
        self.assertEqual(self.who(600 * 60), [OWNER])

    def test_only_the_lead_and_the_interactive_board_change_a_teams_limits(self):
        self.act("team", project=self.project, wip=1)
        member = self.act("join", OWNER, project=self.project)["member"]
        self.act("assign", project=self.project, member=member, role="builder")
        lane = self.get(self.lane)
        for op in ("update", "set_limits"):
            with self.assertRaisesRegex(Failure, "Only the team lead|interactive board"):
                self.act(op, OWNER, id=lane["id"], version=lane["version"], progress_minutes=9000)
        item = self.act("set_limits", USER, viewer=True, id=lane["id"], version=lane["version"], progress_minutes=90)
        self.assertEqual((item["progress_minutes"], item["time_limits"]["progress_minutes"]), (90, 90))
        with self.assertRaisesRegex(Failure, "Version changed"):
            self.act("set_limits", USER, viewer=True, id=lane["id"], version=lane["version"], progress_minutes=5)
        for bad in ({"id": lane["id"], "progress_minutes": 5}, {"id": lane["id"], "version": item["version"]},
                    {"id": self.task(LEAD, state="todo"), "version": 1, "progress_minutes": 5},
                    {"id": lane["id"], "version": item["version"], "progress_minutes": 5, "title": "No"}):
            with self.assertRaises(Failure, msg=bad):
                self.act("set_limits", USER, viewer=True, **bad)

    def test_only_a_viewer_request_is_trusted(self):
        for viewer in (True, False):
            request = {"op": "set_limits", "id": 1, "version": 1, "progress_minutes": 5, "_viewer_action": True}
            with patch.object(tasks, "read_object", return_value=request), \
                    patch.object(tasks, "answer", side_effect=lambda board, block, agent, req, *rest: req):
                asked = tasks.request([USER, "User"] + ["--viewer"] * viewer)
            self.assertEqual("_viewer_action" in asked, viewer)

    def test_file_edits_are_checked_and_recorded(self):
        self.act("coordinate", id=self.project)
        self.task()
        record = Path(self.path, str(self.project), "project.json")
        fields = json.loads(record.read_text())
        record.write_text(json.dumps(dict(fields, progress_minutes=30)))
        self.assertEqual(self.who(1800), [OWNER])
        self.assertEqual(self.act("event", id=self.get(self.project)["version"])["changes"]["progress_minutes"],
                         {"before": None, "after": 30})
        record.write_text(json.dumps(dict(fields, progress_minutes="soon")))
        with self.assertRaisesRegex(Failure, "progress_minutes must be"):
            self.get(self.project)

    def test_every_view_of_the_board_has_the_fields(self):
        self.act("coordinate", id=self.project)
        task = self.task()
        self.at(HOUR)
        views = {"tree": self.act("screen", tab="tree")["items"], "work": self.act("screen", id=self.lane, tab="work")["items"],
                 "details": [self.act("screen", id=task, tab="details")["item"]], "get": [self.get(task)],
                 "show": [self.act("show", id=task)["item"]], "list": self.act("show", id=self.lane)["pages"]["tasks"]["items"]}
        for name, rows in views.items():
            row = next(r for r in rows if r["id"] == task)
            self.assertEqual({key: row.get(key) for key in ("status_since", "limit_minutes", "timeout_stage", "timeout_due")},
                             {"status_since": "2027-01-15T08:00:00.000Z", "limit_minutes": 60, "timeout_stage": "owner",
                              "timeout_due": START + HOUR + GRACE}, name)
        for rows in (views["tree"], self.act("screen", id=self.project, tab="work")["items"],
                     [self.act("screen", id=self.lane, tab="details")["item"]]):
            self.assertTrue(all("time_limits" in r for r in rows if r["kind"] != "task"))
        self.assertNotIn("limit_minutes", files.transaction(self.path, False, lambda db: db.items[task]))


class DeliveryTests(Rig):
    def setUp(self):
        super().setUp()
        self.act("coordinate", id=self.project)

    def test_known_failures_are_tried_again_and_a_lost_reply_is_not(self):
        for answer in ("held", False):
            self.now = START
            task = self.task()
            self.assertEqual(self.who(HOUR, answer=answer), [OWNER])
            self.assertEqual(reminders.next_wake(self.path), timeouts.RETRY)
            self.assertEqual(self.who(HOUR + 30), [OWNER])
            self.assertEqual(self.who(HOUR + 60), [])
            self.act("cancel", id=task)

        def lost(block):
            raise RuntimeError("Unknown outcome")
        for answer in (lost, None):
            self.now = START
            task = self.task()
            self.assertEqual(self.who(HOUR, answer=answer), [OWNER])
            self.assertTrue(self.get(task)["timeout_missed"])
            self.assertEqual(self.who(HOUR + 60), [])
            self.act("cancel", id=task)

    def test_the_lead_learns_that_the_owner_was_not_reached(self):
        task = self.task()
        for step in range(20):
            self.assertEqual(self.who(HOUR + 30 * step, answer=False), [OWNER])
        [(block, text)] = self.at(HOUR + GRACE)
        self.assertEqual(block, LEAD)
        self.assertIn("may not have seen the first notice", text)
        self.assertNotIn("timeout_missed", self.get(task))
        self.assertIn("time limit notice missed", self.actions(task))
        rows = self.act("screen", tab="timeline", id=task)["items"]
        self.assertEqual([r["summary"] for r in rows][:3],
                         ["Time limit escalated", "Time limit notice not delivered", "Time limit passed"])
        self.assertIn("notice to the-owner not delivered", rows[0]["detail"])

    def test_a_warning_held_by_a_draft_is_dropped_once_the_task_moved_on(self):
        task = self.task()
        self.at(HOUR, answer="held")
        self.act("update", OWNER, id=task, status="in review")
        self.assertEqual(self.who(HOUR + 30), [])
        self.assertNotIn("time limit notice missed", self.actions(task))

    def test_an_acknowledged_warning_is_not_sent_again(self):
        self.task()
        self.at(HOUR, answer="held")
        event = self.act("inbox", OWNER)["items"][-1]
        self.assertEqual(event["action"], "time limit warning")
        self.act("ack", OWNER, cursor=event["id"])
        self.assertEqual(self.who(HOUR + 30), [])

    def test_reset_notices_survive_the_end_of_the_task(self):
        task = self.task()
        self.at(HOUR)
        self.at(HOUR + GRACE)
        self.at(HOUR + 2 * GRACE, answer=False)
        self.act("update", id=task, status="done")
        self.assertEqual(set(self.who(HOUR + 2 * GRACE + 30)), {OWNER, LEAD})
        inbox = self.act("inbox", OWNER)["items"]
        self.assertEqual([e["action"] for e in inbox], ["time limit warning", "time limit reset"])

    ORDERS = ("Stop w", "files are free", "claim it again", "before someone else", "stay reserved", "now needs")

    def late(self, task, change):
        """The messages of a reset, first held and then sent again after a change."""
        self.at(HOUR)
        self.at(HOUR + GRACE)
        first = dict(self.at(HOUR + 2 * GRACE, answer="held"))
        change()
        return first, dict(self.at(HOUR + 2 * GRACE + timeouts.RETRY))

    def test_a_late_reset_message_names_who_lost_the_claim_and_gives_no_old_orders(self):
        for state, before, holder in (
                ("in progress", {}, "the-owner"),
                ("in progress", {"owner_pane_name": ""}, "old-agent"),
                ("in progress", {"owner_pane_name": "", "owner_agent": ""}, "its former owner"),
                ("blocked", {"owner_block": "", "owner_pane_name": ""}, "old-agent"),
                ("blocked", {"owner_block": "", "owner_pane_name": "", "owner_agent": ""}, None)):
            for claimer in (OTHER, OWNER):
                with self.subTest(state=state, before=before, claimer=claimer):
                    self.now = START
                    task = self.task()

                    def prepare(db):
                        db.items[task].update({"owner_agent": "old-agent", **before})
                        engine.new(db, LEAD, "the-lead", "the-lead").log(db.items[task], "prepared", {})
                    files.transaction(self.path, True, prepare)
                    if state == "blocked":
                        self.act("update", id=task, status="blocked")
                    owner = self.get(task)["owner_block"]
                    first, again = self.late(task, lambda: self.assertTrue(
                        self.act("claim", claimer, project=self.project)["claimed"]))
                    self.assertEqual(self.get(task)["owner_block"], claimer)
                    self.assertEqual((set(first), set(again)), ({LEAD, owner} - {""},) * 2)
                    self.assertIn("The claim of %s has expired" % holder if holder else "It had no owner.", first[LEAD])
                    self.assertIn("The claim of %s expired then" % holder if holder else "It had no owner then", again[LEAD])
                    self.assertNotIn("the-other", again[LEAD])
                    if owner:
                        self.assertIn("Your claim expired then", again[owner])
                    for text in again.values():
                        self.assertIn("It has changed since", text)
                        self.assertIn("Check its current state with project show %d." % task, text)
                        self.assertFalse([words for words in self.ORDERS if words in text], text)
                    self.act("cancel", id=task)

    def test_a_late_reset_message_keeps_its_advice_while_it_applies(self):
        for ttl, advice in ((3, "To go on, claim it again"), (1, "Stop work on it until then")):
            self.now = START
            task = self.task(ttl=ttl)
            first, again = self.late(task, lambda: self.act("create", kind="comment", parent=task, description="Note"))
            self.assertEqual(again, first, "A comment changes neither the status nor the owner")
            self.assertIn(advice, again[OWNER])
            self.act("cancel", id=task)

    def test_a_late_message_after_the_decision_does_not_ask_for_a_stop(self):
        task = self.task(ttl=1)

        def decide():
            item = self.get(task)
            self.act("decide", USER, viewer=True, id=task, version=item["version"],
                     recipient_version=item["recipient_version"], description="Go on")
        first, again = self.late(task, decide)
        self.assertIn("Stop work on it until then", first[OWNER])
        self.assertNotEqual(self.get(task)["status"], "needs decision")
        self.assertEqual(set(again), {OWNER, LEAD})
        for text in again.values():
            self.assertIn("It needed a decision by the user, and it has changed since", text)
            self.assertIn("Check its current state with project show %d." % task, text)
            self.assertFalse([words for words in self.ORDERS if words in text], text)

    def test_every_message_has_its_own_key_and_a_retry_keeps_it(self):
        self.task()
        keys = []
        with patch.object(remote, "notify", side_effect=lambda block, text, key: "timeout" not in repr(key) or (
                keys.append(repr(key)) or len(keys) != 1)):
            for seconds in (HOUR, HOUR + 30, HOUR + GRACE, HOUR + 2 * GRACE):
                self.now = START + seconds
                while reminders.tick(self.path) == 0:
                    pass
        self.assertEqual(keys[0], keys[1])
        self.assertEqual((len(keys), len(set(keys))), (5, 4))

    def test_deleting_the_project_drops_timers_and_messages(self):
        self.task()
        self.at(HOUR, answer="held")
        self.act("delete", id=self.project)
        self.assertEqual((self.state()["timeouts"], self.state()["timeout_notices"]), ([], []))
        self.assertEqual(self.who(9 * HOUR), [])

    def test_many_overdue_tasks_each_get_every_step(self):
        items = [self.task() for _ in range(12)]
        self.assertEqual(self.who(5 * HOUR), [OWNER] * 12)
        self.assertEqual(self.who(5 * HOUR + GRACE), [LEAD] * 12)
        self.at(5 * HOUR + 2 * GRACE)
        self.assertEqual({self.get(item)["status"] for item in items}, {"todo"})

    def test_a_rule_that_refuses_one_reset_does_not_stop_the_others(self):
        first, second = self.task(), self.task()
        self.at(HOUR)
        self.at(HOUR + GRACE)
        real = engine.Tracker.update

        def update(t, item, args, *rest):
            if item["id"] == first:
                raise Failure("Refused")
            return real(t, item, args, *rest)
        with patch.object(engine.Tracker, "update", update):
            self.at(HOUR + 2 * GRACE)
        self.assertEqual((self.get(first)["status"], self.get(second)["status"]), ("in progress", "todo"))
        self.at(HOUR + 3 * GRACE)
        self.assertEqual(self.get(first)["status"], "todo")

class ClockTests(Rig):
    def setUp(self):
        super().setUp()
        self.act("coordinate", id=self.project)

    def request(self, **request):
        with patch("rexbackend.tasks.repository.board", return_value=self.path):
            return local_request(OWNER, "Owner", request, "the-owner")

    def test_a_board_from_before_time_limits_is_timed_by_a_read_or_a_resume(self):
        task = self.task()
        self.edit_state(lambda state: (state.pop("timeouts"), state.pop("timeout_notices", None)))
        self.now += 5 * HOUR
        for start in (lambda: self.request(op="get", id=task), lambda: self.request(op="screen", tab="tree"),
                      lambda: self.request(op="revision", since=0, timeout=0),
                      lambda: reminders.ensure_clock(self.path, False)):
            with patch.object(system, "detach") as detach:
                start()
                self.assertTrue(detach.called)
        self.assertEqual(self.who(5 * HOUR), [OWNER], "Only the first step")
        self.edit_state(lambda state: state.update(timeouts=[]))
        with patch.object(system, "detach") as detach:
            self.request(op="get", id=task)
            detach.assert_called_once()

    def test_an_empty_or_idle_board_needs_no_clock(self):
        with patch.object(system, "detach") as detach:
            self.request(op="screen", tab="tree")
            self.request(op="list", kind="task")
            detach.assert_not_called()

    def test_a_status_without_audit_is_timed_from_when_it_was_first_seen(self):
        task = self.task()
        history = Path(self.path, ".history/0.json")
        rows = json.loads(history.read_text())
        for event in rows:
            event["changes"].pop("effective_status", None)
        history.write_text(json.dumps(rows))
        self.edit_state(lambda state: state.pop("timeouts"))
        self.assertEqual(self.who(9 * HOUR), [])
        self.assertEqual(self.who(10 * HOUR - 1), [])
        item = self.get(task)
        self.assertEqual((reminders.timestamp(item["status_since"]), item["timeout_due"]), (START + 9 * HOUR, START + 10 * HOUR))
        self.assertEqual(self.who(10 * HOUR), [OWNER])

    def test_a_claim_or_a_shorter_limit_wakes_a_sleeping_clock(self):
        signal = Path(self.path, ".clock")
        with patch.object(system, "detach"):
            for request in (dict(op="create", kind="task", parent=self.lane, title="Now", status="in progress"),
                            dict(op="update", id=self.lane, progress_minutes=1)):
                signal.write_text("sleeping")
                self.request(**request)
                self.assertNotEqual(signal.read_text(), "sleeping")
            signal.write_text("sleeping")
            self.request(op="create", kind="comment", parent=self.lane, description="Nothing new")
            self.assertEqual(signal.read_text(), "sleeping")

    def test_a_read_only_copy_never_starts_a_clock(self):
        self.task()
        self.edit_state(lambda state: state.pop("timeouts"))
        with patch("rexbackend.tasks.repository.board", return_value=self.path), patch.object(system, "detach") as detach:
            for request in ({"op": "screen", "tab": "tree"}, {"op": "list", "kind": "task"}):
                local_request(OWNER, "Owner", request, "", clock=False)
            detach.assert_not_called()

    def test_a_failed_tick_waits_and_goes_on_and_an_update_or_a_lost_board_ends_the_clock(self):
        os.makedirs(self.path, exist_ok=True)
        signal, naps = Path(self.path, ".clock"), []
        signal.write_text("1")

        def nap(seconds):
            naps.append(self.now)
            self.now += seconds
        results = iter([RuntimeError("Could not acquire Tasks lock"), Failure("File changed"), None])

        def tick(path):
            result = next(results)
            if result:
                raise result
        with patch.object(reminders, "tick", tick), patch.object(sys, "stderr"):
            reminders.clock(self.path, sleep=nap)
        self.assertEqual(len(naps), 15, "5 s, then 10 s")

        with patch.object(reminders, "tick", side_effect=RuntimeError("Broken")) as tick, patch.object(sys, "stderr"):
            with self.assertRaises(RuntimeError):
                reminders.clock(self.path, sleep=nap)
            self.assertEqual(tick.call_count, reminders.FAILURES)

        with patch.object(reminders, "code", side_effect=[1, 1, 2]), patch.object(reminders, "tick", return_value=2) as tick:
            reminders.clock(self.path, sleep=nap)
            tick.assert_called_once()
        with patch.object(reminders, "tick", return_value=300) as tick:
            reminders.clock(self.path, sleep=lambda seconds: signal.unlink())
            tick.assert_called_once()


class ProcessTests(unittest.TestCase):
    """Real detached clocks with real time. Statuses are dated back instead of waiting."""

    def setUp(self):
        # Keep the socket path short even when the system's temporary directory is deeply nested.
        directory = TemporaryDirectory(dir="/tmp")
        self.addCleanup(directory.cleanup)
        self.root = Path(os.path.realpath(directory.name))
        self.path = str(self.root / ".tasks")
        self.env = dict(os.environ, HOME=str(self.root), MESH_HOME=str(self.root), MESH_HOST="here",
                        XDG_STATE_HOME=str(self.root / "state"), XDG_RUNTIME_DIR=str(self.root / "run"),
                        PYTHONDONTWRITEBYTECODE="1")
        # Use the real clock's local Mesh protocol. Record every attempt, including duplicate IDs.
        self.notices = []

        class Mailbox(socketserver.StreamRequestHandler):
            def handle(handler):
                self.notices.append(json.loads(handler.rfile.readline()))
                handler.wfile.write(b'{"result":{"status":"received"}}\n')

        server = socketserver.UnixStreamServer(str(self.root / "mesh.sock"), Mailbox)
        self.addCleanup(server.server_close)
        worker = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        worker.start()
        self.addCleanup(worker.join)
        self.addCleanup(server.shutdown)

        def build(db):
            lead, owner = (engine.new(db, who, NAMES[who], NAMES[who]) for who in (LEAD, OWNER))
            project = lead.run({"op": "create", "kind": "project", "title": "Old"})["id"]
            lead.run({"op": "coordinate", "id": project})
            lane = lead.run({"op": "create", "kind": "lane", "parent": project, "title": "Lane"})["id"]
            return owner.run({"op": "create", "kind": "task", "parent": lane, "title": "Task", "status": "in progress"})["id"]
        with patch.object(system, "utc_stamp", return_value="2026-01-01T00:00:00.000Z"):
            self.task = files.transaction(self.path, True, build)

    def tearDown(self):
        # Clocks end within a second once their board is gone.
        lock = self.path + reminders.LOCK
        for name in (".clock", ".board.json"):
            Path(self.path, name).unlink(missing_ok=True)
        self.until(lambda: not os.path.exists(lock) or self.free(lock))

    def until(self, check, seconds=15):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            if check():
                return True
            time.sleep(0.05)
        return False

    def free(self, path):
        with open(path, "a") as handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return True
            except BlockingIOError:
                return False

    def backend(self, *args):
        return subprocess.run([sys.executable, str(BACKEND), "tasks", *args], env=self.env, check=True,
                              capture_output=True, text=True)

    def sent(self):
        notices = self.notices.copy()
        for notice in notices:
            self.assertEqual((notice["op"], notice["host"]), ("notice", "here"))
        return [notice["block"] for notice in notices]

    def stage(self):
        return next((r.get("stage") for r in json.loads(Path(self.path, ".board.json").read_text())["timeouts"]), None)

    def test_a_limit_fires_while_an_old_clock_holds_its_lock(self):
        signal = Path(self.path, ".clock")
        signal.write_text("0 0\n")
        with open(signal) as old:
            fcntl.flock(old, fcntl.LOCK_EX)
            self.backend("--resume", self.path)
            self.assertTrue(self.until(self.sent), "The new clock runs beside it")
            self.assertEqual((self.sent(), self.stage()), ([OWNER], "owner"))
            self.assertFalse(self.free(self.path + reminders.LOCK))
        self.assertIn("Task #%d" % self.task, self.notices[0]["message"])

    def test_two_clocks_send_each_message_once_and_a_restart_goes_on(self):
        ticks = [subprocess.Popen([sys.executable, str(BACKEND), "tasks", "--tick", self.path], env=self.env,
                                  stdout=subprocess.DEVNULL) for _ in range(6)]
        self.assertEqual([p.wait(30) for p in ticks], [0] * 6)
        self.assertEqual(self.sent(), [OWNER])

        def pass_grace(db):
            db.state["timeouts"][0]["due"] = int(time.time()) - 5 * HOUR
        for expected in ([OWNER, LEAD], [OWNER, LEAD, LEAD, OWNER]):
            files.transaction(self.path, True, pass_grace)
            ticks = [subprocess.Popen([sys.executable, str(BACKEND), "tasks", "--tick", self.path], env=self.env,
                                      stdout=subprocess.DEVNULL) for _ in range(4)]
            self.assertEqual([p.wait(30) for p in ticks], [0] * 4)
            self.assertEqual(sorted(self.sent()), sorted(expected))
        status = files.transaction(self.path, False, lambda db: db.items[self.task]["status"])
        self.assertEqual(status, "todo")

    def test_an_updated_backend_replaces_the_running_clock(self):
        copy = self.root / "backend"
        subprocess.run(["cp", "-R", str(BACKEND), str(copy)], check=True)
        subprocess.run([sys.executable, str(copy), "tasks", "--resume", self.path], env=self.env, check=True)
        self.assertTrue(self.until(self.sent))
        source = copy / "rexbackend/tasks/reminders.py"
        source.write_text(source.read_text().replace(
            "def supervise(path):\n", "def supervise(path):\n    open(path + '/new-code', 'w').close()\n", 1))
        reminders_wake = Path(self.path, ".clock")
        reminders_wake.write_text("wake\n")
        self.assertTrue(self.until(Path(self.path, "new-code").exists), "The new code took over")
        self.assertEqual(self.sent(), [OWNER])


class HumanTests(unittest.TestCase):
    LANE = {"kind": "lane", "id": 2, "title": "Main", "progress_minutes": 90,
            "time_limits": {"blocked_minutes": 60, "progress_minutes": 90, "review_minutes": 60}}

    def setUp(self):
        # Plain text by default, also when the tests run in a terminal.
        plain = contextlib.redirect_stdout(io.StringIO())
        plain.__enter__()
        self.addCleanup(plain.__exit__, None, None, None)

    def test_a_terminal_gets_the_same_words_in_color(self):
        row = {"limit_minutes": 90, "status_since": "2027-01-15T08:00:00.000Z"}

        def shown():
            return [human.spent(row, START + 60 * minutes) for minutes in (50, 72, 90)] + [human.limits(self.LANE)]
        plain, (reader, writer) = shown(), os.openpty()
        self.addCleanup(os.close, reader)
        with open(writer, "w") as terminal, contextlib.redirect_stdout(terminal), \
                patch.dict(os.environ, {"TERM": "xterm"}):
            os.environ.pop("NO_COLOR", None)
            colored = shown()
        self.assertNotIn("\x1b", "".join(plain))
        self.assertEqual([re.sub(r"\x1b\[\d*m", "", text) for text in colored], plain)
        self.assertEqual([text.strip().partition("m")[0] for text in colored[:3]], ["\x1b[2", "\x1b[33", "\x1b[31"])
        self.assertIn("\x1b[94m1h 30m\x1b[0m", colored[3])

    def test_age_limit_and_stage_are_readable(self):
        row = {"kind": "task", "id": 7, "title": "Build", "effective_status": "in progress", "limit_minutes": 90,
               "status_since": "2027-01-15T08:00:00.000Z", "timeout_due": START + 6000}
        self.assertIn("50m of 1h 30m", human.spent(row, START + 3000))
        late = dict(row, timeout_stage="owner")
        self.assertIn("1h 32m of 1h 30m, next alert in 8m", human.spent(late, START + 5520))
        self.assertIn(", lead alert in 8m", human.spent(dict(late, timeout_lead_next=True), START + 5520))
        final = dict(late, timeout_stage="lead", timeout_missed=True, status="in progress", ttl=2, return_limit=3)
        self.assertIn("alert missed, reopens in 1m", human.spent(final, START + 6000))
        self.assertIn("alert missed, needs decision in 1m", human.spent(dict(final, ttl=1), START + 6000))
        self.assertEqual(human.limits(self.LANE), "time limits blocked 1h (inherited) · in progress 1h 30m · in review 1h (inherited)")
        self.assertIn("blocked 1h (default) · in progress 1h 30m", human.limits(dict(self.LANE, kind="project")))


if __name__ == "__main__":
    unittest.main()
