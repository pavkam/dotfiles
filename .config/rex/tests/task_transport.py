"""Exercise the public worker CLI, the authority's stdio entry point and peer delivery."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from task_cli import PLUGIN, STORE, invoke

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
                        REX_TASK_REPOSITORY=str(checkout), STORE=str(PLUGIN / "store.lua"),
                        PATH=tmp.name + os.pathsep + os.environ["PATH"])
        # Exercise both actual entry points with independent state directories.
        ssh = self.root / "ssh"
        ssh.write_text('#!/bin/sh\nexport XDG_STATE_HOME="$AUTHORITY"\nexec lua "$STORE" --stdio\n')
        ssh.chmod(0o700)

    def cli(self, request, remote=True, check=True, viewer=False):
        env = self.env if remote else dict(self.env, XDG_STATE_HOME=self.env["AUTHORITY"])
        result = subprocess.run([*STORE, BLOCK, "Worker", *(["--viewer"] if viewer else [])],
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
            reply = invoke([*STORE, "--stdio"], dict(base, **changes), env=self.env)
            self.assertIn("error", reply)
        (self.root / "ssh").write_text("#!/bin/sh\nexit 255\n")
        failed = self.cli({"op": "create", "kind": "project", "title": "never local", "board": "team"}, check=False)
        self.assertIn("before retrying a write", failed.stderr)
        self.assertFalse((self.root / "worker").exists())

    def test_reminder_uses_configured_ssh_and_checks_queue_receipt(self):
        config = self.root / "config/rex/task-boards.json"
        config.write_text(json.dumps(dict(origin="worker", boards={}, ssh_config="/config/ssh")))
        receipt = self.root / "notify.json"
        stub = ("#!/usr/bin/env python3\nimport json, os, sys\n"
                "with open(os.environ['RECEIPT'], 'w') as out: json.dump([sys.argv[1:], json.load(sys.stdin)], out)\n"
                "print(os.environ['REPLY'])\n")
        for command in ("ssh", "rex"):
            script = self.root / command
            script.write_text(stub)
            script.chmod(0o700)

        def notify(address, message, reply):
            code = ('package.path=arg[1].."/?.lua;"..package.path; '
                    'require("system").cli(function() return {queued=require("transport").notify(arg[2],arg[3])} end)')
            run = subprocess.run(["lua", "-", str(PLUGIN), address, message], input=code, text=True,
                                 capture_output=True, check=True, env=dict(self.env, RECEIPT=str(receipt), REPLY=reply))
            return json.loads(run.stdout)["queued"]

        message = "Two\nlines ' --literal"
        self.assertTrue(notify(BLOCK + "@worker", message, '{"queued":true}'))
        argv, payload = json.loads(receipt.read_text())
        self.assertEqual(argv[:4], ["-F", "/config/ssh", "-T", "-o"])
        self.assertEqual(argv[-2], "worker")
        self.assertIn("rex do -b " + BLOCK + " task_message --args - --json", argv[-1])
        self.assertEqual(payload, {"message": message})
        self.assertFalse(notify(BLOCK, "Ping", '{"queued":false}'))
        receipt.unlink()
        self.assertFalse(notify(BLOCK + "@-invalid", "Ping", '{"queued":true}'))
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


if __name__ == "__main__":
    unittest.main()
