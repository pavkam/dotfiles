"""One board for agents on two computers: real daemons, clones and stores. Only rex is fake."""
import asyncio
import base64
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mesh_rig import BACKEND, REX, Cluster  # noqa: E402
from test_tasks_cli import ACTION, PROJECT  # noqa: E402

from rexbackend.mesh import MAX_FRAME, UNKNOWN, MeshError, Unreachable, boards, new_id  # noqa: E402
from rexbackend.tasks import boards as tasks_boards  # noqa: E402
from rexbackend.tasks import cli, remote, repository  # noqa: E402
from rexbackend.tasks.values import Failure  # noqa: E402

GIT = ["git", "-c", "user.name=Test", "-c", "user.email=user@example.invalid", "-c", "commit.gpgsign=false"]
BLOCK = "block:12345678-1234-1234-1234-123456789abc"
# A pane that takes a notice.
PASTE = ACTION.replace('block, action = args', '''if "task_message" in args:
    with (Path(os.environ["HOME"]) / "pasted").open("a") as out:
        print(json.dumps([args[args.index("-b") + 1], json.load(sys.stdin)["message"]]), file=out)
    print(json.dumps({"queued": True}))
    sys.exit(0)
block, action = args''', 1)


def clone(root, name, origin="git@example.com:org/game.git"):
    path = root / name
    if (root / "source").exists():
        subprocess.run([*GIT, "clone", "-q", str(root / "source"), str(path)], check=True)
    else:
        subprocess.run([*GIT, "init", "-q", str(root / "source")], check=True)
        subprocess.run([*GIT, "-C", str(root / "source"), "commit", "--allow-empty", "-qm", "root"], check=True)
        return clone(root, name, origin)
    subprocess.run([*GIT, "-C", str(path), "remote", "set-url", "origin", origin], check=True)
    return path


class TwoComputers(Cluster):
    def setUp(self):
        super().setUp()
        self.executable("mesh-rex", REX)
        self.executable("rex", PASTE)
        self.node("a", "b")
        self.node("b", "a")
        # The computers of the rig share a home, and a board is looked up among those one of them has used.
        (self.root / "config.yaml").write_text("menu:\n  repositories:\n    paths: []\n")
        self.clones = {"a": clone(self.root, "a/game"), "b": clone(self.root, "b/src", "https://example.com/org/game")}
        self.join("a", "agent-lead")
        self.join("b", "agent-builder")
        self.wait_for(lambda: self.roster("a"), lambda rows: len(rows) == 2)
        self.wait_for(lambda: self.roster("b"), lambda rows: len(rows) == 2)

    def env(self, host, **extra):
        # Every computer has its own state, also for the store that its daemon starts.
        return super().env(host, XDG_STATE_HOME=str(self.root / host / "state"), STORE=str(BACKEND),
                           DOTFILES_CONFIG=str(self.root / "config.yaml"), **extra)

    def project(self, host, agent, *args, error=False, cwd=None):
        pane = self.pane(host, agent)
        result = pane.run([sys.executable, PROJECT, "--repository", cwd or self.clones[host], *args],
                          self.env(host, REX_BLOCK=pane.block))
        self.assertEqual(result.returncode, 2 if error else 0, (host, agent, args, result.stdout, result.stderr))
        reply = json.loads(self.short(result.stdout))
        return reply["error"] if error else reply

    def mail(self, host, agent):
        rows = [(r["from"], r["message"]) for r in self.run_mesh(host, "inbox", agent=agent)]
        self.run_mesh(host, "ack", agent=agent)
        return rows

    def test_a_team_works_on_one_board_from_two_computers(self):
        def lead(*args, **options):
            return self.project("a", "agent-lead", *args, **options)

        def builder(*args, **options):
            return self.project("b", "agent-builder", *args, **options)

        self.assertEqual(builder("list"), [])
        self.assertEqual(builder("--board", "a", "list", error=True), "a has no board for this repository.")
        number = lead("create", "Search", "--wip", "1")["id"]
        # What the list says works as it is.
        [found] = builder("list")
        project = found["id"]
        self.assertEqual((project, found["title"]), (f"{number}@a", "Search"))
        self.assertEqual(lead("list")[0]["id"], number)

        lane = lead("lane", number, "Index")["id"]
        task = lead("task", lane, "Build index", "--ready")["id"]
        member = builder("join", project)
        self.assertEqual(member["told"], [{"to": "agent-lead@a", "status": "received"}])
        self.assertIn(f"project assign {number} {member['member']} ROLE", self.mail("a", "agent-lead")[0][1])
        self.assertEqual(lead("assign", f"{number}@a", member["member"], "builder")["told"][0]["to"], "agent-builder@b")
        self.assertIn(f"Start with project show {project}.", self.mail("b", "agent-builder")[0][1])

        claimed = builder("claim", project, "--lane", f"{lane}@a")["task"]
        self.assertEqual((claimed["id"], claimed["lane"]), (f"{task}@a", f"{lane}@a"))
        self.assertTrue(claimed["owner_block"].endswith("@b"))
        question = builder("ask", claimed["id"], "Keep the old index?")
        self.assertIn(f"project answer {question['id'][:-2]} TEXT", self.mail("a", "agent-lead")[0][1])
        self.assertEqual(lead("show", number)["team"]["questions"][0]["address"], "agent-builder@b")
        lead("answer", question["id"], "Keep it")
        self.assertIn(": Keep it", self.mail("b", "agent-builder")[0][1])
        events = builder("wait", project, "--timeout", "5")["items"]
        builder("ack", project, events[-1]["id"])
        self.assertEqual(builder("submit", claimed["id"], "1a2b3c4", "--evidence", "Passed")["effective_status"], "in review")
        self.assertEqual(builder("api", "get", f"id={claimed['id']}")["id"], claimed["id"])

        self.assertTrue((self.clones["a"] / ".tasks").exists())
        self.assertFalse((self.clones["b"] / ".tasks").exists(), "the other clone never gets a board of its own")
        self.assertIn("No route to c", builder("show", "1@c", error=True))
        self.assertIn("are on a and c", builder("claim", project, "--lane", "1@c", error=True))

        # The pane of someone new there finds the board too, and the picker offers it.
        def store(*args, request=None):
            run = subprocess.run([sys.executable, "-B", str(BACKEND), "tasks", *args], env=self.env("b"),
                                 input=json.dumps(request), capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stderr)
            return json.loads(run.stdout)
        clone_b = str(self.clones["b"].resolve())
        opened = store(BLOCK, "Board", "--viewer", request={"op": "screen", "tab": "tree", "locate": True, "directory": clone_b})
        self.assertEqual(opened["located"], {"repository": clone_b, "board": "a", "reason": "mesh"})
        self.assertEqual((opened["items"][0]["title"], opened["route"]), ("Search", {"origin": "b", "host": "a", "mesh": True}))
        rows = store("--boards", clone_b)["items"]
        self.assertEqual([(row.get("board"), row["projects"]) for row in rows], [("a", 1), (None, 0)])

    def test_an_image_travels_between_computers_in_small_frames_and_comes_back_whole(self):
        def lead(*args, **options):
            return self.project("a", "agent-lead", *args, **options)

        def builder(*args, **options):
            return self.project("b", "agent-builder", *args, **options)

        number = lead("create", "Shots")["id"]
        lane = lead("lane", number, "Ui")["id"]
        task = lead("task", lane, "Fix")["id"]
        # From the file of another computer: the command sends it in parts, each of which is a request of its own.
        data = b"\x89PNG\r\n\x1a\n" + os.urandom(1_300_000)
        picture = self.root / "shot.png"
        picture.write_bytes(data)
        row = builder("attach", f"{task}@a", str(picture), "--description", "The error")
        self.assertEqual((row["kind"], row["attachment"]["size"], row["item"]), ("image", len(data), f"{task}@a"))
        shown = lead("show", task)["artifacts"]
        self.assertEqual([a["attachment"]["name"] for a in shown], [row["attachment"]["name"]])
        saved = builder("attachment", row["id"], "--output", str(self.root / "copy.png"))
        self.assertEqual((saved["size"], (self.root / "copy.png").read_bytes()), (len(data), data))
        stored = self.clones["a"] / ".tasks/.attachments" / row["attachment"]["name"]
        self.assertEqual(stored.read_bytes(), data)
        self.assertFalse((self.clones["b"] / ".tasks").exists())
        self.assertEqual([p.name for p in stored.parent.iterdir() if p.name.startswith(".incoming")], [])

        # The viewer sends one request with the whole image, and the store cuts it up for mesh.
        def viewer(request):
            run = subprocess.run([sys.executable, "-B", str(BACKEND), "tasks", BLOCK, "Board", "--viewer"], env=self.env("b"),
                                 input=json.dumps(dict(request, board="a", directory=str(self.clones["b"].resolve()))),
                                 capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stderr)
            return json.loads(run.stdout)
        big = b"\x89PNG\r\n\x1a\n" + os.urandom(5_000_000)
        row = viewer({"op": "attach_image", "id": task, "name": "big.png", "data": base64.b64encode(big).decode()})
        self.assertEqual((row["attachment"]["size"], row["route"]["mesh"]), (len(big), True))
        back = viewer({"op": "attachment", "artifact": row["id"]})
        self.assertEqual((base64.b64decode(back["data"]), back["size"]), (big, len(big)))
        self.assertEqual(len(viewer({"op": "artifacts", "id": task})["items"]), 2)

    def test_assignment_claim_and_decision_replies_return_to_the_original_board(self):
        def lead(*args, **options):
            return self.project("a", "agent-lead", *args, **options)

        def received():
            rows = self.wait_for(lambda: self.run_mesh("b", "inbox", agent="agent-builder"), len, 15)
            self.assertEqual(len(rows), 1)
            self.run_mesh("b", "ack", rows[0]["id"], agent="agent-builder")
            self.assertEqual(rows[0]["from"], "project@a")
            return rows[0]

        project = lead("create", "Art")["id"]
        lane = lead("lane", project, "Export")["id"]
        task = lead("task", lane, "Make a copy", "--ready")["id"]
        self.assertIn("Nobody", lead("assign", task, "missing", error=True))
        assigned = lead("assign", task, "agent-builder@b")
        self.assertEqual((assigned["assignee"], assigned["assignee_host"]), ("agent-builder@b", "b"))
        notice = received()
        self.assertIn(f"project claim {project}@a --task {task}@a", notice["message"])
        self.assertFalse(lead("claim", project)["claimed"])
        claimed = self.project("b", "agent-builder", "claim", f"{project}@a", "--task", f"{task}@a")
        self.assertEqual(claimed["task"]["id"], f"{task}@a")
        result = self.run_mesh("b", "reply", notice["id"], "I have the file", agent="agent-builder")
        self.assertEqual(result["status"], "received", result)
        comment, = lead("show", task)["comments"]
        self.assertEqual(comment["mesh_reply"]["assignee_id"], assigned["assignee_id"])
        self.assertEqual(comment["mesh_reply"]["message_id"], notice["id"])
        form = [dict(type="single", prompt="Which format?", options=["PNG", "SVG"])]
        decision = lead("escalate", task, "--assign", "agent-builder", "--questions", json.dumps(form))
        self.assertEqual(decision["status"], "needs decision")
        question = received()
        self.assertEqual(question["content"]["choices"], ["PNG", "SVG"])
        answer = self.run_mesh("b", "reply", question["id"], "SVG", agent="agent-builder")
        self.assertEqual(answer["status"], "received", answer)
        shown = lead("show", task)
        self.assertEqual(shown["item"]["status"], "todo")
        self.assertNotIn("assignee", shown["item"])
        self.assertEqual(shown["comments"][-1]["decision_answers"][0]["choices"], ["SVG"])
        planned = lead("task", lane, "Choose a name", "--priority", 10, "--text", "What file name?",
                       "--assign", "agent-builder")
        self.assertEqual((planned["status"], planned["priority"]), ("needs decision", 10))
        question = received()
        self.assertIn("What file name?", question["message"])
        answer = self.run_mesh("b", "reply", question["id"], "Logo.svg", agent="agent-builder")
        self.assertEqual(answer["status"], "received", answer)
        comment, = lead("show", planned["id"])["comments"]
        self.assertEqual(comment["mesh_reply"]["version"], planned["version"])
        self.assertEqual(comment["decision_answers"][0]["text"], "Logo.svg")
        given = lead("task", lane, "Check the file", "--assign", "agent-builder", "--ready")
        self.assertTrue(given["assignee"])
        self.assertNotIn("assignee", lead("assign", given["id"], "--anyone"))
        self.assertFalse((self.clones["b"] / ".tasks").exists())

    def test_structured_decision_round_trip_from_another_computer(self):
        def viewer(op, **fields):
            request = dict(op=op, repository=str(self.clones["b"]), board="a", **fields)
            result = subprocess.run([sys.executable, "-B", str(BACKEND), "tasks", BLOCK, "Board", "--viewer"],
                                    env=self.env("b"), input=json.dumps(request), capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)

        project = self.project("a", "agent-lead", "create", "Studio")["id"]
        lane = self.project("a", "agent-lead", "lane", project, "Export")["id"]
        form = [dict(type="single", prompt="Format?", options=["PNG", "PDF", "SVG"]),
                dict(type="multiple", prompt="Pages?", options=["Cover", "Index"], allow_other=True),
                dict(type="text", prompt="Where?")]
        created = self.project("b", "agent-builder", "task", f"{lane}@a", "Print", "--questions", json.dumps(form))
        row, = viewer("screen", tab="decisions")["items"]
        self.assertEqual(created["id"], f"{row['id']}@a")
        detail = viewer("get", id=row["id"])
        self.assertEqual((detail["project_title"], detail["lane_title"]), ("Studio", "Export"))
        self.assertEqual(detail["decision_questions"], form)
        viewer("decide", id=row["id"], version=detail["version"], recipient_version=detail["recipient_version"],
               answers=[{"choices": ["PDF"]}, {"choices": ["Cover"], "other": "Appendix"}, {"text": "Archive"}])
        self.assertEqual(viewer("screen", tab="decisions")["decision_count"], 0)
        note, = self.project("a", "agent-lead", "show", row["id"])["comments"]
        self.assertEqual(note["decision_answers"][1]["other"], "Appendix")
        self.assertIn("3. Where?\nArchive", note["description"])
        self.assertFalse((self.clones["b"] / ".tasks").exists())

    def test_the_board_reaches_its_agents_through_mesh(self):
        project = self.project("a", "agent-lead", "create", "Search")["id"]
        self.project("b", "agent-builder", "comment", f"{project}@a", "Hello")
        self.project("a", "agent-stranger", "comment", project, "I never joined mesh")
        self.project("a", "agent-lead", "api", "remind", f"project={project}", "delay=0", "description=Post your update")

        def unread(host, agent):
            return self.wait_for(lambda: self.run_mesh(host, "inbox", agent=agent), len, 15)
        for host, agent in (("a", "agent-lead"), ("b", "agent-builder")):
            [notice] = unread(host, agent)
            self.assertEqual(notice["from"], "project@a")
            self.assertIn("Post your update", notice["message"])
            self.assertEqual("project show 12@a" in notice["message"], host == "b")
            self.run_mesh(host, "ack", agent=agent)
            self.assertEqual(self.run_mesh(host, "inbox", agent=agent), [])
        self.assertIn("task board and not an agent",
                      self.run_mesh("b", "send", "project@a", "Thanks", agent="agent-builder", error=True)["error"])
        self.assertFalse((self.root / "pasted").exists())


class Requests(unittest.IsolatedAsyncioTestCase):
    """What the daemon does with board requests, without a board."""

    def boards(self, call=None):
        network = SimpleNamespace(table={"a": (), "b": ()}, call=call)
        return boards.Boards(SimpleNamespace(network=network, local=lambda: [], put=mock.Mock()))

    async def test_a_repeated_request_runs_once(self):
        subject, ran = self.boards(), []

        async def run(origin, request):
            ran.append(origin)
            await asyncio.sleep(0.1)
            return {"result": {"id": len(ran)}}
        subject.run, ident = run, new_id()
        with mock.patch.object(boards, "ANSWER", 0.01), self.assertRaises(Unreachable):
            await subject.answer("b", {"id": ident, "request": {}})
        self.assertEqual(await subject.answer("b", {"id": ident, "request": {}}), {"reply": {"result": {"id": 1}}})
        # Another computer cannot read the result by its ID.
        self.assertEqual(await subject.answer("c", {"id": ident, "request": {}}), {"reply": {"result": {"id": 2}}})
        self.assertEqual(ran, ["b", "c"])

    async def test_board_answers_bind_retries_to_the_original_sender_host_and_text(self):
        subject, source, other = self.boards(), new_id(), new_id()
        doc = {"id": new_id(), "source": source, "message": "Yes"}
        subject.directory.registered = {source: {"host": "b"}, other: {"host": "b"}}.get
        subject.run = mock.AsyncMock(side_effect=[{"result": {"task": 1}}, {"error": "Wrong sender"},
                                                 {"error": "Already answered"}])
        first = await subject.reply("b", doc)
        self.assertEqual(await subject.reply("b", doc), first)
        self.assertIn("error", (await subject.reply("a", doc))["reply"])
        subject.run.assert_awaited_once_with("b", {"id": doc["id"], "by": source, "message": "Yes"}, "--mesh-answer")
        self.assertEqual((await subject.reply("b", dict(doc, source=other)))["reply"]["error"], "Wrong sender")
        self.assertEqual((await subject.reply("b", dict(doc, message="No")))["reply"]["error"], "Already answered")
        with self.assertRaises(Unreachable):
            await subject.reply("b", dict(doc, source=new_id()))

    async def test_board_respond_distinguishes_a_stale_question_from_an_outage(self):
        subject, sender = self.boards(), {"id": new_id(), "host": "b"}
        subject.directory.host = "b"
        row = dict(id=new_id(), agent=sender["id"], sender="project@a", source=boards.board("a")["id"])
        subject.deliver = mock.AsyncMock(side_effect=[{"reply": {"error": "Old question"}},
                                                    {"reply": {"error": "Try again", "retry": True}},
                                                    {"lost": "No receipt"}])
        rejected = await subject.respond(sender, row, "Yes")
        self.assertEqual((rejected["status"], rejected["error"]), ("failed", "Old question"))
        for _ in range(2):
            with self.assertRaises(Unreachable):
                await subject.respond(sender, row, "Yes")

    async def test_the_caller_learns_whether_something_can_have_changed(self):
        sent = []

        async def lost(host, doc):
            sent.append(doc["id"])
            raise Unreachable("gone")

        async def refused(host, doc):
            raise MeshError(UNKNOWN)
        with mock.patch.object(boards, "PATIENCE", 0.8):
            self.assertIn("lost", await self.boards(lost).ask("b", {}))
        self.assertEqual((len(sent) > 1, len(set(sent))), (True, 1))
        with self.assertRaisesRegex(MeshError, UNKNOWN):
            await self.boards(refused).ask("b", {})
        self.assertIn("away", await self.boards().ask("elsewhere", {}))

    async def test_a_restart_finishes_what_runs_and_takes_nothing_new(self):
        subject, ident = self.boards(), new_id()

        async def run(origin, request):
            await asyncio.sleep(0.2)
            return {"result": {}}
        subject.run = run
        first = asyncio.create_task(subject.answer("b", {"id": ident, "request": {}}))
        await asyncio.sleep(0)
        stopping = asyncio.create_task(subject.drain())
        await asyncio.sleep(0)
        with self.assertRaisesRegex(MeshError, "Too many"):
            await subject.answer("b", {"id": new_id(), "request": {}})
        again = asyncio.create_task(subject.answer("b", {"id": ident, "request": {}}))
        await stopping
        self.assertEqual((first.done(), await again), (True, {"reply": {"result": {}}}))

    async def test_a_full_computer_got_nothing_unless_a_try_was_lost(self):
        for errors, answer in (([], "away"), ([Unreachable("gone")], "lost")):
            async def full(host, doc, errors=errors):
                raise errors.pop() if errors else MeshError(boards.BUSY)
            self.assertIn(answer, await self.boards(full).ask("b", {}, 0.8))

    async def test_notices_are_limited(self):
        subject = self.boards()
        subject.directory.local = lambda: [{"id": "1", "from": "rex:" + BLOCK}]
        # One that is sent again does not count.
        subject.directory.put.side_effect = [True, *[False] * 20]
        for _ in range(20):
            subject.notice("b", {"id": new_id(), "block": BLOCK, "message": "Look"})
        subject.directory.put.side_effect = None
        subject.told.clear()
        for _ in range(boards.NOTICES):
            subject.notice("b", {"id": new_id(), "block": BLOCK, "message": "Look"})
        with self.assertRaisesRegex(MeshError, "Too many"):
            subject.notice("b", {"id": new_id(), "block": BLOCK, "message": "Look"})
        with self.assertRaisesRegex(MeshError, "No agent"):
            subject.notice("b", {"id": new_id(), "block": "block:other", "message": "Look"})
        self.assertEqual({call.args[1]["address"] for call in subject.directory.put.call_args_list}, {"project@b"})


class Holder(unittest.TestCase):
    """What the store lets another computer do."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        patch = mock.patch.dict(os.environ, HOME=tmp.name, XDG_STATE_HOME=tmp.name + "/state",
                                DOTFILES_CONFIG=tmp.name + "/config.yaml", MESH_HOST="a")
        patch.start()
        self.addCleanup(patch.stop)
        self.repo = clone(self.root, "game")
        self.key = repository.identity(str(self.repo))["key"]
        roots = mock.patch.object(tasks_boards, "roots", lambda: [str(self.root / "source"), str(self.repo)])
        roots.start()
        self.addCleanup(roots.stop)

    def receive(self, **changes):
        envelope = {"repository": self.key, "block": BLOCK, "agent": "Peer", "pane_name": "",
                    "request": {"op": "list", "directory": "/", "repository": "/", "board": "c"}, **changes}
        return remote.receive("b", envelope, lambda *args: args)

    def test_only_a_board_that_exists_answers_and_no_folder_is_taken(self):
        with self.assertRaisesRegex(Failure, "a has no board"):
            self.receive()
        (self.repo / ".tasks").mkdir()
        self.assertEqual(self.receive(), (BLOCK + "@b", "Peer", {"op": "list", "repository": str(self.repo)}, ""))
        for key in (str(self.repo), "path:/", "git:example.com/org/other#" + "0" * 40, None, ["x"]):
            with self.assertRaisesRegex(Failure, "a has no board"):
                self.receive(repository=key)
        for wrong in ({"block": BLOCK + "@c"}, {"request": []}, {"agent": None}):
            with self.assertRaises(Failure):
                self.receive(**wrong)

    def test_two_clones_with_projects_are_refused(self):
        """Each board counts its own IDs, so 1@a could mean either."""
        second = clone(self.root, "early")
        with mock.patch.object(tasks_boards, "roots", lambda: [str(second), str(self.repo)]):
            for path in (second, self.repo):
                (path / ".tasks").mkdir()
            (self.repo / ".tasks/1").mkdir()
            (self.repo / ".tasks/1/project.json").touch()
            self.assertEqual(self.receive()[2]["repository"], str(self.repo), "an empty board is in nobody's way")
            (second / ".tasks/1").mkdir()
            (second / ".tasks/1/project.json").touch()
            with self.assertRaisesRegex(Failure, "a has several boards for this repository, in ~/early and ~/game"):
                self.receive()

    def test_a_computer_with_a_master_takes_no_changes(self):
        (self.repo / ".tasks").mkdir()
        with mock.patch.dict(os.environ, REX_TASKS_MASTER="hub"), self.assertRaisesRegex(Failure, "Nothing was changed"):
            self.receive()

    def test_a_lost_answer_says_to_check_the_board(self):
        with mock.patch.object(remote.service, "connect"), \
                mock.patch.object(remote.service, "ask", side_effect=MeshError("Lost connection to mesh.")), \
                self.assertRaisesRegex(remote.Lost, "Check the board before you repeat"):
            remote.exchange("b", {})
        with mock.patch.object(remote.service, "connect") as connect, self.assertRaisesRegex(MeshError, "too large"):
            remote.exchange("b", {"text": "x" * MAX_FRAME})
        connect.assert_not_called()

    def test_a_notice_keeps_its_id_when_it_is_sent_again(self):
        sent = []

        def lost(op, **args):
            sent.append(args["id"])
            raise remote.Lost("gone")
        with mock.patch.object(remote, "ask", lost), mock.patch.object(remote.transport.system, "run") as pane:
            for key in (["board", 1], ["board", 1], ["board", 2]):
                self.assertEqual(remote.notify(BLOCK, "Look", key), "held")
            pane.assert_not_called()
        self.assertEqual((sent[0] == sent[1], sent[1] == sent[2]), (True, False))
        with mock.patch.object(remote, "ask", side_effect=Failure(boards.LIMIT)), \
                mock.patch.object(remote.transport.system, "run") as pane:
            self.assertFalse(remote.notify(BLOCK, "Look"))
            pane.assert_not_called()
        with mock.patch.object(remote, "ask", side_effect=Failure("No agent in this pane is on the mesh.")), \
                mock.patch.object(remote.transport.system, "run") as pane:
            self.assertEqual(remote.notify(BLOCK, "Look"), "held")
            pane.assert_not_called()

    def test_a_wait_goes_on_while_the_board_is_away(self):
        board = mock.Mock(scope={"board": "b"}, reachable=lambda reply: reply)
        board.call.side_effect = [{}, Failure("No route to b." + remote.UNSENT), {"count": 1, "items": [1]}]
        with mock.patch.object(cli, "AGAIN", 0):
            self.assertEqual(cli.wait(board, SimpleNamespace(project=1, timeout=None))["items"], [1])
        board.call.side_effect = [{}, Failure("Unknown item")]
        with self.assertRaisesRegex(Failure, "Unknown item"):
            cli.wait(board, SimpleNamespace(project=1, timeout=None))

    def test_every_item_id_names_its_computer(self):
        event = {"id": 9, "version": 4, "subject_id": 3, "task": {"id": 3, "version": 7},
                 "changes": {"requires": {"after": 8}, "lane": [2, 5], "status": ["todo", "done"], "priority": [0, 1]}}
        self.assertEqual(cli.elsewhere(event, "a"), {
            "id": "9@a", "version": 4, "subject_id": "3@a", "task": {"id": "3@a", "version": 7},
            "changes": {"requires": {"after": "8@a"}, "lane": ["2@a", "5@a"], "status": ["todo", "done"], "priority": [0, 1]}})

    def test_an_old_ssh_name_does_not_redirect_a_board(self):
        (self.root / "config.yaml").write_text("tasks:\n  origin: a\n  boards: {b: b.example}\n")
        args = cli.parser().parse_args(["--board", "b", "api", "ack", "project=1@b", "cursor=34@b", "description=5@c"])
        self.assertEqual(cli.holders(args), {"b"})
        self.assertEqual(args.fields, ["project=1", "cursor=34", "description=5@c"])

    def test_a_big_image_is_asked_in_parts_that_each_fit_a_frame(self):
        sent = []

        def exchange(host, envelope):
            request = envelope["request"]
            sent.append((request["op"], len(json.dumps(envelope))))
            if request["op"] == "attachment":
                return {"name": "n.png", "size": 1_000_000, "mime": "image/png", "data": "QUJD" * 100_000}
            return {"id": 1, "size": 0}
        with mock.patch.object(remote, "exchange", exchange):
            remote.forward("b", BLOCK, "Me", {"op": "attach_image", "id": 3, "name": "a.png", "data": "QUJD" * 500_000,
                                              "directory": str(self.repo)}, True, "")
            asked = list(sent)
            sent.clear()
            result = remote.forward("b", BLOCK, "Me", {"op": "attachment", "artifact": 5, "directory": str(self.repo)}, True, "")
        self.assertEqual([op for op, _ in asked], ["attachment_part"] * 4 + ["attach_image"])
        self.assertEqual([op for op, _ in sent], ["attachment"] * 3)
        self.assertLess(max(size for _, size in asked + sent), 600_000)
        self.assertEqual(result["size"], 1_000_000)
        self.assertEqual(len(result["data"]), 1_200_000)

    def test_a_long_wait_asks_again_until_something_changes(self):
        replies = iter([{"count": 0}, {"count": 0}, {"count": 1, "items": [{"block_id": BLOCK}]}])
        asked = []

        def exchange(host, envelope):
            asked.append(envelope["request"]["timeout"])
            return next(replies)
        with mock.patch.object(remote, "exchange", exchange):
            result = remote.forward("b", BLOCK, "Me", {"op": "wait", "timeout": 20, "directory": str(self.repo)}, True, "")
        self.assertEqual(asked, [6, 6, 6])
        self.assertEqual(result["items"][0]["block_id"], BLOCK + "@b")
        self.assertEqual(result["route"], {"origin": "a", "host": "b", "mesh": True})


if __name__ == "__main__":
    unittest.main()
