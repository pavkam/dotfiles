"""Exercise the stdio entry point for plain ssh panes, the Tasks master and Codex delivery. Boards over mesh are in
backend/tests/test_tasks_mesh.py."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from task_cli import BACKEND, STORE, invoke

BLOCK = "block:12345678-1234-1234-1234-123456789abc"
THREAD = "23456789-1234-1234-1234-123456789abc"


class TransportTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        checkout = self.root / "checkout"
        subprocess.run(["git", "init", "-q", str(checkout)], check=True)
        config = self.root / "config/rex"
        config.mkdir(parents=True)
        (config / "task-boards.json").write_text(json.dumps({"origin": "worker", "boards": {}}))
        self.env = dict(os.environ, XDG_CONFIG_HOME=str(config.parent),
                        XDG_STATE_HOME=str(self.root / "worker"),
                        REX_TASK_REPOSITORY=str(checkout), BACKEND=str(BACKEND),
                        PATH=tmp.name + os.pathsep + os.environ["PATH"])

    def test_protocol_fails_closed(self):
        base = {"protocol": 1, "origin": "worker", "block": BLOCK, "agent": "Peer", "request": {"op": "revision"}}
        for changes in [{"protocol": 99}, {"origin": "-proxy"}, {"block": BLOCK + "@other"},
                        {"request": {"op": "revision", "board": "nested"}}]:
            reply = invoke([*STORE, "--stdio"], dict(base, **changes), env=self.env)
            self.assertIn("error", reply)

    def test_a_pane_without_mesh_gets_its_notice_typed(self):
        receipt = self.root / "notify.json"
        script = self.root / "rex"
        script.write_text("#!/usr/bin/env python3\nimport json, os, sys\n"
                          "with open(os.environ['RECEIPT'], 'w') as out: json.dump([sys.argv[1:], json.load(sys.stdin)], out)\n"
                          "print(os.environ['REPLY'])\n")
        script.chmod(0o700)

        def notify(address, message, reply):
            code = ("import json, sys; sys.path.insert(0, sys.argv[1])\n"
                    "from rexbackend.tasks import remote\n"
                    "print(json.dumps({'queued': remote.notify(sys.argv[2], sys.argv[3])}))")
            env = dict(self.env, RECEIPT=str(receipt), REPLY=reply, MESH_HOME=str(self.root / "mesh"), MESH_HOST="here")
            run = subprocess.run(["python3", "-B", "-c", code, str(BACKEND), address, message], text=True,
                                 capture_output=True, check=True, env=env)
            return json.loads(run.stdout)["queued"]

        message = "Two\nlines ' --literal"
        for address in (BLOCK, BLOCK + "@here"):
            self.assertTrue(notify(address, message, '{"queued":true}'))
            self.assertEqual(json.loads(receipt.read_text()), [
                ["do", "-b", BLOCK, "task_message", "--args", "-", "--json"], {"message": message}])
        self.assertFalse(notify(BLOCK, "Ping", '{"queued":false}'))
        self.assertEqual(notify(BLOCK, "Ping", '{"queued":false,"status":"held"}'), "held")
        receipt.unlink()
        # Another computer is tried again later, and never through a pane here.
        self.assertEqual(notify(BLOCK + "@away", "Ping", '{"queued":true}'), "held")
        self.assertFalse(receipt.exists())

    def test_native_queue_uses_registered_process_and_literal_message(self):
        queue = self.root / "codex"
        log = self.root / "receipt.json"
        queue.write_text("#!/usr/bin/env python3\nimport json, os, sys\n"
                         "open(os.environ['RECEIPT'], 'w').write(json.dumps(sys.argv))\nprint('Queued message abc')\n")
        queue.chmod(0o700)
        env = dict(self.env, RECEIPT=str(log))

        def peer(pid, **request):
            return invoke([*STORE, "--peer", BLOCK, pid, str(queue)], request, env=env)

        with self.assertRaisesRegex(ValueError, "no registered thread"):
            peer("11", message="hello")
        peer("11", thread=THREAD)
        with self.assertRaisesRegex(ValueError, "no registered thread"):
            peer("12", message="old pane")
        self.assertFalse(log.exists())
        body = "--option\n' literal"
        self.assertTrue(peer("11", message=body)["queued"])
        self.assertEqual(json.loads(log.read_text()), [str(queue), "queue", "--thread", THREAD, "--message=" + body])
        queue.write_text("#!/bin/sh\necho 'unknown thread' >&2\nexit 1\n")
        with self.assertRaisesRegex(ValueError, "unknown thread"):
            peer("11", message="hello")



class MasterTests(unittest.TestCase):
    """One master host holds the boards; clones on other hosts route to it."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        # Both simulated hosts share a filesystem. Match the physical Git root
        # even when macOS gives the worker a symlinked temporary directory.
        self.root = Path(tmp.name).resolve()
        git = ["git", "-c", "user.name=Test", "-c", "user.email=user@example.invalid", "-c", "commit.gpgsign=false"]
        self.checkout = self.root / "home/src/game"
        subprocess.run([*git, "init", "-q", str(self.checkout)], check=True)
        subprocess.run([*git, "-C", str(self.checkout), "commit", "--allow-empty", "-qm", "root"], check=True)
        subprocess.run([*git, "-C", str(self.checkout), "remote", "add", "origin", "git@github.com:Org/Game.git"], check=True)
        self.clone = self.root / "home/elsewhere/game"
        subprocess.run([*git, "clone", "-q", str(self.checkout), str(self.clone)], check=True)
        subprocess.run([*git, "-C", str(self.clone), "remote", "set-url", "origin", "https://github.com/Org/Game"], check=True)
        config = self.root / "config/rex"
        config.mkdir(parents=True)
        (config / "task-boards.json").write_text(json.dumps({"origin": "worker", "boards": {}}))
        master = self.root / "master"
        self.env = dict(os.environ, HOME=str(self.root / "home"), XDG_CONFIG_HOME=str(config.parent),
                        XDG_STATE_HOME=str(self.root / "worker"), XDG_DATA_HOME=str(self.root / "worker-data"),
                        REX_TASKS_MASTER="hub", MASTER=str(master), BACKEND=str(BACKEND),
                        PATH=tmp.name + os.pathsep + os.environ["PATH"])
        # The master has its own home (no checkout there), state and data.
        self.ssh = self.root / "ssh"
        self.ssh.write_text('#!/bin/sh\nexport HOME="$MASTER/home" XDG_STATE_HOME="$MASTER/state" '
                            'XDG_DATA_HOME="$MASTER/data"\nunset REX_TASKS_MASTER\nexec python3 -B "$BACKEND" tasks --stdio\n')
        self.ssh.chmod(0o700)

    def cli(self, request, directory=None, viewer=False, check=True):
        request = dict(request, repository=str(directory or self.checkout))
        run = subprocess.run([*STORE, BLOCK, "Worker", *(["--viewer"] if viewer else [])],
                             input=json.dumps(request), capture_output=True, text=True, env=self.env)
        if check:
            self.assertEqual(run.returncode, 0, run.stderr)
            return json.loads(run.stdout)
        return run

    def test_clones_on_other_hosts_share_the_master_board(self):
        project = self.cli({"op": "create", "kind": "project", "title": "Shared"})["id"]
        self.assertFalse((self.checkout / ".tasks").exists(), "the worker's checkout holds no board")
        held = list((self.root / "master/data/rex/tasks/boards").glob("*/.tasks"))
        self.assertEqual(len(held), 1, "the master keeps a board for a repository it has no checkout of")
        listed = self.cli({"op": "list", "kind": "project"}, directory=self.clone)
        self.assertEqual([p["id"] for p in listed["items"]], [project], "a clone elsewhere sees the same board")
        lane = self.cli({"op": "create", "kind": "lane", "parent": project, "title": "Work"})["id"]
        self.cli({"op": "create", "kind": "task", "parent": lane, "title": "Claim me", "status": "todo"})
        self.assertTrue(self.cli({"op": "claim", "project": project, "pane_name": "Builder",
                                  "pane_program": "codex"})["claimed"])
        self.assertFalse(self.cli({"op": "claim", "project": project}, directory=self.clone)["claimed"],
                         "claims conflict across hosts on the master's transaction")
        task = self.cli({"op": "list", "kind": "task", "project": project})["items"][0]
        self.assertEqual(task["owner_block"], BLOCK + "@worker", "the master records the claimer's own host")
        self.assertEqual((task["owner_pane_name"], task["owner_program"]), ("Builder", "codex"))
        route = self.cli({"op": "screen", "tab": "tree"}, viewer=True)["route"]
        self.assertEqual((route["master"], route["host"]), ("hub", "hub"))
        self.assertNotIn("read_only", route)

    def test_a_pane_finds_boards_that_the_master_holds(self):
        home = self.root / "home"
        other = home / "src/other"
        subprocess.run(["git", "init", "-q", str(other)], check=True)
        subprocess.run(["git", "-C", str(other), "remote", "add", "origin", "git@github.com:Org/Other.git"], check=True)

        def screen(block, directory):
            run = subprocess.run([*STORE, block, "Viewer", "--viewer"], capture_output=True, text=True, env=self.env,
                                 input=json.dumps({"op": "screen", "tab": "tree", "locate": True, "directory": str(directory)}))
            self.assertEqual(run.returncode, 0, run.stderr)
            return json.loads(run.stdout)

        self.cli({"op": "create", "kind": "project", "title": "Shared", "directory": str(home)})
        game = str(self.checkout.resolve())
        moved = screen(BLOCK, other)
        self.assertEqual(moved["located"], {"repository": game, "reason": "agent"}, "an empty master board yields to the note")
        self.assertEqual(moved["items"][0]["title"], "Shared")
        stranger = screen(BLOCK[:-1] + "9", other)["located"]
        self.assertEqual((stranger["repository"], stranger["empty"], stranger["others"]), (str(other.resolve()), True, 1))
        run = subprocess.run([*STORE[:-1], "tasks", "--boards", str(other), BLOCK], capture_output=True, text=True, env=self.env)
        self.assertEqual(run.returncode, 0, run.stderr)
        row = json.loads(run.stdout)["items"][0]
        self.assertEqual((row["repository"], row["host"], row["active"], row["agent"]), (game, "hub", True, True))
        self.assertNotIn("projects", row, "the count is unknown here")
        self.cli({"op": "create", "kind": "project", "title": "Own", "directory": str(other)}, directory=other)
        self.assertEqual(screen(BLOCK[:-1] + "9", other)["located"]["reason"], "folder")

    def test_unreachable_master_is_read_only_and_never_writes_locally(self):
        self.cli({"op": "create", "kind": "project", "title": "Synced"})
        # What ssh itself says goes to its own log, never to stderr.
        self.ssh.write_text('#!/bin/sh\n[ "$1" = -E ] || exit 9\n'
                            'echo "ssh: connect to host hub port 22: Connection refused" >> "$2"\nexit 255\n')
        screen = self.cli({"op": "screen", "tab": "tree"}, viewer=True)
        self.assertTrue(screen["read_only"])
        self.assertTrue(screen["route"]["read_only"])
        self.assertRegex(screen["route"]["last_sync"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
        failed = self.cli({"op": "create", "kind": "project", "title": "Lost"}, check=False)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn("unreachable; nothing was changed", failed.stderr)
        # A connection that ends without a word may have delivered the write.
        self.ssh.write_text("#!/bin/sh\nexit 255\n")
        failed = self.cli({"op": "create", "kind": "project", "title": "Lost"}, check=False)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn("Check the board before you repeat a change", failed.stderr)
        self.assertFalse((self.checkout / ".tasks").exists(), "a failed write never creates a local board")

    def test_master_itself_and_path_boards_stay_local(self):
        local = dict(self.env, REX_TASKS_MASTER="self")
        run = subprocess.run([*STORE, BLOCK, "Worker"], capture_output=True, text=True, env=local,
                             input=json.dumps({"op": "create", "kind": "project", "title": "Here",
                                               "repository": str(self.checkout)}))
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertTrue((self.checkout / ".tasks").exists())
        plain = self.root / "home/notes"
        plain.mkdir()
        self.cli({"op": "create", "kind": "project", "title": "Folder"}, directory=plain)
        self.assertTrue((plain / ".tasks").exists(), "a folder without git keeps its own board")

    def test_protocol_three_needs_an_identity_and_two_still_works(self):
        base = {"origin": "worker", "block": BLOCK, "agent": "Peer",
                "request": {"op": "revision", "repository": str(self.checkout)}}
        master_env = dict(self.env, XDG_STATE_HOME=str(self.root / "m2"))
        self.assertIn("error", invoke([*STORE, "--stdio"], dict(base, protocol=3), env=master_env))
        self.assertEqual(invoke([*STORE, "--stdio"], dict(base, protocol=2), env=master_env)["protocol"], 2)

if __name__ == "__main__":
    unittest.main()
