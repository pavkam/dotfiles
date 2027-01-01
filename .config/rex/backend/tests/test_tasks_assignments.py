"""Assignment and reply authority on a real file board. The roster and transport are isolated."""
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from rexbackend.mesh import MeshError, new_id  # noqa: E402
from rexbackend.mesh.cockpit import Cockpit  # noqa: E402
from rexbackend.mesh.directory import Directory  # noqa: E402
from rexbackend.tasks import assignment, boards, inquiries, local_request, reminders, remote  # noqa: E402
from rexbackend.tasks.values import Failure  # noqa: E402

LEAD = "block:12345678-1234-1234-1234-000000000001"
OTHER = "block:12345678-1234-1234-1234-000000000002"
PANE = "block:12345678-1234-1234-1234-000000000003"
FORM = [{"type": "single", "prompt": "Which format?", "options": ["PNG", "SVG"]}]


def member(agent, host, endpoint):
    return {"agent": agent, "address": f"{agent}@{host}", "host": host, "from": endpoint, "id": new_id()}


class Assignment(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = str(Path(tmp.name).resolve())
        self.path = self.root + "/.tasks"
        self.human = member("human", "phone", "cockpit:human")
        self.agent = member("dev-" + PANE[6:], "other", "rex:" + PANE)
        self.bot = member("editor", "hub", "openclaw:editor")
        self.roster, self.mail = [self.human, self.agent, self.bot], []
        for mock in (patch.dict(os.environ, HOME=self.root, MESH_HOST="hub"),
                     patch.object(boards, "roots", return_value=[self.root]),
                     patch.object(reminders, "ensure_clock"),
                     patch.object(remote, "ask", side_effect=self.mesh)):
            mock.start()
            self.addCleanup(mock.stop)
        self.project = self.run_op("create", kind="project", title="Art")["id"]
        self.lane = self.run_op("create", kind="lane", title="Export", parent=self.project)["id"]

    def mesh(self, op, **args):
        if op == "list":
            return self.roster
        if op != "notice":
            raise AssertionError(op)
        self.mail.append(args)
        return dict(status="received", to=args.get("target"), host=args["host"])

    def run_op(self, op, who=LEAD, **args):
        return local_request(who, "Agent", dict(op=op, repository=self.root, **args), "Desk", clock=False)

    def task(self, status="todo", **args):
        return self.run_op("create", kind="task", parent=self.lane, title="Make a copy", status=status, **args)

    def pending(self, form=FORM, **args):
        return self.task("needs decision", questions=form, **args)

    def route(self):
        return json.loads(Path(self.path, ".board.json").read_text())["inquiries"][0]

    def respond(self, mail, text="SVG", sender=None):
        sender = sender or self.human
        return inquiries.answer(sender["host"], {"id": mail["id"], "by": sender["id"], "message": text})

    def test_self_assignment_uses_the_calling_pane_and_host(self):
        target = assignment.resolve("me", PANE + "@other")
        self.assertEqual(target["assignee_id"], self.agent["id"])
        with self.assertRaises(Failure):
            assignment.resolve("me", PANE)
        self.assertEqual(assignment.resolve("human")["assignee_id"], self.human["id"])

    def test_lock_timeout_retains_answer_until_recovery(self):
        from rexbackend import tasks
        self.pending()
        reminders.tick(self.path)
        envelope = {"id": self.mail[0]["id"], "by": self.human["id"], "message": "SVG"}
        with patch.object(tasks, "read_object", return_value=envelope):
            with patch.object(inquiries.system, "lock", side_effect=RuntimeError("busy /private/path")):
                deferred = tasks.mesh_answer("phone")
                self.assertTrue(deferred["retry"])
                self.assertNotIn("/private", deferred["error"])
            self.assertIn("result", tasks.mesh_answer("phone"))
            self.assertTrue(tasks.mesh_answer("phone")["result"]["repeated"])
            self.assertEqual(tasks.mesh_answer("other"), {"error": inquiries.GONE})

    def test_user_decides_before_receipt_with_the_exact_original_registration(self):
        self.run_op("team", project=self.project, wip=1)
        task = self.pending(description="Please keep the original.")
        self.assertFalse(self.mail, "delivery is outside the request")
        self.assertNotIn("target", self.route())
        with self.assertRaises(Failure):
            self.respond(self.route())

        def immediate(target, ident, message, payload):
            self.mail.append({"id": ident, "message": message, "payload": payload})
            self.respond(self.mail[0])
            return True

        with patch.object(remote, "inquire", side_effect=immediate):
            reminders.tick(self.path)
        self.assertEqual(self.mail[0]["payload"], dict(type="question", choices=["PNG", "SVG"],
                                                      details="Please keep the original."))
        self.assertIn("Which format?", self.mail[0]["message"])
        result = self.run_op("show", id=task["id"])
        self.assertEqual((result["item"]["status"], result["item"]["owner_block"]), ("in progress", LEAD))
        note, = result["pages"]["comments"]["items"]
        self.assertEqual(note["decision_answers"][0]["choices"], ["SVG"])
        metadata = note["mesh_reply"]
        self.assertEqual((metadata["message_id"], metadata["host"], metadata["assignee_id"], metadata["version"]),
                         (self.mail[0]["id"], "phone", self.human["id"], task["version"]))
        self.assertTrue(any("Decision from human@phone" in m["message"] and m.get("block") == LEAD for m in self.mail))
        repeat = self.respond(self.mail[0], "SVG")
        self.assertEqual(repeat, {"task": task["id"], "comment": note["id"], "repeated": True})
        with self.assertRaises(Failure):
            self.respond(self.mail[0], "PNG")
        self.assertEqual(self.run_op("list", kind="comment")["count"], 1)

    async def test_cockpit_route_outlives_the_inbox_and_returns_to_the_board_once(self):
        directory = Directory("hub", ":memory:", Mock())
        self.addCleanup(directory.store.db.close)
        phone = directory.cockpit = Cockpit(directory, "human")
        self.roster = [phone.member]
        task = self.pending(assignee="human", description="For the release")
        reminders.tick(self.path)
        mail, = self.mail
        notice = dict(op="notice", **mail)
        with self.assertRaises(MeshError):
            await directory.command(dict(notice, target=new_id()))
        with self.assertRaises(MeshError):
            await directory.command(dict(notice, payload=dict(mail["payload"], reply_channel="general")))
        for _ in range(2):
            receipt = await directory.command(notice)
            self.assertEqual(receipt["status"], "received")
        row, = directory.store.inbox(phone.ident, 10)
        self.assertEqual(row["sender"], "project@hub")
        with self.assertRaises(MeshError):
            await directory.boards.respond(dict(phone.member, id=new_id()), row, "PNG")
        with self.assertRaises(MeshError):
            await directory.boards.respond(phone.member, dict(row, source=new_id()), "PNG")
        phone.api = AsyncMock(side_effect=lambda method, path, body: {
            "requestId": body["requestId"], "duplicate": False, "push": "accepted"})
        await phone.deliver(row)
        posted = phone.api.call_args.args[-1]
        self.assertEqual((posted["source"]["type"], posted["choices"], posted["details"]),
                         ("question", ["PNG", "SVG"], "For the release"))
        with directory.store.db as db:
            db.execute("DELETE FROM inbox")

        def answer(host, request, mode):
            self.assertEqual(mode, "--mesh-answer")
            return {"result": inquiries.answer(host, request)}

        directory.boards.run = AsyncMock(side_effect=answer)
        reply = dict(id=new_id(), requestId=posted["requestId"], text="PNG", **{"from": row["sender"]})
        await phone.answer(reply)
        await phone.answer(reply)
        directory.boards.run.assert_awaited_once()
        note, = self.run_op("list", kind="comment", parent=task["id"])["items"]
        self.assertEqual(note["mesh_reply"]["assignee_id"], phone.ident)
        self.assertEqual(note["decision_answers"][0]["choices"], ["PNG"])

    def test_no_registration_swap_or_wrong_host_and_no_retarget_on_retry(self):
        self.pending()
        self.roster.remove(self.human)
        self.roster.append(member("human-" + PANE[6:], "other", "rex:" + PANE))
        with patch.object(inquiries.time, "time", return_value=int(inquiries.time.time())):
            self.assertEqual(reminders.tick(self.path), inquiries.RETRY)
        self.assertFalse(self.mail)
        self.roster.append(self.human)
        now = self.route()["due"]
        with patch.object(inquiries.time, "time", return_value=now), patch.object(remote, "inquire", return_value=False):
            reminders.tick(self.path)
        row = self.route()
        self.assertEqual(row["target"]["assignee_id"], self.human["id"])
        new_me = member("human", "phone", "cockpit:human")
        self.roster = [new_me]
        with patch.object(inquiries.time, "time", return_value=row["due"]):
            reminders.tick(self.path)
        mail, = self.mail
        self.assertEqual((mail["target"], mail["id"]), (self.human["id"], row["id"]))
        for wrong in (new_me, dict(self.human, host="other")):
            with self.assertRaisesRegex(Failure, "another mailbox"):
                self.respond(mail, sender=wrong)
        self.assertEqual(self.run_op("list", kind="comment")["count"], 0)
        self.respond(mail)

    def test_reassignment_change_of_task_version_and_viewer_answer_expire_old_notices(self):
        task = self.pending(assignee="editor")
        reminders.tick(self.path)
        old = self.mail[-1]
        self.run_op("give", id=task["id"], assignee="human", version=task["version"])
        with self.assertRaises(Failure):
            self.respond(old, sender=self.bot)
        reminders.tick(self.path)
        first = self.mail[-1]
        self.run_op("update", id=task["id"], title="Update the original")
        with self.assertRaises(Failure):
            self.respond(first)
        reminders.tick(self.path)
        latest = self.mail[-1]
        self.assertEqual(len({m["id"] for m in (old, first, latest)}), 3)
        current = self.run_op("get", id=task["id"])
        self.run_op("decide", OTHER, _viewer_action=True, id=task["id"], version=current["version"],
                    recipient_version=current["recipient_version"], answers=[{"choices": ["PNG"]}])
        with self.assertRaises(Failure):
            self.respond(latest)
        self.assertEqual(self.run_op("list", kind="comment")["count"], 1)
        self.assertEqual(self.run_op("claim", project=self.project)["task"]["id"], task["id"])

    def test_change_of_lead_expires_a_question_even_with_the_same_task_version(self):
        self.run_op("coordinate", id=self.project)
        task = self.pending()
        reminders.tick(self.path)
        old, = self.mail
        self.run_op("coordinate", OTHER, id=self.project, version=self.run_op("get", id=self.project)["version"])
        self.assertEqual(task["version"], self.run_op("get", id=task["id"])["version"])
        with self.assertRaises(Failure):
            self.respond(old)
        reminders.tick(self.path)
        self.respond(self.mail[-1])
        self.assertEqual(self.run_op("get", id=task["id"])["owner_block"], OTHER)

    def test_no_automatic_burst_of_old_questions_when_the_clock_upgrades(self):
        task = self.pending()
        file = Path(self.path, ".board.json")
        state = json.loads(file.read_text())
        del state["inquiries"]
        file.write_text(json.dumps(state))
        self.assertIsNone(reminders.tick(self.path))
        self.assertFalse(self.mail)
        self.run_op("give", id=task["id"], assignee="human")
        reminders.tick(self.path)
        self.assertEqual(len(self.mail), 1)

    def test_long_markdown_and_emoji_fit_the_phone_without_phantom_attachments(self):
        description = "![note](file:note) ![photo](photo.png) " + "🌼" * 30_000
        self.pending(description=description)
        reminders.tick(self.path)
        mail, = self.mail
        fields = mail["payload"]
        Cockpit.check(mail["message"], fields)
        self.assertIn("![photo](photo.png)", fields["details"])
        self.assertNotIn("![note]", fields["details"])
        self.assertIn("Read the rest on the board.", fields["details"])

    def test_agent_reply_is_a_comment_only_and_repeated_delivery_is_safe(self):
        task = self.task(assignee="editor")
        self.assertEqual(task["assignee"], "editor@hub")
        self.assertFalse(self.run_op("claim", project=self.project)["claimed"])
        with self.assertRaisesRegex(Failure, "assigned to"):
            self.run_op("update", id=task["id"], status="in progress")
        reminders.tick(self.path)
        mail, = self.mail
        with self.assertRaises(Failure):
            self.respond(mail)
        result = self.respond(mail, "I need the source", self.bot)
        self.assertTrue(self.respond(mail, "I need the source", self.bot)["repeated"])
        self.assertEqual(self.run_op("get", id=task["id"])["status"], "todo")
        comment = self.run_op("get", id=result["comment"])
        self.assertEqual(comment["mesh_reply"]["address"], "editor@hub")
        self.assertEqual(comment["description"], "I need the source")
        self.assertEqual(self.run_op("list", kind="comment")["count"], 1)
        reminders.tick(self.path)
        self.assertEqual(self.mail[-1]["block"], LEAD)
        self.assertIn("Assignment reply", self.mail[-1]["message"])
        self.run_op("give", id=task["id"], assignee="")
        self.assertTrue(self.run_op("claim", project=self.project)["claimed"])

    def test_claim_respects_host_role_lane_prerequisites_and_queue_order(self):
        self.run_op("team", project=self.project, wip=1)
        worker = PANE + "@other"
        member_id = self.run_op("join", worker, project=self.project)["member"]
        waiting = self.task()
        with self.assertRaisesRegex(Failure, "builder"):
            self.run_op("give", id=waiting["id"], assignee="dev")
        self.run_op("assign", project=self.project, member=member_id, role="builder", lane=self.lane)
        with self.assertRaisesRegex(Failure, "lead"):
            self.run_op("give", worker, id=waiting["id"], assignee="dev")
        self.run_op("give", id=waiting["id"], assignee="dev@other")
        other = self.task()
        self.assertEqual([r["id"] for r in self.run_op("queue", project=self.project)["items"]], [other["id"]])
        for caller in (LEAD, PANE, PANE + "@different"):
            with self.assertRaisesRegex(Failure, "not given to you"):
                self.run_op("claim", caller, project=self.project, task=waiting["id"])
        replacement = dict(self.agent, id=new_id())
        with patch.object(self, "roster", [replacement]):
            with self.assertRaisesRegex(Failure, "not given to you"):
                self.run_op("claim", worker, project=self.project, task=waiting["id"])
            self.assertEqual([r["id"] for r in self.run_op("queue", worker, project=self.project)["items"]], [other["id"]])
        self.run_op("depend", id=waiting["id"], requires=other["id"])
        self.assertFalse(self.run_op("claim", worker, project=self.project, task=waiting["id"])["claimed"])
        self.run_op("undepend", id=waiting["id"], requires=other["id"])
        claimed = self.run_op("claim", worker, project=self.project, task=waiting["id"])["task"]
        self.assertEqual(claimed["owner_block"], worker)
        with self.assertRaisesRegex(Failure, "Return the task"):
            self.run_op("give", id=waiting["id"], assignee="human")
        self.run_op("update", worker, id=waiting["id"], status="todo")
        self.assertNotIn("assignee", self.run_op("get", id=waiting["id"]))

    def test_grouped_and_long_questions_use_one_written_reply(self):
        form = [*FORM, {"type": "multiple", "prompt": "Which pages?", "options": ["A", "B"]},
                {"type": "text", "prompt": "Where? " + "📁" * 300}]
        task = self.pending(form)
        reminders.tick(self.path)
        mail, = self.mail
        self.assertLessEqual(len(mail["message"].encode("utf-16-le")), 600)
        self.assertNotIn("choices", mail["payload"])
        self.assertIn("3. Where?", mail["payload"]["details"])
        self.assertIn("Answer all questions", mail["payload"]["details"])
        reply = "SVG\nA and B\nIn the archive"
        self.respond(mail, reply)
        note, = self.run_op("list", kind="comment", parent=task["id"])["items"]
        self.assertEqual(note["mesh_reply"]["text"], reply)
        self.assertIn(reply, note["description"])
        self.assertNotIn("decision_answers", note)
        for size in (2, 6, 7):
            form = [dict(FORM[0], options=[str(i) for i in range(size)])]
            self.assertEqual(bool(inquiries.tapped(form)), size <= 6)
        self.assertFalse(inquiries.tapped([dict(FORM[0], options=["x" * 101, "Second"])]))

    def test_untrusted_or_unavailable_target_is_rejected_before_a_change(self):
        task = self.task()
        self.roster.append(member("dev-" + OTHER[6:], "hub", "rex:" + OTHER))
        for target in ("dev", "missing", {"assignee": "editor@hub"}):
            with self.assertRaises(Failure):
                self.run_op("give", id=task["id"], assignee=target)
        self.assertEqual(task, self.run_op("get", id=task["id"]))
        with self.assertRaises(Failure):
            self.run_op("create", kind="comment", parent=task["id"], description="Fake", mesh_reply={})
        self.assertEqual(assignment.name(self.agent["address"]), "dev@other")
