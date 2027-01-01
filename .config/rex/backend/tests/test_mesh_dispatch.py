"""The local and remote controls for starting a worker are distinct from the routed peer protocol."""
import asyncio
import io
import json
import os
import sys
import tempfile
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_mesh_protocol import Case
from rexbackend.mesh import MeshError, UNKNOWN
from rexbackend.mesh.cli import parse
from rexbackend.mesh.directory import Directory
from rexbackend.mesh.identity import Caller


BLOCK = "block:12345678-2222-4333-8444-666666666666"
SESSION = "session:12345678-2222-4333-8444-666666666666"
WINDOW = "window:12345678-2222-4333-8444-666666666666"
CREATED = {"block_ids": [BLOCK], "window_id": WINDOW}
PURPOSE = "Resolve search issues"
BRIEF = "--settings bad; touch something\nDo the requested work."


class Dispatch(Case):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.repo = self.root / "example"
        (self.repo / ".git").mkdir(parents=True)
        self.args = dict(host="here", workspace="search-fix", harness="claude", cwd=str(self.repo), description=PURPOSE,
                         brief=BRIEF, id="case-17", role="lead")
        self.runs = []
        self.sessions = []
        self.windows = []
        self.worker = {"name": "codex", "pid": 41}
        self.backend.run = self.rex
        self.backend.direct = mock.AsyncMock()
        self.patch(mock.patch.dict(os.environ, MESH_MACHINE='{}'))
        self.patch(mock.patch("rexbackend.mesh.workers.shutil.which", side_effect=lambda h: "/bin/" + h))

    def patch(self, patch):
        patch.start()
        self.addCleanup(patch.stop)

    async def rex(self, *args, **kwargs):
        self.runs.append(args)
        if args[:2] == ("ls", "--json"):
            return {"sessions": self.sessions}
        if args[:2] == ("session", "inspect"):
            return {"windows": self.windows}
        if args[0] == "new":
            return {"session_id": SESSION, "initial_windows": [CREATED]}
        if args[:2] == ("window", "new"):
            return CREATED
        if args[:2] == ("block", "rename"):
            return None
        if args[:2] == ("block", "call"):
            if args[-1] == "program_status":
                return {"records": [{"effective_app": "codex", "state": "working", "private": "omitted",
                                     "owner": {"name": "codex", "pid": 41}}]}
            return {"last_exit": None, "foreground": self.worker}
        if args == ("api", "call", "server.status"):
            return {"pid": 42}
        raise AssertionError(args)

    async def spawn(self, **args):
        return await self.run_as("lead", "spawn", **{**self.args, **args})

    def test_cli_and_stdin_brief(self):
        argv = ["spawn", "here", "--workspace", "search-fix", "--cwd", str(self.repo), "--harness", "claude",
                "--description", PURPOSE, "--id", "case-17", "--brief", "-"]
        with mock.patch("sys.stdin", io.StringIO(BRIEF)):
            options, _ = parse(argv)
        self.assertEqual(options["brief"], BRIEF)
        self.assertEqual(options["role"], "lead")

    async def test_no_spoofing_or_launch_from_ordinary_mail(self):
        with self.assertRaisesRegex(MeshError, "not joined"):
            await self.directory.command({"op": "spawn", **self.args}, Caller())
        for op in ("spawn", "dispatch", "brief", "inspect"):
            with self.assertRaisesRegex(MeshError, UNKNOWN):
                await self.directory.receive("peer", {"op": op, **self.args})
        with self.assertRaisesRegex(MeshError, "Rex"):
            await self.directory.dispatch.accept({"request": self.args}, 41)
        self.assertFalse(any(args[0] == "new" for args in self.runs))

    async def test_remote_spawn_switch_keeps_local_project_checks(self):
        for settings in ('{"remote_spawn":false}', '{"remote_spawn":true}'):
            with self.subTest(settings=settings), mock.patch.dict(os.environ, MESH_MACHINE=settings):
                self.assertEqual((await self.spawn(dry_run=True))["status"], "ready")
        for settings in ('{"remote_spawn":"false"}', '{"remote_spawn":true,"spawn":false}',
                         '{"remote_spawn":false,"deny_projects":["search-fix"]}',
                         '{"remote_spawn":false,"allow_projects":["elsewhere"]}'):
            with self.subTest(settings=settings), mock.patch.dict(os.environ, MESH_MACHINE=settings):
                with self.assertRaisesRegex(MeshError, "policy"):
                    await self.spawn(dry_run=True)

    async def test_workspace_policy_checks_real_checkout_and_malformed_argv(self):
        link = self.root / "alias"
        link.symlink_to(self.repo)
        for settings in ('{"spawn":false}', 'not json', '{"deny_projects":["EXAMPLE"]}',
                         '{"allow_projects":["alias"]}', '{"deny_projects":["search-fix"]}'):
            with self.subTest(settings=settings), mock.patch.dict(os.environ, MESH_MACHINE=settings):
                with self.assertRaisesRegex(MeshError, "policy"):
                    await self.spawn(cwd=str(link))
        for bad in ({"description": ""}, {"brief": ""}, {"harness": "other"}, {"workspace": "-s"},
                    {"role": "--login"}, {"cwd": "./bad"}, {"cwd": str(self.root / "missing")},
                    {"cwd": str(self.root)}, {"id": "../"}, {"dry_run": "false"}):
            with self.subTest(bad=bad), self.assertRaises(MeshError):
                await self.spawn(**bad)
        self.assertFalse(self.runs)

    async def test_bare_repository_worktree_keeps_the_repository_policy(self):
        repo = self.root / "example.git/worktrees/alternate"
        repo.mkdir(parents=True)
        worktree = self.root / "alternate"
        worktree.mkdir()
        (worktree / ".git").write_text(f"gitdir: {repo}\n")
        with mock.patch.dict(os.environ, MESH_MACHINE='{"deny_projects":["example"]}'):
            with self.assertRaisesRegex(MeshError, "policy"):
                await self.spawn(cwd=str(worktree))
        with mock.patch.dict(os.environ, MESH_MACHINE='{"deny_projects":["example.git"]}'):
            with self.assertRaisesRegex(MeshError, "policy"):
                await self.spawn(cwd=str(worktree))

    async def test_launch_is_once_and_only_the_assigned_pane_can_read_the_brief(self):
        first, again = await asyncio.gather(self.spawn(), self.spawn())
        self.assertEqual(first["block_id"], BLOCK)
        self.assertEqual(again["block_id"], BLOCK)
        self.assertEqual(first["status"], "created")
        created, = [args for args in self.runs if args[0] == "new"]
        self.assertIn("Search Fix (Lead)", created)
        self.assertIn("MESH_DESCRIPTION=" + PURPOSE, created)
        self.assertNotIn(BRIEF, str(self.runs))
        self.assertIn("mesh brief " + first["id"], created[-1])
        self.assertIn(("block", "rename", "-s", SESSION, BLOCK, "search-fix-lead"), self.runs)
        with self.assertRaisesRegex(MeshError, "another"):
            await self.run_as("worker", "brief", id=first["id"])
        worker = {**self.target, "from": "rex:" + BLOCK}
        self.store.join(worker, self.directory.owner(self.target))
        self.directory.network.refresh()
        info = await self.run_as("worker", "brief", id=first["id"])
        self.assertEqual((info["from"], info["brief"]), (self.source["address"], BRIEF))
        with self.assertRaisesRegex(MeshError, "another request"):
            await self.spawn(brief="different")
        self.assertEqual((await self.spawn())["status"], "joined")

    async def test_existing_session_dry_run_and_duplicate_guard(self):
        self.sessions = [{"label": "search-fix", "session_id": SESSION}]
        plan = await self.spawn(dry_run=True)
        self.assertEqual(plan["status"], "ready")
        self.assertFalse(any(a[:2] == ("window", "new") for a in self.runs))
        self.windows = [{"label": "Search Fix (Lead)", "layers": []}]
        with self.assertRaisesRegex(MeshError, "already"):
            await self.spawn()
        self.windows = []
        await self.spawn(harness="codex")
        launched, = [args for args in self.runs if args[:2] == ("window", "new")]
        self.assertIn("--focus=false", launched)
        self.assertIn(SESSION, launched)
        self.assertIn("/bin/codex", launched)
        with self.assertRaisesRegex(MeshError, "already"):
            await self.spawn(id="different")

    async def test_failed_or_uncertain_launch_does_not_duplicate_after_restart(self):
        async def lost(*args, **kwargs):
            if args[0] == "new":
                raise MeshError("timed out")
            return await self.rex(*args, **kwargs)
        self.backend.run = lost
        one = Directory("here", self.path, self.backend)
        self.addCleanup(one.store.db.close)
        owner = self.directory.owner(self.source)
        one.store.join(self.source, owner)
        one.network.refresh()
        cmd = {"op": "spawn", **self.args}
        result = await one.command(cmd, self.callers["lead"])
        self.assertEqual(result["status"], "uncertain")
        self.backend.run = self.rex
        two = Directory("here", self.path, self.backend)
        self.addCleanup(two.store.db.close)
        repeated = await two.command(cmd, self.callers["lead"])
        self.assertEqual(repeated["status"], "uncertain")
        self.assertFalse(any(args[0] == "new" for args in self.runs))

    async def test_find_unregistered_workers_without_reading_their_screen(self):
        self.sessions = [{"label": "search-fix", "session_id": SESSION}]
        self.windows = [{"window_id": WINDOW, "label": "Search Fix (Lead)", "layers": [{"blocks": [
            {"label": "lead", "block_id": BLOCK, "flavor": "com.superlogical.terminal.shell"}]}]}]
        info = await self.run_as("lead", "inspect", host="here")
        agent, = info["workers"]
        self.assertEqual((agent["harness"], agent["state"], agent["block_id"]), ("codex", "working", BLOCK))
        self.assertIsNone(agent["address"])
        self.assertNotIn("omitted", json.dumps(info))
        self.assertFalse(any("capture" in args for args in self.runs))
        self.worker = {"name": "zsh", "pid": 43}
        self.assertFalse((await self.run_as("lead", "inspect", host="here"))["workers"])

    async def test_direct_rex_proof_is_one_use_and_bound_to_the_actual_request(self):
        target = Directory("remote", ":memory:", self.backend)
        self.addCleanup(target.store.db.close)
        origin = self.directory
        origin.network.table["remote"] = (("here", "remote"), [])
        origin.network.learned["mac"] = "remote"
        origin.network.diallers["mac"] = ("Mac", None)
        target.network.table["here"] = (("remote", "here"), [self.source])
        target.update([self.source], {"remote", "here"})

        async def confirm(host, data):
            self.assertEqual(host, "here")
            return await origin.receive("remote", data)
        target.network.call = confirm

        async def relay(label, doc):
            self.assertEqual(label, "Mac")
            wrong = {**doc, "request": {**doc["request"], "cwd": "/other"}}
            with self.assertRaisesRegex(MeshError, "verified"):
                await target.dispatch.accept(wrong, 42)
            result = await target.dispatch.accept(doc, 42)
            with self.assertRaisesRegex(MeshError, "verified"):
                await target.dispatch.accept(doc, 42)
            return result
        self.backend.direct = relay
        result = await self.spawn(host="remote", dry_run=True)
        self.assertEqual(result["host"], "remote")
        with mock.patch.dict(os.environ, MESH_MACHINE='{"remote_spawn":false}'):
            with self.assertRaisesRegex(MeshError, "policy"):
                await self.spawn(host="remote", local=True, dry_run=True)
            self.assertEqual((await self.spawn(dry_run=True))["status"], "ready")
        with self.assertRaisesRegex(MeshError, "Rex"):
            await self.spawn(host="other")

    async def test_receipt_expires_without_changing_the_roster(self):
        await self.spawn()
        self.clock.move(2 * 86400)
        self.store.prune()
        self.assertNotIn("brief", self.store.launches()[0])
        self.clock.move(6 * 86400)
        self.store.prune()
        self.assertFalse(self.store.launches())
        self.assertEqual(len(self.directory.local()), 2)
