"""Exercise the public worker CLI, the authority's stdio entry point and peer delivery."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

PLUGIN = Path(__file__).resolve().parents[1] / "plugins/tasks"
sys.path.insert(0, str(PLUGIN))
import peer
import transport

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
        (config / "task-boards.json").write_text(json.dumps({"origin": "worker", "boards": {"team": "hub"}}))
        self.env = dict(os.environ, XDG_CONFIG_HOME=str(config.parent),
                        XDG_STATE_HOME=str(self.root / "worker"), AUTHORITY=str(self.root / "hub"),
                        REX_TASK_REPOSITORY=str(checkout), STORE=str(PLUGIN / "store.py"), PYTHON=sys.executable,
                        PATH=tmp.name + os.pathsep + os.environ["PATH"])
        # Exercise both actual entry points with independent state directories.
        ssh = self.root / "ssh"
        ssh.write_text('#!/bin/sh\nexport XDG_STATE_HOME="$AUTHORITY"\nexec "$PYTHON" "$STORE" --stdio\n')
        ssh.chmod(0o700)

    def cli(self, request, remote=True, check=True, viewer=False):
        env = self.env if remote else dict(self.env, XDG_STATE_HOME=self.env["AUTHORITY"])
        result = subprocess.run([sys.executable, str(PLUGIN / "store.py"), BLOCK, "Worker", *(["--viewer"] if viewer else [])],
                                input=json.dumps(request), capture_output=True, text=True, env=env)
        if check:
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)
        return result

    def test_viewer_route_uses_resolved_hosts(self):
        request = {"op": "screen", "tab": "tree", "board": "team"}
        self.assertEqual(self.cli(request, viewer=True)["route"], {"origin": "worker", "host": "hub"})
        self.assertNotIn("route", self.cli(request))
        local = self.cli({"op": "screen", "tab": "tree"}, viewer=True)["route"]
        self.assertTrue(local["origin"])
        self.assertNotIn("host", local)

    def test_shared_state_contacts_and_independent_inboxes(self):
        def worker(op, **request):
            return self.cli(dict(op=op, board="team", **request))

        p = self.cli({"op": "create", "kind": "project", "title": "Hub"}, False)["id"]
        lane = worker("create", kind="lane", parent=p, title="From worker")["id"]
        worker("watch", id=p)
        self.cli({"op": "watch", "id": p}, False)
        t = worker("create", kind="task", parent=lane, title="quotes ' and $ stay literal", status="todo")["id"]
        self.assertEqual(worker("get", id=t)["block_id"], BLOCK + "@worker")
        claimed = worker("claim", project=p, pane_name="⠴ Worker title")["task"]
        self.assertEqual((claimed["owner_block"], claimed["owner_pane_name"]), (BLOCK + "@worker", "Worker title"))
        self.assertFalse(self.cli({"op": "claim", "project": p}, False)["claimed"])
        updated = self.cli({"op": "update", "id": t, "status": "done"}, False)
        self.assertEqual(updated["block_id"], BLOCK)
        self.assertEqual(worker("get", id=t)["block_id"], BLOCK + "@hub")
        contributions = worker("timeline", id=t)["items"]
        completed = next(e for e in contributions if e["category"] == "finish")
        self.assertEqual(completed["block_id"], BLOCK + "@hub")
        self.assertEqual(completed["task_owner"]["block_id"], BLOCK + "@worker")
        self.assertEqual(completed["task_owner"]["pane_name"], "Worker title")
        from_hub = worker("screen", id=t, tab="timeline", actor_event=completed["id"])
        self.assertEqual({e["block_id"] for e in from_hub["items"]}, {BLOCK + "@hub"})
        self.assertEqual(worker("screen", id=t, tab="details")["item"]["owner_block"], BLOCK + "@worker")
        events = worker("wait", timeout=0)["items"]
        worker("ack", cursor=events[-1]["id"])
        self.assertEqual(worker("inbox")["count"], 0)
        self.assertGreater(self.cli({"op": "inbox"}, False)["count"], 0)
        self.assertFalse((self.root / "worker").exists())

    def test_route_and_protocol_fail_closed(self):
        for board in ["missing", "-bad", "hub;echo", None]:
            self.assertNotEqual(self.cli({"board": board, "op": "revision"}, check=False).returncode, 0)
        self.assertFalse((self.root / "worker").exists())
        self.assertFalse((self.root / "hub").exists())
        config = self.root / "config/rex/task-boards.json"
        settings = json.loads(config.read_text())
        config.write_text(json.dumps(dict(settings, ssh_config="relative/path")))
        rejected = self.cli({"op": "revision", "board": "team"}, check=False)
        self.assertIn("ssh_config", rejected.stderr)
        config.write_text(json.dumps(settings))
        base = {"protocol": 1, "origin": "worker", "block": BLOCK, "agent": "Peer", "request": {"op": "revision"}}
        for changes in [{"protocol": 99}, {"origin": "-proxy"}, {"block": BLOCK + "@other"},
                        {"request": {"op": "revision", "board": "nested"}}]:
            with self.assertRaises(ValueError):
                transport.receive(dict(base, **changes))
        (self.root / "ssh").write_text("#!/bin/sh\nexit 255\n")
        failed = self.cli({"op": "create", "kind": "project", "title": "never local", "board": "team"}, check=False)
        self.assertIn("before retrying a write", failed.stderr)
        self.assertFalse((self.root / "worker").exists())

    def test_native_queue_uses_registered_process_and_literal_message(self):
        with patch.dict(os.environ, XDG_STATE_HOME=str(self.root)), patch("peer.subprocess.run") as queue:
            with self.assertRaisesRegex(ValueError, "no registered thread"):
                peer.run(BLOCK, "11", {"message": "hello"})
            peer.run(BLOCK, "11", {"thread": THREAD})
            with self.assertRaisesRegex(ValueError, "no registered thread"):
                peer.run(BLOCK, "12", {"message": "old pane"})
            queue.assert_not_called()
            queue.return_value = subprocess.CompletedProcess([], 0, "Queued message abc", "")
            body = "--option\n' literal"
            reply = peer.run(BLOCK, "11", {"message": body}, "/example/bin/codex")
            self.assertTrue(reply["queued"])
            self.assertEqual(queue.call_args.args[0], ["/example/bin/codex", "queue", "--thread", THREAD, "--message=" + body])
            queue.return_value = subprocess.CompletedProcess([], 1, "", "unknown thread")
            with self.assertRaisesRegex(ValueError, "unknown thread"):
                peer.run(BLOCK, "11", {"message": "hello"})
