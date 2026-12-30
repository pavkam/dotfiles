"""Team policy across real board transactions, including independent claimants."""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))
from rexbackend.tasks import engine, files  # noqa: E402
from rexbackend.tasks.values import Failure  # noqa: E402


class TeamTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        (self.root / ".git").mkdir()
        self.path = str(self.root / ".tasks")
        self.p = self.lead("create", kind="project", title="Team")["id"]
        self.lead("team", project=self.p, wip=1)
        self.lane = self.lead("create", kind="lane", title="Code", parent=self.p)["id"]
        self.a, self.b = self.task("One"), self.task("Two")

    def api(self, who, op, **args):
        def run(db):
            # All participants present the same agent string. It confers no rights.
            return engine.new(db, "block:" + who, "lead", "agent-" + who).run(dict(op=op, **args))
        return files.transaction(self.path, engine.is_write(op), run)

    def lead(self, op, **args):
        return self.api("lead", op, **args)

    def task(self, title, lane=None):
        return self.lead("create", kind="task", parent=lane or self.lane, title=title, status="todo")["id"]

    def enroll(self, who, role, **args):
        entry = self.api(who, "join", project=self.p)
        return self.lead("assign", project=self.p, member=entry["member"], role=role, **args)

    def brief(self):
        return self.lead("brief", project=self.p)["team"]

    def viewer(self, op, task, **args):
        def write(db):
            tracker = engine.new(db, "block:viewer", "Viewer (board)", "Board", "shell")
            tracker.viewer = True
            return tracker.run(dict(op=op, id=task["id"], version=task["version"], **args))
        return files.transaction(self.path, True, write)

    def decide(self, task, text="Proceed"):
        if task.get("decision_questions"):
            return self.viewer("decide", task, recipient_version=task["recipient_version"], answers=[{"text": text}])
        return self.viewer("decide", task, recipient_version=task["recipient_version"], description=text)

    def test_project_activity_names_assigned_members(self):
        person = self.enroll("sam", "reviewer")
        self.lead("assign", project=self.p, member=person["member"], role="remove")
        events = self.lead("screen", id=self.p, tab="details")["item"]["recent_activity"]
        self.assertEqual([(e["summary"], e["detail"]) for e in events if e["action"] == "assigned member"],
                         [("Removed team member", "agent-sam"), ("Assigned reviewer", "agent-sam")])

    def test_return_budget_is_not_priority_or_a_timer(self):
        task = self.lead("claim", project=self.p)["task"]
        self.assertEqual(task["ttl"], 3)
        for invalid in (0, -1, True, "1"):
            with self.assertRaises(Failure):
                self.lead("ttl", id=self.a, ttl=invalid, version=task["version"])
        self.lead("ttl", id=self.a, ttl=2, version=task["version"])
        self.lead("prioritize", id=self.a, priority=99)
        for state in ("blocked", "blocked", "in progress"):
            self.assertEqual(self.lead("update", id=self.a, status=state)["ttl"], 2)
        self.lead("attach", id=self.a, location="commit:1")
        self.lead("update", id=self.a, status="in review")
        self.lead("update", id=self.a, status="blocked")
        task = self.lead("update", id=self.a, status="in progress")
        self.assertEqual((task["ttl"], task["priority"]), (1, 99))
        task = self.lead("ttl", id=self.a, version=task["version"], ttl=2)
        self.assertEqual(task["ttl"], 1)
        self.lead("scope", id=self.a, repo="code", path="src")
        self.lead("scope", id=self.b, repo="code", path="src/lib")
        task = self.lead("update", id=self.a, status="todo")
        self.assertEqual((task["ttl"], task["status"], task["owner_block"]), (0, "needs decision", "block:lead"))
        self.assertEqual(self.brief()["used"], 1)
        self.assertEqual(self.lead("conflicts", id=self.b)["count"], 1)
        for state in ("in progress", "todo", "backlog", "blocked"):
            with self.assertRaisesRegex(Failure, "user decision"):
                self.lead("update", id=self.a, status=state)
        with self.assertRaises(Failure):
            self.lead("ttl", id=self.a, ttl=10, version=task["version"])
        self.lead("cancel", id=self.a)
        reopened = self.lead("update", id=self.a, status="todo")
        self.assertEqual((reopened["status"], reopened["owner_block"]), ("needs decision", ""))
        self.assertEqual(self.decide(self.lead("get", id=self.a))["ttl"], 2)

    def test_only_the_escalated_question_closes(self):
        self.enroll("worker", "builder")
        self.api("worker", "claim", project=self.p)
        self.lead("attach", id=self.a, location="commit:1")

        def ask():
            return self.api("worker", "ask", id=self.a, description="Choose one")["id"]
        question = ask()
        request = dict(id=self.a, version=self.lead("get", id=self.a)["version"],
                       questions=[{"type": "text", "prompt": "Which release?"}],
                       question=question)
        with self.assertRaisesRegex(Failure, "lead"):
            self.api("worker", "request_decision", **request)
        self.lead("request_decision", **request)
        with self.assertRaisesRegex(Failure, "user"):
            self.lead("answer", id=question, description="Bypass")
        task = self.lead("screen", tab="decisions", id=self.p)["items"][0]
        self.assertEqual(task["decision_request"], "Which release?")
        for view in (task, self.lead("get", id=self.a)):
            self.assertEqual((view["project_title"], view["lane_title"]), ("Team", "Code"))
        self.assertEqual(self.lead("screen", tab="tree", folded=str(self.p))["decision_count"], 1)
        self.assertEqual(self.lead("search", tab="decisions", query="release")["count"], 1)
        other = ask()  # A later member question is for the lead, outside the user's decision.
        with self.assertRaises(Failure):
            self.decide(task, " \n")
        with self.assertRaisesRegex(Failure, "interactive"):
            self.lead("decide", id=self.a, version=task["version"], description="Bypass",
                      recipient_version=task["recipient_version"])
        done = self.decide(task, "First release\nRun checks")
        self.assertEqual((done["status"], done["owner_block"], done["owner_pane_name"], done["owner_program"]),
                         ("in progress", "block:lead", "agent-lead", ""))
        self.assertEqual(self.lead("screen", tab="decisions")["count"], 0)
        self.assertEqual([q["id"] for q in self.brief()["questions"]], [other])
        self.assertEqual(self.brief()["active"][0]["prior_artifacts"], ["commit:1"])
        with self.assertRaisesRegex(Failure, "Attach"):
            self.lead("update", id=self.a, status="in review")
        with self.assertRaisesRegex(Failure, "owner"):
            self.api("worker", "update", id=self.a, status="todo")
        with self.assertRaisesRegex(Failure, "Version"):
            self.decide(task)
        comments = self.lead("list", kind="comment", parent=self.a)["items"]
        self.assertEqual([c["description"] for c in comments if c["description"].startswith("User decision")],
                         ["User decision on #%d:\nWhich release?\nFirst release\nRun checks" % question])

    def test_cancel_drops_question_link(self):
        task = self.lead("claim", project=self.p)["task"]
        question = self.lead("ask", id=self.a, description="What?")["id"]
        self.lead("request_decision", id=self.a, version=task["version"],
                  questions=[{"type": "text", "prompt": "Please choose"}], question=question)
        self.lead("cancel", id=self.a)
        self.lead("update", id=self.a, status="todo")
        self.viewer("block", self.lead("get", id=self.a))
        task = self.lead("get", id=self.a)
        self.assertNotIn("decision_request", task)
        self.assertNotIn("decision_questions", task)
        self.decide(task)
        self.assertEqual(self.brief()["questions"][0]["id"], question)

    def test_both_entry_points_require_well_formed_questions(self):
        task = self.lead("get", id=self.a)
        version = task["version"]
        new = dict(kind="task", parent=self.lane, title="Decide", status="needs decision")
        with self.assertRaisesRegex(Failure, "questions"):
            self.lead("create", description="Plain text?", **new)
        with self.assertRaises(Failure):
            self.lead("request_decision", id=self.a, version=version, description="Plain text?")
        with self.assertRaises(Failure):
            self.lead("create", **dict(new, status="todo"), questions=[{"type": "text", "prompt": "Choose"}])
        choice = {"type": "single", "prompt": "Which?", "options": ["One", "Two"]}
        for bad in ("{", "[]", [], None, {}, ["?"], [{}], [dict(choice, type="multi")],
                    [dict(choice, type="text")], [dict(choice, type="multiple", options=[])],
                    [dict(choice, options=["Only"])], [dict(choice, extra=True)], [dict(choice, prompt=" \n ")],
                    [dict(choice, options=["A", " a "])], [dict(choice, options=["X", "Y\nZ"])],
                    [dict(choice, options=["", "X"])], [dict(choice, options=[1, 2])],
                    [dict(choice, allow_other="true")], [dict(choice, options=["Other"], allow_other=True)],
                    [choice, {"prompt": "Missing type"}]):
            with self.subTest(bad=bad):
                with self.assertRaises(Failure):
                    self.lead("create", **new, questions=bad)
                with self.assertRaises(Failure):
                    self.lead("request_decision", id=self.a, version=version, questions=bad)
        self.assertEqual(self.lead("get", id=self.a), task)
        self.assertEqual(self.lead("screen", tab="decisions")["count"], 0)

    def test_mixed_answers_are_validated_and_recorded_as_one_decision(self):
        form = [{"type": "single", "prompt": "Format?", "options": ["PNG", "PDF", "SVG"]},
                {"type": "multiple", "prompt": "Pages?", "options": ["Cover", "Notes"], "allow_other": True},
                {"type": "text", "prompt": "Where?"}]
        request = self.lead("claim", project=self.p)["task"]
        self.lead("request_decision", id=self.a, version=request["version"], questions=json.dumps(form))
        task = self.lead("get", id=self.a)
        self.assertEqual(task["decision_questions"], form)
        self.assertIn("Other (write in)", task["decision_request"])
        self.assertEqual(self.lead("search", query="SVG", tab="decisions")["count"], 1)
        recipient = task["recipient_version"]
        one, many, written = {"choices": ["SVG"]}, {"choices": ["Notes", "Cover"], "other": " Index "}, {"text": "Here\nPlease"}
        for bad in ([], [one, many], [one, many, written, written], [written, many, written],
                    [dict(choices=["PDF", "SVG"]), many, written], [dict(other="JPEG"), many, written],
                    [dict(choices=["unknown"]), many, written], [one, {}, written], [one, dict(other=" "), written],
                    [one, dict(choices=["Notes", "Notes"]), written], [one, dict(choices="Notes"), written],
                    [one, many, dict(text="  ")], [one, many, dict(text="Ok", other="extra")]):
            with self.subTest(bad=bad), self.assertRaises(Failure):
                self.viewer("decide", task, recipient_version=recipient, answers=bad)
        with self.assertRaises(Failure):
            self.viewer("decide", task, recipient_version=recipient, description="Bypass")
        with self.assertRaisesRegex(Failure, "interactive"):
            self.lead("decide", id=self.a, version=task["version"], recipient_version=recipient, answers=[one, many, written])
        with self.assertRaisesRegex(Failure, "lead changed"):
            self.viewer("decide", task, recipient_version=recipient + 1, answers=[one, many, written])
        self.assertEqual(self.lead("get", id=self.a), task)
        self.assertEqual(self.lead("list", kind="comment", parent=self.a)["count"], 0)
        done = self.viewer("decide", task, recipient_version=recipient, answers=[one, many, written])
        self.assertNotIn("decision_questions", done)
        self.assertEqual(done["owner_block"], "block:lead")
        note, = self.lead("list", kind="comment", parent=self.a)["items"]
        self.assertEqual(note["decision_answers"], [
            dict(type="single", prompt="Format?", choices=["SVG"]),
            dict(type="multiple", prompt="Pages?", choices=["Cover", "Notes"], other="Index"),
            dict(type="text", prompt="Where?", text="Here\nPlease")])
        self.assertIn("2. Pages?\nCover · Notes · Other: Index", note["description"])
        self.assertIn("3. Where?\nHere\nPlease", note["description"])
        with self.assertRaisesRegex(Failure, "Version changed"):
            self.viewer("decide", task, recipient_version=recipient, answers=[one, many, written])

    def test_other_can_stand_alone_but_is_exclusive_on_single_choice(self):
        form = [dict(type=kind, prompt="Which?", options=["Default"], allow_other=True)
                for kind in ("single", "multiple")]
        task = self.lead("create", kind="task", parent=self.lane, title="Options", status="needs decision",
                         questions=form, description="Context for both questions")
        task = self.lead("get", id=task["id"])
        other = {"other": "Something new"}
        with self.assertRaisesRegex(Failure, "exactly one"):
            self.viewer("decide", task, recipient_version=task["recipient_version"],
                        answers=[dict(other, choices=["Default"]), other])
        self.viewer("decide", task, recipient_version=task["recipient_version"], answers=[other, other])
        note, = self.lead("list", kind="comment", parent=task["id"])["items"]
        self.assertEqual([a["other"] for a in note["decision_answers"]], ["Something new"] * 2)

    def test_busy_lead_recovery_and_exclusive_queue(self):
        self.enroll("worker", "builder")
        task = self.lead("claim", project=self.p)["task"]
        self.viewer("block", self.lead("get", id=self.b))
        hold = self.lead("get", id=self.b)
        self.assertIn({"action": "await user release", "task": self.b}, self.brief()["next"])
        with self.assertRaisesRegex(Failure, "user decision"):
            self.lead("update", id=self.b, status="todo")
        self.assertTrue(self.decide(hold)["lead_only"])
        self.assertEqual(self.brief()["used"], 1)
        self.assertEqual(self.brief()["lead_queue"][0]["id"], self.b)
        self.viewer("block", self.lead("get", id=self.b))
        self.assertFalse(self.brief()["lead_queue"])
        self.decide(self.lead("get", id=self.b))
        self.viewer("block", task)
        stale = self.lead("get", id=self.a)
        self.api("fresh", "recover", project=self.p, version=self.lead("get", id=self.p)["version"],
                 description="Lead replaced")
        with self.assertRaisesRegex(Failure, "lead changed"):
            self.decide(stale)
        self.assertEqual(self.decide(self.lead("get", id=self.a))["owner_block"], "block:fresh")
        self.api("fresh", "cancel", id=self.a)
        self.assertFalse(self.api("worker", "claim", project=self.p)["claimed"])
        self.assertEqual(self.brief()["next"][0]["action"], "lead claim")
        claimed = self.api("fresh", "claim", project=self.p)["task"]
        self.assertEqual(claimed["id"], self.b)
        self.assertNotIn("lead_only", claimed)

    def test_decisions_filter_and_prerequisite(self):
        task = self.lead("create", kind="task", parent=self.lane, title="Decision", status="needs decision",
                         questions=[{"type": "text", "prompt": "Ship it?"}], ttl=1)
        self.lead("depend", id=task["id"], requires=self.a)
        self.assertEqual(self.lead("list", kind="task", status="needs decision")["count"], 1)
        row = self.lead("screen", tab="decisions")["items"][0]
        self.assertEqual(row["effective_status"], "unmet prerequisites")
        self.assertEqual(row["destination"], "lead queue")
        self.assertTrue(self.decide(row)["lead_only"])
        self.assertNotIn(row["id"], [r["id"] for r in self.lead("queue", project=self.p)["items"]])
        self.lead("undepend", id=row["id"], requires=self.a)
        self.assertIn(row["id"], [r["id"] for r in self.lead("queue", project=self.p)["items"]])

    def test_ordinary_board_opt_in_and_no_lead(self):
        project = self.lead("create", kind="project", title="Solo")["id"]
        lane = self.lead("create", kind="lane", title="Lane", parent=project)["id"]
        task = self.lead("create", kind="task", title="Task", parent=lane, status="in progress")
        self.assertNotIn("ttl", task)
        self.lead("ttl", id=task["id"], ttl=1, version=task["version"])
        self.lead("update", id=task["id"], status="backlog")
        self.assertFalse(self.lead("screen", tab="decisions", id=self.p)["items"])
        row = self.lead("screen", tab="decisions", id=project)["items"][0]
        self.assertEqual(row["destination"], "general queue")
        result = self.decide(row)
        self.assertEqual((result["status"], result["owner_block"], result["ttl"]), ("todo", "", 1))

    def test_pending_member_and_lane(self):
        worker = "one@east"
        second = self.lead("create", kind="lane", title="Docs", parent=self.p)["id"]
        doc = self.task("Doc", second)
        row = self.api(worker, "join", project=self.p)
        self.assertEqual(self.api(worker, "join", project=self.p), row)
        self.assertEqual(self.brief()["next"][0], {"action": "assign", "member": row["member"]})
        self.assertFalse(self.api(worker, "claim", project=self.p)["claimed"])
        with self.assertRaisesRegex(Failure, "lead"):
            self.api(worker, "assign", project=self.p, member=row["member"], role="builder")
        self.enroll(worker, "builder", lane=second)
        self.assertFalse(self.api("one@west", "claim", project=self.p)["claimed"])
        self.assertIn("lane", self.api(worker, "queue", project=self.p, lane=self.lane)["reason"])
        self.assertEqual([r["id"] for r in self.api(worker, "queue", project=self.p)["items"]], [doc])
        self.assertEqual(self.api(worker, "claim", project=self.p)["task"]["id"], doc)
        with self.assertRaisesRegex(Failure, "return"):
            self.lead("assign", project=self.p, member=row["member"], role="remove")
        self.lead("update", id=doc, status="todo")
        self.lead("assign", project=self.p, member=row["member"], role="remove")
        self.assertFalse(self.api(worker, "claim", project=self.p)["claimed"])

    def test_concurrent_claim_and_held_work(self):
        for who in ("a", "b"):
            self.enroll(who, "builder")

        def claim(who):
            proc = subprocess.run([sys.executable, "-B", str(BACKEND), "tasks", "block:" + who, who],
                                  input=json.dumps(dict(op="claim", project=self.p, repository=str(self.root))),
                                  capture_output=True, text=True, check=True)
            return json.loads(proc.stdout)
        with ThreadPoolExecutor(2) as pool:
            result = list(pool.map(claim, ("a", "b")))
        self.assertEqual(sum(r["claimed"] for r in result), 1)
        self.assertIn("WIP", next(r["reason"] for r in result if not r["claimed"]))
        self.assertEqual(self.lead("screen", tab="ready")["count"], 0)
        self.lead("update", id=self.a, status="blocked")
        self.lead("depend", id=self.a, requires=self.b)
        self.assertIn("WIP", self.lead("queue", project=self.p)["reason"])
        self.lead("team", project=self.p, wip=2)
        owner = self.lead("get", id=self.a)["owner_block"].split(":")[1]
        self.assertIn("holding", self.api(owner, "claim", project=self.p)["reason"])
        self.assertEqual(self.lead("claim", project=self.p)["task"]["id"], self.b)
        with self.assertRaisesRegex(Failure, "WIP"):
            self.lead("team", project=self.p, wip=1)

    def test_no_shortcuts_through_legacy_writes(self):
        self.enroll("worker", "builder")
        self.api("worker", "claim", project=self.p)
        version = self.lead("get", id=self.p)["version"]
        for op, args in [
            ("update", dict(id=self.a, status="done")), ("update", dict(id=self.b, status="in progress")),
            ("create", dict(kind="task", parent=self.lane, title="Extra", status="done")),
            ("create", dict(kind="lane", parent=self.p, title="Mine")), ("cancel", dict(id=self.lane)),
            ("delete", dict(id=self.p)), ("coordinate", dict(id=self.p, version=version)),
            ("uncoordinate", dict(id=self.p, version=version)), ("team", dict(project=self.p, wip=8)),
            ("scope", dict(id=self.a, repo="a", path=".")), ("depend", dict(id=self.a, requires=self.b)),
            ("prioritize", dict(id=self.b, priority=10)), ("remind", dict(project=self.p, delay=1, description="x")),
            ("recover", dict(project=self.p, version=version, description="No")),
        ]:
            with self.subTest(op=op, args=args), self.assertRaises(Failure):
                self.api("worker", op, **args)
        with self.assertRaisesRegex(Failure, "owner"):
            self.api("other", "update", id=self.a, status="blocked")
        with self.assertRaisesRegex(Failure, "claim"):
            self.lead("update", id=self.b, status="in progress")
        with self.assertRaisesRegex(Failure, "claim"):
            self.lead("create", kind="task", parent=self.lane, status="in progress", title="Skip")
        self.assertEqual(self.lead("get", id=self.a)["status"], "in progress")
        self.assertEqual(self.lead("get", id=self.p)["version"], version)

    def test_lead_builds_review_then_rework(self):
        self.enroll("reviewer", "reviewer")
        self.enroll("ux", "ux")
        self.lead("claim", project=self.p)
        with self.assertRaisesRegex(Failure, "deliverable"):
            self.lead("update", id=self.a, status="in review")
        self.lead("attach", id=self.a, location="commit1")
        first = self.lead("update", id=self.a, status="in review")["version"]
        self.assertFalse(self.api("reviewer", "claim", project=self.p)["claimed"])
        with self.assertRaisesRegex(Failure, "independent"):
            self.lead("review", id=self.a, version=first, description="OK")
        self.api("ux", "review", id=self.a, version=first, description="Looks fine")
        with self.assertRaisesRegex(Failure, "independent"):
            self.lead("update", id=self.a, status="integrating")
        self.api("reviewer", "review", id=self.a, version=first, description="Fix and resubmit")
        with self.assertRaisesRegex(Failure, "in progress"):
            self.lead("attach", id=self.a, location="commit1", title="Changed")
        self.lead("update", id=self.a, status="in progress")
        with self.assertRaisesRegex(Failure, "deliverable"):
            self.lead("update", id=self.a, status="in review")
        self.lead("attach", id=self.a, location="commit2")
        second = self.lead("update", id=self.a, status="in review")["version"]
        with self.assertRaisesRegex(Failure, "Version"):
            self.api("reviewer", "review", id=self.a, version=first, description="Stale")
        with self.assertRaisesRegex(Failure, "independent"):
            self.lead("update", id=self.a, status="integrating")
        self.api("reviewer", "review", id=self.a, version=second, description="Fixed")
        current = self.brief()["active"][0]
        self.assertEqual(current["missing_reviews"], ["ux"])
        self.assertEqual(current["artifacts"], ["commit2"])
        self.assertEqual(current["prior_artifacts"], ["commit1"])
        with self.assertRaisesRegex(Failure, "ux"):
            self.lead("update", id=self.a, status="integrating")
        self.api("ux", "review", id=self.a, version=second, description="Retested")
        self.assertEqual(self.brief()["next"][0]["action"], "decide")
        with self.assertRaisesRegex(Failure, "Integrate"):
            self.lead("update", id=self.a, status="done")
        self.lead("update", id=self.a, status="integrating")
        self.assertFalse(self.lead("claim", project=self.p)["claimed"])
        self.lead("update", id=self.a, status="done")
        self.assertEqual(self.lead("claim", project=self.p)["task"]["id"], self.b)

    def test_durable_question_scoped_wait_and_recovery(self):
        self.enroll("builder", "builder")
        self.enroll("tester", "reviewer")
        self.api("builder", "claim", project=self.p)
        q = self.api("builder", "ask", id=self.a, description="Which target?")
        self.lead("ack", project=self.p, cursor=q["version"])
        other = self.lead("create", kind="project", title="Separate")
        self.lead("watch", id=other["id"], since=0)
        page = self.lead("wait", project=self.p, timeout=0)
        self.assertTrue(page["timed_out"])
        self.assertEqual(page["team"]["questions"][0]["id"], q["id"])
        self.assertGreater(self.lead("inbox", project=other["id"])["count"], 0)
        self.api("builder", "attach", id=self.a, location="change")
        version = self.api("builder", "update", id=self.a, status="in review")["version"]
        self.api("tester", "review", id=self.a, version=version, description="Tests passed")
        with self.assertRaisesRegex(Failure, "questions"):
            self.lead("update", id=self.a, status="integrating")
        p = self.lead("get", id=self.p)
        with self.assertRaisesRegex(Failure, "Version"):
            self.api("new", "recover", project=self.p, version=p["version"] - 1, description="Stale")
        state = self.api("new", "recover", project=self.p, version=p["version"], description="Confirmed exit")
        self.assertEqual(state["questions"][0]["id"], q["id"])
        self.assertEqual(state["active"][0]["artifacts"], ["change"])
        with self.assertRaisesRegex(Failure, "lead"):
            self.lead("answer", id=q["id"], description="Stale")
        self.api("new", "answer", id=q["id"], description="Linux")
        with self.assertRaisesRegex(Failure, "open question"):
            self.api("new", "answer", id=q["id"], description="Duplicate")
        self.api("new", "update", id=self.a, status="integrating")
        self.api("new", "update", id=self.a, status="done")

    def test_abandoned_claim_and_cleanup(self):
        self.enroll("gone", "builder")
        self.api("gone", "claim", project=self.p)
        self.api("gone", "attach", id=self.a, location="old")
        self.lead("update", id=self.a, status="todo")
        self.lead("claim", project=self.p)
        with self.assertRaisesRegex(Failure, "deliverable"):
            self.lead("update", id=self.a, status="in review")
        with self.assertRaisesRegex(Failure, "Finish"):
            self.lead("uncoordinate", id=self.p)
        self.lead("cancel", id=self.lane)
        self.lead("uncoordinate", id=self.p)
        self.assertFalse(self.brief()["members"])
        self.lead("team", project=self.p, wip=2)
        self.lead("delete", id=self.p)
        self.assertFalse(json.loads((self.root / ".tasks/.board.json").read_text())["teams"])

    def test_orphaned_lead_cannot_continue_writing(self):
        self.lead("claim", project=self.p)
        p = self.lead("get", id=self.p)
        snapshot = self.api("next", "recover", project=self.p, version=p["version"], description="Lead left")
        self.assertEqual(snapshot["next"][0]["action"], "check orphaned claim")
        with self.assertRaises(Failure):
            self.lead("update", id=self.a, status="todo")
        with self.assertRaises(Failure):
            self.lead("attach", id=self.a, location="late")
        self.api("next", "update", id=self.a, status="todo")
        self.assertTrue(self.api("next", "claim", project=self.p)["claimed"])

    def test_parallel_claims_still_respect_paths_and_prerequisites(self):
        self.lead("team", project=self.p, wip=3)
        for who in ("a", "b", "c"):
            self.enroll(who, "builder")
        self.lead("scope", id=self.a, repo="repo", path="src")
        self.lead("scope", id=self.b, repo="repo", path="src/lib")
        other = self.task("Independent")
        dependent = self.task("Dependent")
        self.lead("depend", id=dependent, requires=self.a)
        self.assertEqual(self.api("a", "claim", project=self.p)["task"]["id"], self.a)
        self.assertEqual(self.api("b", "claim", project=self.p)["task"]["id"], other)
        self.assertFalse(self.api("c", "claim", project=self.p)["claimed"])
        self.assertEqual(self.api("c", "conflicts", id=self.b)["items"][0]["owner_block"], "block:a")
        self.assertEqual(self.brief()["used"], 2)

    def test_concurrent_integrations_serialize(self):
        self.lead("team", project=self.p, wip=2)
        self.enroll("reviewer", "reviewer")
        for who in ("one", "two"):
            self.enroll(who, "builder")
            task = self.api(who, "claim", project=self.p)["task"]["id"]
            self.api(who, "attach", id=task, location=who)
            version = self.api(who, "update", id=task, status="in review")["version"]
            self.api("reviewer", "review", id=task, version=version, description="Tested")

        def integrate(task):
            try:
                self.lead("update", id=task, status="integrating")
                return True
            except Failure as error:
                self.assertIn("Finish integration", str(error))
                return False
        with ThreadPoolExecutor(2) as pool:
            outcomes = list(pool.map(integrate, (self.a, self.b)))
        self.assertEqual(sum(outcomes), 1)
        first, later = (self.a, self.b) if outcomes[0] else (self.b, self.a)
        self.lead("update", id=first, status="done")
        self.assertTrue(integrate(later))

    def test_independent_review_after_handoff(self):
        for who in ("writer", "no_edits"):
            self.enroll(who, "builder")
            self.api(who, "claim", project=self.p)
            if who == "writer":
                self.api(who, "attach", id=self.a, location="patch")
            self.api(who, "update", id=self.a, status="todo")
            self.enroll(who, "reviewer")
        self.lead("claim", project=self.p)
        self.lead("attach", id=self.a, location="verification")
        version = self.lead("update", id=self.a, status="in review")["version"]
        with self.assertRaisesRegex(Failure, "independent"):
            self.api("writer", "review", id=self.a, version=version, description="My work")
        self.api("no_edits", "review", id=self.a, version=version, description="Verified")
        self.lead("update", id=self.a, status="integrating")
        self.assertEqual(self.brief()["active"][0]["artifacts"], ["verification"])

    def test_adopting_an_existing_project_recomputes_empty_lanes(self):
        p = self.lead("create", kind="project", title="Old")["id"]
        self.lead("create", kind="lane", title="Reviewer", parent=p)
        lane = self.lead("create", kind="lane", title="Build", parent=p)["id"]
        self.lead("create", kind="task", parent=lane, title="Finished", status="done")
        self.assertEqual(self.lead("get", id=p)["effective_status"], "open")
        self.lead("team", project=p, wip=1)
        self.assertEqual(self.lead("get", id=p)["effective_status"], "done")
        self.lead("uncoordinate", id=p)

    def test_existing_open_project_stays_flexible(self):
        p = self.lead("create", kind="project", title="Ad hoc")["id"]
        lane = self.api("guest", "create", kind="lane", title="Explore", parent=p)["id"]
        task = self.api("guest", "create", kind="task", title="Try", parent=lane, status="in progress")
        with self.assertRaisesRegex(Failure, "existing claims"):
            self.lead("team", project=p, wip=1)
        self.lead("update", id=task["id"], status="done")
        self.assertNotIn("team", self.lead("brief", project=p))
