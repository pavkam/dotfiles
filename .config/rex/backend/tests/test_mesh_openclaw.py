"""Only Gateway tools, bound to an agent by OpenClaw, may act as standing participants."""
import asyncio
import json
import os
import sys
import tempfile
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_mesh_protocol import Case
from rexbackend import settings
from rexbackend.mesh import MeshError, Refused
from rexbackend.mesh.directory import Directory
from rexbackend.mesh.openclaw import BELL, OpenClaw, gateway_process, live_turn
from rexbackend.mesh.rex import Rex


class Gateway(Case):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.cli = self.path.parent / "openclaw"
        self.config = self.path.parent / "config.yaml"
        self.cli.write_text("#!/bin/sh\nexit 0\n")
        self.cli.chmod(0o700)
        self.settings = {"cli": str(self.cli), "agents": [
            {"id": "main", "name": "assistant", "role": "assistant", "description": "Handle personal requests"},
            {"id": "ops", "name": "ops", "role": "operations", "description": "Repair infrastructure"}]}
        self.save()
        self.start()
        patch = mock.patch("rexbackend.mesh.openclaw.gateway_pid", new=mock.AsyncMock(return_value=123))
        patch.start()
        self.addCleanup(patch.stop)

    def save(self):
        self.config.write_text("\n".join(["mesh:", "  openclaw:", *settings.dump_yaml(self.settings, 4)]) + "\n")

    def start(self):
        self.bridge = OpenClaw.load(self.config)
        self.directory = Directory("here", self.path, self.backend, self.bridge)
        self.store = self.directory.store
        self.addCleanup(self.store.db.close)
        self.store.join(self.source, "fake/101")
        self.directory.network.refresh()

    async def tool(self, actor, op, *, pid=123, session=None, **args):
        return await self.bridge.tool(self.directory, pid, {"agentId": actor,
            "sessionKey": session or f"agent:{actor}:main", "request": {"op": op, **args}})

    async def test_only_the_receiving_agent_can_fetch_a_file(self):
        item = {"kind": "file", "filename": "page.txt", "name": "page", "data": "aGVsbG8="}
        sent = await self.run_as("lead", "send", to="assistant", message="Read this",
                                 content={"attachments": [item]})
        args = {"id": sent["id"], "name": "page"}
        with self.assertRaises(MeshError):
            await self.tool("ops", "attachment", **args)
        self.assertEqual(await self.tool("main", "attachment", **args), {"data": item["data"]})
        self.assertNotIn(item["data"], self.store.sent(self.source["id"], sent["id"])["document"])

    async def test_bound_address_and_reply(self):
        self.assertEqual(self.directory.resolve("assistant")["from"], "openclaw:main")
        with self.assertRaises(MeshError):
            self.directory.resolve("other-main")
        for args in ({"pid": 42}, {"session": "agent:main:main"}, {"agent": "main"}, {"from": "other"}):
            with self.subTest(args=args), self.assertRaises(MeshError):
                await self.tool("ops", "inbox", **args)
        for op in ("leave", "join", "board", "fleet", "stop", "text", "openclaw"):
            with self.subTest(op=op), self.assertRaises(MeshError):
                await self.tool("ops", op)
        with self.assertRaises(MeshError):
            await self.run_as("lead", "inbox", agent="assistant")
        self.assertFalse(Rex().proves("openclaw/0:main", self.callers["lead"]))
        self.assertEqual((await self.tool("main", "whoami"))["address"], "assistant@here")
        r = await self.run_as("lead", "send", to="assistant", message="Question")
        self.assertEqual(await self.tool("ops", "inbox"), [])
        with self.assertRaises(MeshError):
            await self.tool("ops", "ack", ids=[r["id"]])
        self.assertEqual((await self.tool("main", "inbox"))[0]["id"], r["id"])
        await self.tool("main", "ack")
        self.assertEqual((await self.run_as("lead", "receipt", id=r["id"]))["status"], "acknowledged")
        await self.tool("main", "send", to=self.source["address"], message="Answer")
        self.assertEqual((await self.run_as("lead", "inbox"))[0]["from"], "assistant@here")
        with self.assertRaises(Refused):
            await self.tool("ops", "send", to="left@here", message="Question")
        with mock.patch.object(self.store, "pace", return_value=2), self.assertRaises(Refused):
            await self.tool("ops", "send", to="assistant", message="Question")

    async def test_standing_mail_survives_restarts_and_does_not_go_to_rex(self):
        actor = await self.tool("ops", "whoami")
        await self.tool("ops", "channel", name="release", action="create", description="Coordinate release")
        r = await self.run_as("lead", "send", to="ops", message="Question")
        self.clock.move(600)
        self.assertEqual(self.directory.due(), [])
        await self.directory.probe(actor)
        self.start()
        again = await self.tool("ops", "whoami")
        self.assertEqual(actor["id"], again["id"])
        self.assertIn("release", again["channels"])
        self.assertEqual((await self.tool("ops", "inbox"))[0]["id"], r["id"])
        self.config.unlink()
        self.start()
        self.assertEqual(len(self.directory.local()), 1)
        self.assertEqual(self.directory.due(), [])
        self.save()
        self.start()
        self.assertEqual((await self.tool("ops", "inbox"))[0]["id"], r["id"])
        self.clock.move(8 * 86400)
        self.store.prune()
        self.assertEqual(await self.tool("ops", "inbox"), [])

    async def test_one_fixed_notice_no_peer_text_and_backoff_after_a_gateway_restart(self):
        record = self.cli.with_name("args.json")
        self.cli.write_text(f"#!{sys.executable}\nimport json,sys,time\n"
                            f"open({str(record)!r},'w').write(json.dumps([sys.argv[1:],sys.stdin.read()]))\n"
                            "time.sleep(0.1)\nsys.exit(1)\n")
        await self.run_as("lead", "send", to="ops", message="private peer message")
        self.bridge.schedule(self.directory)
        self.bridge.schedule(self.directory)
        self.assertEqual(len(self.bridge.running), 1)
        await asyncio.gather(*self.bridge.running.values())
        argv, line = json.loads(record.read_text())
        self.assertEqual(argv, ["agent", "--agent", "ops", "--session-key", "agent:ops:main", "--message-file", "-", "--json"])
        self.assertEqual(line, BELL)
        self.assertNotIn("private peer message", record.read_text())
        self.assertEqual(self.bridge.status()["agents"]["ops"], "uncertain")
        self.start()
        self.cli.write_text("#!/bin/sh\ncat >/dev/null\nexit 0\n")
        self.clock.move(295)
        self.bridge.schedule(self.directory)
        self.assertFalse(self.bridge.running)
        self.clock.move(5)
        self.bridge.schedule(self.directory)
        self.assertEqual(len(self.bridge.running), 1)
        await asyncio.gather(*self.bridge.running.values())
        self.assertEqual(self.bridge.status()["agents"]["ops"], "completed")
        self.start()
        self.clock.move(1795)
        self.bridge.schedule(self.directory)
        self.assertFalse(self.bridge.running)
        self.clock.move(5)
        self.bridge.schedule(self.directory)
        self.assertEqual(len(self.bridge.running), 1)
        await asyncio.gather(*self.bridge.running.values())
        self.assertEqual(len(await self.tool("ops", "inbox")), 1)
        await self.tool("ops", "ack")
        self.clock.move(86400)
        self.bridge.schedule(self.directory)
        self.assertFalse(self.bridge.running)

    async def test_missing_gateway_does_not_mark_delivery_or_block_other_agents(self):
        with mock.patch("rexbackend.mesh.openclaw.gateway_pid", new=mock.AsyncMock(return_value=None)):
            await self.run_as("lead", "send", to="ops", message="Check a worker")
            self.bridge.schedule(self.directory)
            await asyncio.gather(*self.bridge.running.values())
            self.assertEqual(self.bridge.status()["agents"]["ops"], "unavailable")
            self.assertEqual(len(self.store.wakes_due()), 1)
        self.start()
        self.bridge.schedule(self.directory)
        await asyncio.gather(*self.bridge.running.values())
        self.assertEqual(self.bridge.status()["agents"]["ops"], "completed")
        self.assertFalse(self.store.wakes_due())
        self.assertEqual(len(await self.tool("ops", "inbox")), 1)

    async def test_live_cli_prevents_overlap_after_a_mesh_restart(self):
        actor = await self.tool("ops", "whoami")
        await self.run_as("lead", "send", to="ops", message="Question")
        turn = live_turn(os.getpid())
        if not turn:
            self.skipTest("The Gateway host needs a Linux process table.")
        self.store.waking(actor["id"], turn, 0)
        self.start()
        self.clock.move(600)
        self.bridge.schedule(self.directory)
        self.assertFalse(self.bridge.running)
        self.assertTrue(self.store.wakes_due())

    async def test_bad_config_does_not_break_rex_or_register_partial_list(self):
        for value in ("", " ", "x" * 257):
            self.settings["agents"][1]["description"] = value
            self.save()
            self.start()
            self.assertIn("error", self.bridge.status())
            self.assertEqual(len(self.directory.local()), 1)
            self.assertEqual((await self.run_as("lead", "whoami"))["id"], self.source["id"])

    def test_gateway_is_the_peer_itself_and_not_a_descendant(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for pid, parent, arg in ((40, 39, "gateway"), (41, 40, "gateway"), (42, 41, "gateway"), (43, 40, "other")):
                base = root / str(pid)
                base.mkdir()
                (base / "stat").write_text(f"{pid} (node) S {parent} 1")
                (base / "cmdline").write_bytes(b"node\0/opt/openclaw/dist/index.js\0" + arg.encode() + b"\0")
            self.assertTrue(gateway_process(40, 40, root))
            self.assertTrue(gateway_process(41, 40, root))
            self.assertFalse(gateway_process(42, 40, root))
            self.assertFalse(gateway_process(43, 40, root))
            self.assertFalse(gateway_process(os.getpid(), 40, root))
