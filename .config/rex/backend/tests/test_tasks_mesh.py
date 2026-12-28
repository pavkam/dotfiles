"""One board for agents on two computers: real daemons, clones and stores. Only rex is fake."""
import asyncio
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

from rexbackend.mesh import UNKNOWN, MeshError, Unreachable, boards, new_id  # noqa: E402
from rexbackend.tasks import boards as tasks_boards  # noqa: E402
from rexbackend.tasks import remote, repository  # noqa: E402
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
        (self.root / "menu.yaml").write_text("repositories:\n  paths: []\n")
        self.clones = {"a": clone(self.root, "a/game"), "b": clone(self.root, "b/src", "https://example.com/org/game")}
        self.join("a", "agent-lead")
        self.join("b", "agent-builder")
        self.wait_for(lambda: self.roster("a"), lambda rows: len(rows) == 2)
        self.wait_for(lambda: self.roster("b"), lambda rows: len(rows) == 2)

    def env(self, host, **extra):
        # Every computer has its own state, also for the store that its daemon starts.
        return super().env(host, XDG_STATE_HOME=str(self.root / host / "state"), STORE=str(BACKEND),
                           START_MENU_CONFIG=str(self.root / "menu.yaml"), **extra)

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
        pasted = self.wait_for(lambda: (self.root / "pasted").read_text().splitlines()
                               if (self.root / "pasted").exists() else [], len)
        self.assertEqual([json.loads(row)[0] for row in pasted], [self.pane("a", "agent-stranger").block])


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

    async def test_the_caller_learns_whether_something_can_have_changed(self):
        sent = []

        async def lost(host, doc):
            sent.append(doc["id"])
            raise Unreachable("gone")

        async def earlier(host, doc):
            raise MeshError(UNKNOWN)
        with mock.patch.object(boards, "PATIENCE", 0.8):
            self.assertIn("lost", await self.boards(lost).ask("b", {}))
        self.assertEqual((len(sent) > 1, len(set(sent))), (True, 1))
        self.assertIn("earlier release", (await self.boards(earlier).ask("b", {}))["away"])
        self.assertIn("away", await self.boards().ask("elsewhere", {}))

    async def test_notices_are_limited(self):
        subject = self.boards()
        subject.directory.local = lambda: [{"id": "1", "from": "rex:" + BLOCK}]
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
                                XDG_CONFIG_HOME=tmp.name + "/config", MESH_HOST="a")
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
