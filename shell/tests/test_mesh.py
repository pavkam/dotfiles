"""Exercise the CLI, including full duplex SSH pipes and independent daemon state."""
import asyncio
import concurrent.futures
import io
import json
import os
import signal
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

SHELL = Path(__file__).resolve().parents[1]
MESH = SHELL / "mesh.py"
sys.path.insert(0, str(SHELL))

from meshlib import MAX_CHANNELS, MeshError, Unreachable, destinations, new_id
from meshlib.directory import Directory, ROUTE_GRACE
from meshlib.network import HEARTBEAT, Link, path_of
from meshlib.store import RETRY_FOR, Store

BLOCK = "block:11111111-2222-4333-8444-555555555555"
THREAD = "11111111-2222-4333-8444-666666666666"
ALICE = "alice-" + BLOCK[6:]
PLAN = "Use this channel to plan the release"


class Cluster(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.nodes = set()
        self.addCleanup(self.shutdown)
        # Replace just the SSH executable. The client, remote bridge, daemons,
        # socket locks, framing and all routing run in separate real processes.
        self.executable("ssh", """
import os, sys, time
from pathlib import Path
assert '-T' in sys.argv and 'BatchMode=yes' in sys.argv
assert 'StrictHostKeyChecking=yes' in sys.argv
assert sys.argv[-1] == 'exec "$HOME/.local/bin/mesh" bridge', sys.argv
node = sys.argv[-2]
root = Path(os.environ["HOME"])
with (root / "dials").open("a") as out:
    print(os.environ["MESH_HOST"], node, os.getpid(), file=out)
if (root / "race").exists():
    deadline = time.monotonic() + 5
    while len((root / "dials").read_text().splitlines()) < 2 and time.monotonic() < deadline:
        time.sleep(0.02)
if (not (root / node).is_dir() or (root / (node + ".down")).exists()
        or (root / (os.environ["MESH_HOST"] + "-" + node + ".down")).exists()):
    sys.exit(255)
os.environ.update(MESH_HOST=node, MESH_HOME=str(root / node),
                  MESH_SSH_HOSTS=(root / node / "peers").read_text())
os.execl(sys.executable, sys.executable, (root / node / "script").read_text(), "bridge")
""")

    def executable(self, name, contents):
        path = self.root / name
        path.write_text("#!" + sys.executable + "\n" + contents)
        path.chmod(0o700)

    def node(self, name, peers="", script=MESH):
        self.nodes.add(name)
        (self.root / name).mkdir(mode=0o700, exist_ok=True)
        (self.root / name / "peers").write_text(peers)
        (self.root / name / "script").write_text(str(script))

    def script(self, name):
        return (self.root / name / "script").read_text()

    def env(self, name):
        return dict(HOME=str(self.root), MESH_HOST=name, MESH_HOME=str(self.root / name),
                    MESH_SSH_HOSTS=(self.root / name / "peers").read_text(),
                    PATH=str(self.root) + os.pathsep + os.environ["PATH"], PYTHONDONTWRITEBYTECODE="1")

    def run_mesh(self, host, *args, error=False):
        result = subprocess.run([sys.executable, self.script(host), *args, "--json"], env=self.env(host),
                                capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode != 0, error, (host, args, result.stdout, result.stderr))
        try:
            return json.loads(result.stdout)
        except ValueError:
            self.fail((args, result.stdout, result.stderr))

    def shutdown(self):
        for name in sorted(self.nodes, reverse=True):
            subprocess.run([sys.executable, self.script(name), "stop"], env=self.env(name),
                           capture_output=True, timeout=8)

    def join(self, host, agent, *args, endpoint="inbox"):
        return self.run_mesh(host, "join", "--agent", agent, "--role", "specialist",
                             "--from", endpoint, "--description", "tests", "--workspace", "feature", *args)

    def wait_for(self, read, condition, seconds=10):
        deadline = time.monotonic() + seconds
        last = read()
        while not condition(last) and time.monotonic() < deadline:
            time.sleep(0.1)
            last = read()
        self.assertTrue(condition(last), last)
        return last

    def roster(self, host):
        return {r["address"] for r in self.run_mesh(host, "list")}

    def inbox(self, host, agent):
        return self.run_mesh(host, "inbox", "--agent", agent)

    def channel(self, host, agent, action, *args, error=False):
        return self.run_mesh(host, "channel", action, *args, "--agent", agent, error=error)

    def in_channel(self, host, channel, *agents):
        """Wait until a host sees exactly these agents in a channel. Without any, the channel is gone."""
        def read():
            return [r["agents"] for r in self.run_mesh(host, "channels") if r["id"] == channel]
        self.wait_for(read, lambda rows: rows == ([sorted(agents)] if agents else []))


class Commands(Cluster):
    def test_isolated_join_relay_reply_and_ack(self):
        for host, peers in (("a", ""), ("c", ""), ("b", "a, c")):
            self.node(host, peers)
        self.join("a", "writer")
        self.join("c", "reader")
        self.assertEqual(self.roster("a"), {"writer@a"})
        self.run_mesh("b", "start")
        self.wait_for(lambda: self.roster("a"), lambda rows: "reader@c" in rows)
        self.wait_for(lambda: self.roster("c"), lambda rows: "writer@a" in rows)
        self.assertEqual(self.run_mesh("a", "routes")["c"], ["a", "b", "c"])
        self.wait_for(lambda: self.run_mesh("b", "status")["roster_acks"], lambda a: a == {"a": True, "c": True})
        self.assertEqual(self.inbox("a", "writer"), [])  # General has no presence notices.
        receipt = self.run_mesh("a", "send", "reader", "ready", "--agent", "writer")
        self.assertEqual(receipt["status"], "received")
        mail = self.inbox("c", "reader")[-1]
        self.assertEqual((mail["from"], mail["message"], mail["id"]), ("writer@a", "ready", receipt["id"]))
        self.run_mesh("c", "ack", mail["id"], "--agent", "reader")
        self.assertEqual(self.run_mesh("a", "receipt", mail["id"], "--agent", "writer")["status"], "acknowledged")
        self.run_mesh("c", "send", "--agent", "reader", "--to", "writer@a", "--message", "done")
        self.assertEqual(self.inbox("a", "writer")[-1]["message"], "done")
        self.run_mesh("c", "send", "--agent", "reader", "--to", "writer", "positional body")
        self.assertEqual(self.inbox("a", "writer")[-1]["message"], "positional body")
        dials = [row.split()[:2] for row in (self.root / "dials").read_text().splitlines()]
        self.assertCountEqual(dials, [["b", "a"], ["b", "c"]])
        self.run_mesh("a", "leave", "--agent", "writer")
        self.wait_for(lambda: self.roster("c"), lambda rows: "writer@a" not in rows)
        self.assertEqual({row["kind"] for row in self.inbox("c", "reader")}, {"message"})

    def test_channels_across_three_linked_hosts(self):
        for host, peers in (("a", ""), ("c", ""), ("b", "a c")):
            self.node(host, peers)
        joined = self.join("a", "lead")
        self.assertEqual(joined["channels"], ["general"])
        self.assertEqual([(r["id"], r["members"]) for r in joined["available"]], [("general", 1)])
        self.join("b", "relay")
        self.join("c", "writer")
        self.join("c", "bystander")
        everyone = ("lead@a", "relay@b", "writer@c", "bystander@c")
        for host in "abc":
            self.in_channel(host, "general", *everyone)
        self.assertIn("description", self.channel("a", "lead", "create", "release", error=True)["error"])
        for blank in ("", "  "):
            self.channel("a", "lead", "create", "release", blank, error=True)
        self.assertEqual(self.channel("a", "lead", "create", "release", PLAN),
                         {"id": "release", "description": PLAN, "agents": ["lead@a"]})
        self.in_channel("c", "release", "lead@a")
        self.assertIn("already exists", self.channel("c", "writer", "create", "release", "Other", error=True)["error"])
        self.assertIn("No channel", self.channel("c", "writer", "join", "missing", error=True)["error"])
        self.assertIn("Join release", self.run_mesh("c", "broadcast", "hi", "--channel", "release",
                                                    "--agent", "writer", error=True)["error"])
        self.assertEqual(self.channel("c", "writer", "join", "release")["description"], PLAN)
        self.channel("c", "writer", "join", "release")  # Joining again changes nothing.
        self.in_channel("a", "release", "lead@a", "writer@c")
        self.assertEqual([r["address"] for r in self.run_mesh("a", "list", "--channel", "release")],
                         ["lead@a", "writer@c"])

        sent = self.run_mesh("a", "broadcast", "Freeze", "--channel", "release", "--agent", "lead")
        self.assertEqual([(r["to"], r["status"]) for r in sent], [("writer@c", "received")])
        sent = self.run_mesh("a", "broadcast", "Hello all", "--agent", "lead")
        self.assertCountEqual([r["to"] for r in sent], [a for a in everyone if a != "lead@a"])
        def seen(host, agent):
            return [(r["kind"], r["channel"], r["message"]) for r in self.inbox(host, agent)]
        self.assertEqual(seen("c", "writer"), [("message", "release", "Freeze"), ("message", "general", "Hello all")])
        self.assertEqual(seen("c", "bystander"), [("message", "general", "Hello all")])
        self.assertEqual([(r["kind"], r["channel"], r["from"]) for r in self.inbox("a", "lead")],
                         [("join", "release", "writer@c")])

        # Channels survive a rejoin and a restart.
        self.join("a", "lead", "--workspace", "other")
        self.run_mesh("c", "stop")
        self.run_mesh("c", "start")
        self.in_channel("a", "release", "lead@a", "writer@c")
        self.assertIn("general", self.channel("a", "lead", "leave", "general", error=True)["error"])
        self.channel("c", "writer", "leave", "release")
        self.in_channel("a", "release", "lead@a")
        self.assertEqual([r["kind"] for r in self.inbox("a", "lead")], ["join", "leave"])
        self.channel("a", "lead", "leave", "release")
        for host in "abc":
            self.in_channel(host, "release")
            self.in_channel(host, "general", *everyone)

    def test_channel_posts_reach_a_member_after_its_host_returns_in_order(self):
        self.node("a", "b")
        self.node("b")
        self.join("b", "writer")
        self.join("a", "lead")
        self.channel("a", "lead", "create", "release", PLAN)
        self.in_channel("b", "release", "lead@a")
        self.channel("b", "writer", "join", "release")
        self.in_channel("a", "release", "lead@a", "writer@b")
        self.run_mesh("b", "stop")
        self.in_channel("a", "release", "lead@a")
        posts = ["one", "two", "three"]
        for post in posts:
            sent, = self.run_mesh("a", "broadcast", post, "--channel", "release", "--agent", "lead", error=True)
            self.assertEqual((sent["to"], sent["status"]), ("writer@b", "pending"))
            self.assertIn("No route", sent["error"])
        self.run_mesh("b", "start")
        rows = self.wait_for(lambda: [r for r in self.inbox("b", "writer") if r["kind"] == "message"],
                             lambda rows: len(rows) == 3, 20)
        self.assertEqual([r["message"] for r in rows], posts)

    def test_single_daemon_and_persistent_local_roster(self):
        self.node("a")
        with concurrent.futures.ThreadPoolExecutor(4) as pool:
            list(pool.map(lambda i: self.join("a", "test-" + str(i)), range(4)))
        agents = {"test-" + str(i) + "@a" for i in range(4)}
        self.assertEqual(self.roster("a"), agents)
        self.run_mesh("a", "stop")
        self.assertEqual(self.roster("a"), agents)
        self.assertEqual(len(self.run_mesh("a", "list", "--workspace", "other")), 0)

    def test_mutual_dials_converge_and_routes_withdraw(self):
        for host, peers in (("a", "b b,c"), ("b", "a c"), ("c", "a,b")):
            self.node(host, peers)
        with concurrent.futures.ThreadPoolExecutor(3) as pool:
            list(pool.map(lambda h: self.join(h, "dev"), "abc"))
        for host in "abc":
            self.wait_for(lambda: self.run_mesh(host, "routes"),
                          lambda rows: len(rows) == 3 and all(len(path) <= 2 for path in rows.values()))
        error = self.run_mesh("a", "send", "dev", "hi", "--agent", "dev", error=True)
        self.assertIn("dev@b", error["error"])
        self.run_mesh("a", "send", "dev@b", "hi", "--agent", "dev")
        self.assertEqual(self.inbox("b", "dev")[-1]["message"], "hi")
        time.sleep(1.2)
        before = (self.root / "dials").read_text()
        time.sleep(1.2)
        self.assertEqual((self.root / "dials").read_text(), before)
        for host in "abc":
            self.assertEqual(len(self.run_mesh(host, "status")["links"]), 2)
        (self.root / "c.down").touch()
        self.run_mesh("c", "stop")
        self.wait_for(lambda: self.roster("a"), lambda rows: rows == {"dev@a", "dev@b"})
        self.wait_for(lambda: self.roster("b"), lambda rows: rows == {"dev@a", "dev@b"})

    def test_incoming_bridge_starts_its_peer_without_a_reverse_dial(self):
        self.node("a", "b")
        self.node("b", "a")
        self.run_mesh("b", "start")
        self.wait_for(lambda: self.run_mesh("b", "routes"), lambda r: "a" in r)
        time.sleep(1.2)
        self.assertEqual(self.run_mesh("a", "status")["links"], {"b": "inbound"})
        self.assertEqual(self.run_mesh("b", "status")["links"], {"a": "outbound"})
        self.assertEqual([s.split()[:2] for s in (self.root / "dials").read_text().splitlines()], [["b", "a"]])

    def test_colliding_handshakes_keep_exactly_one_process(self):
        self.node("a", "b")
        self.node("b", "a")
        (self.root / "race").touch()
        self.join("a", "one")
        self.join("b", "two")
        self.wait_for(lambda: self.run_mesh("a", "status"), lambda s: s["links"] == {"b": "outbound"})
        self.wait_for(lambda: self.run_mesh("b", "status"), lambda s: s["links"] == {"a": "inbound"})
        self.wait_for(lambda: self.roster("b"), lambda rows: "one@a" in rows)
        def active():
            live = []
            for entry in (self.root / "dials").read_text().splitlines():
                origin, _, pid = entry.split()
                try:
                    os.kill(int(pid), 0)
                    live.append(origin)
                except ProcessLookupError:
                    pass
            return live
        self.wait_for(active, lambda rows: rows == ["a"])
        self.assertEqual(len((self.root / "dials").read_text().splitlines()), 2)
        self.run_mesh("b", "send", "one", "reverse", "--agent", "two")
        self.assertEqual(self.inbox("a", "one")[-1]["message"], "reverse")

    def test_idle_agents_survive_and_new_messages_do_not_extend_the_timer(self):
        self.node("a")
        for agent in ("lead", "idle", "active", "stale"):
            self.join("a", agent, "--ttl", "3")
        self.channel("a", "lead", "create", "work", "Use this channel to test")
        self.channel("a", "stale", "join", "work")
        def send(agent):
            return self.run_mesh("a", "send", agent, "hello", "--agent", "lead")["id"]
        send("stale")
        first = send("active")
        self.run_mesh("a", "ack", first, "--agent", "active")
        time.sleep(2)
        send("stale")
        self.wait_for(lambda: self.roster("a"), lambda rows: rows == {"lead@a", "active@a", "idle@a"}, 2.5)
        self.assertEqual(self.inbox("a", "lead")[-1]["kind"], "leave")

    def fake_rex(self):
        self.executable("rex", r"""
import json, os, sys
from pathlib import Path
root = Path(os.environ["HOME"])
args = sys.argv[1:]
block = "block:11111111-2222-4333-8444-555555555555"
assert block in args
if "inspect" in args:
    pane = (root/"label").read_text() if (root/"label").exists() else "alice"
    print(json.dumps({"label":"feature"} if "session" in args else {"block":{"label":pane}}))
    sys.exit(0)
assert args[args.index("-s")+1] == block == args[args.index("-b")+1]
owner = {"pid": 42, "name":"codex"}
if "program_status" in args:
    value = {"records":[{"app":"codex","owner":owner}]}
elif "process" in args:
    value = {"foreground":{"pid":43,"name":"zsh"} if (root/"closed").exists() else owner}
elif "size" in args:
    value = {"rows":4, "columns":81 if (root/"changed").exists() else 80}
elif "capture" in args:
    assert "--format=vt" in args and "--trim" not in args
    sys.stdout.buffer.write(b"old hidden scrollback\r\n\x1b[34mfirst\x1b[0m\r\nsecond\r\n\r\n")
    if (root/"race").exists():
        (root/"closed").touch()
    if (root/"resize").exists():
        (root/"changed").touch()
    sys.exit(0)
elif "mesh_message" in args:
    assert "--args" in args and "-" in args
    data = json.load(sys.stdin)
    assert data["expected_app"] == "codex" and data["expected_pid"] == 42 and data["expected_block"] == block
    body = data["message"]
    with (root/"notifications").open("a") as out:
        print(body, file=out)
    value = {"status":"held" if (root/"draft").exists() else "delivered","block":block}
else:
    raise Exception(args)
print(json.dumps(value))
""")
        self.executable("codex", r"""
import os, sys
from pathlib import Path
assert sys.argv[1:4] == ["queue", "--thread", "11111111-2222-4333-8444-666666666666"]
assert sys.argv[4].startswith("--message=")
with (Path(os.environ["HOME"])/"native").open("a") as out:
    print(sys.argv[4], file=out)
""")

    def test_guard_rex_screen_and_recheck_after_capture(self):
        self.fake_rex()
        self.node("a")
        self.node("b", "a c")
        self.node("c")
        self.join("c", "alice", endpoint="rex:" + BLOCK)
        self.join("a", "bob")
        self.run_mesh("b", "start")
        self.wait_for(lambda: self.roster("a"), lambda rows: ALICE + "@c" in rows)
        self.wait_for(lambda: self.roster("c"), lambda rows: "bob@a" in rows)
        def read(error=False):
            return self.run_mesh("a", "screen", "alice", "--agent", "bob", error=error)
        self.assertIn("share-screen", read(True)["error"])
        self.join("c", "alice", "--share-screen", "--workspace", "other", endpoint="rex:" + BLOCK)
        self.assertIn("workspace", read(True)["error"])
        self.join("c", "alice", "--share-screen", endpoint="rex:" + BLOCK)
        roster = subprocess.run([sys.executable, MESH, "list"], env=self.env("c"),
                                capture_output=True, text=True, timeout=10)
        self.assertIn("screen shared", roster.stdout)
        self.assertEqual(read()["screen"], "first\nsecond")
        (self.root / "resize").touch()
        self.assertIn("resized", read(True)["error"])
        (self.root / "race").touch()
        self.assertIn("changed", read(True)["error"])
        self.wait_for(lambda: self.roster("a"), lambda rows: rows == {"bob@a"})
        result = self.run_mesh("c", "join", "--agent", "shell", "--role", "worker",
                               "--from", "rex:" + BLOCK, error=True)
        self.assertIn("No active", result["error"])

    def test_rex_draft_and_private_codex_queue(self):
        self.fake_rex()
        self.node("a")
        self.join("a", "bob")
        self.join("a", "alice", endpoint="rex:" + BLOCK)
        (self.root / "draft").touch()
        self.run_mesh("a", "send", "alice", "hello", "--agent", "bob")
        self.wait_for(lambda: self.inbox("a", "alice"), lambda rows: rows[-1]["delivery"] == "held")
        self.assertEqual((self.root / "notifications").read_text().count("hello"), 1)
        self.join("a", "alice", "--thread", THREAD, endpoint="rex:" + BLOCK)
        self.assertNotIn(THREAD, json.dumps(self.run_mesh("a", "list")))
        self.assertEqual(self.inbox("a", "alice"), [])
        self.run_mesh("a", "send", "alice", "second", "--agent", "bob")
        self.wait_for(lambda: self.inbox("a", "alice"), lambda rows: rows[-1]["delivery"] == "queued")
        self.assertEqual((self.root / "native").read_text().count("second"), 1)
        self.assertEqual((self.root / "notifications").read_text().count("second"), 0)

    def test_rex_agent_id_is_the_machine_pane_and_block(self):
        self.fake_rex()
        self.node("a")
        self.join("a", "bob")
        endpoint = "rex:" + BLOCK
        first = self.run_mesh("a", "join", "--role", "dev", "--from", endpoint)
        self.assertEqual(first["address"], ALICE + "@a")
        self.channel("a", "alice", "create", "release", PLAN)
        # A chosen name is ignored, and a renamed pane keeps its registration, channels and mail.
        (self.root / "label").write_text("📋 Release lead · a very long pane name")
        renamed = self.run_mesh("a", "join", "--agent", "chosen", "--role", "dev", "--from", endpoint)
        self.assertEqual(renamed["agent"], "Release-lead-a-very-long-p-" + BLOCK[6:])
        self.assertEqual((renamed["id"], renamed["channels"]), (first["id"], ["general", "release"]))
        self.assertEqual(self.roster("a"), {"bob@a", renamed["address"]})
        for target in (renamed["address"], renamed["agent"], BLOCK, first["address"], "Release-lead-a-very-long-p"):
            self.assertEqual(self.run_mesh("a", "send", target, "hi", "--agent", "bob")["to"], renamed["address"])
        for target in ("alice", "chosen", BLOCK + "@b"):
            self.run_mesh("a", "send", target, "hi", "--agent", "bob", error=True)
        self.assertEqual(len(self.inbox("a", BLOCK)), 5)
        self.assertIn("--agent", self.run_mesh("a", "join", "--role", "dev", "--from", "inbox", error=True)["error"])

    def test_shortest_route_falls_back_and_recovers(self):
        for host, peers in (("a", "c"), ("b", "a c"), ("c", "")):
            self.node(host, peers)
        self.join("a", "agent-a")
        self.join("c", "agent-c")
        self.channel("a", "agent-a", "create", "release", PLAN)
        self.run_mesh("b", "start")
        self.in_channel("c", "release", "agent-a@a")
        self.channel("c", "agent-c", "join", "release")
        self.in_channel("a", "release", "agent-a@a", "agent-c@c")
        routes = lambda: self.run_mesh("a", "routes")
        self.wait_for(routes, lambda d: d.get("c") == ["a", "c"] and "b" in d)
        self.wait_for(lambda: self.run_mesh("b", "routes"), lambda d: len(d) == 3)
        (self.root / "a-c.down").touch()
        # The sole a -> c simulator is our own subprocess. Drop only that pipe.
        pid, = [int(p) for x, y, p in (line.split() for line in (self.root / "dials").read_text().splitlines())
                if (x, y) == ("a", "c")]
        os.kill(pid, signal.SIGTERM)
        self.wait_for(routes, lambda d: d.get("c") == ["a", "b", "c"])
        self.run_mesh("a", "send", "agent-c", "detour", "--agent", "agent-a")
        self.assertEqual(self.inbox("c", "agent-c")[-1]["message"], "detour")
        (self.root / "a-c.down").unlink()
        self.wait_for(routes, lambda d: d.get("c") == ["a", "c"])
        self.assertEqual([m["kind"] for m in self.inbox("a", "agent-a")], ["join"])

    def test_filtered_broadcast_and_invalid_input(self):
        self.node("a")
        self.join("a", "writer")
        self.join("a", "reader")
        self.join("a", "other", "--workspace", "unrelated")
        for flag, value in (("--workspace", ""), ("--role", ""), ("--workspace", " "), ("--channel", "")):
            failure = self.run_mesh("a", "broadcast", "private", "--agent", "writer", flag, value, error=True)
            self.assertIn(flag[2:], failure["error"])
            self.run_mesh("a", "list", flag, value, error=True)
        for agent in ("reader", "other"):
            self.assertFalse([row for row in self.inbox("a", agent) if row["kind"] == "message"])
        result = self.run_mesh("a", "broadcast", "hello", "--agent", "writer", "--workspace", "feature")
        self.assertEqual([r["to"] for r in result], ["reader@a"])
        self.assertEqual(self.inbox("a", "other"), [])
        for extra in (("--from", "rex:current"), ("--from", "inbox", "--ttl", "0"),
                      ("--from", "inbox", "--share-screen")):
            self.run_mesh("a", "join", "--agent", "invalid", "--role", "dev", *extra, error=True)
        self.run_mesh("a", "send", "reader", "hi\x1b", "--agent", "writer", error=True)
        self.run_mesh("a", "send", "reader", "hi", "--agent", "unknown", error=True)
        self.assertEqual(len([m for m in self.inbox("a", "reader") if m["kind"] == "message"]), 1)

    def test_wait_receipt_and_private_state(self):
        self.node("a")
        self.join("a", "worker")
        self.join("a", "lead")
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            wait = pool.submit(self.run_mesh, "a", "inbox", "--wait", "5", "--agent", "worker")
            sent = self.run_mesh("a", "send", "worker", "ping", "--agent", "lead")
            row, = wait.result()
        self.assertEqual(row["id"], sent["id"])
        receipt = self.run_mesh("a", "receipt", row["id"], "--agent", "lead")
        self.assertEqual(receipt["delivery"], "inbox")
        self.run_mesh("a", "ack", row["id"], "--agent", "worker")
        result = subprocess.run([sys.executable, MESH, "receipt", row["id"], "--agent", "lead"],
                                env=dict(self.env("a"), COLUMNS="38"), capture_output=True, text=True, timeout=10)
        self.assertEqual(result.stdout.splitlines(), ["worker@a  acknowledged", row["id"]])
        self.assertEqual(self.run_mesh("a", "inbox", "--unread", "--agent", "worker"), [])
        self.run_mesh("a", "send", "worker", "again", "--agent", "lead")
        result = subprocess.run([sys.executable, MESH, "ack", "--agent", "worker"],
                                env=dict(self.env("a"), COLUMNS="38"), capture_output=True, text=True, timeout=10)
        first, status, ident = result.stdout.splitlines()
        self.assertEqual((result.returncode, first, status), (0, "lead@a  again", "acknowledged"))
        self.assertRegex(ident, "^[0-9a-f]{32}$")
        result = subprocess.run([sys.executable, MESH, "ack", "--agent", "worker"],
                                env=self.env("a"), capture_output=True, text=True, timeout=10)
        self.assertEqual((result.returncode, result.stdout), (0, "No unread messages.\n"))
        for path in (self.root / "a").iterdir():
            if path.name not in ("peers", "script"):
                self.assertEqual(path.stat().st_mode & 0o077, 0, path)

    def test_multiline_stdin_preserved_in_mailbox(self):
        self.node("a")
        self.join("a", "writer")
        self.join("a", "reviewer")
        body = "Here is the result.\n\t3 checks passed.\n"
        result = subprocess.run([sys.executable, MESH, "send", "reviewer", "--message", "-", "--json"],
                                env=dict(self.env("a"), MESH_AGENT="writer"), input=body,
                                capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.inbox("a", "reviewer")[-1]["message"], body)

    def test_same_id_is_idempotent_and_stop_pauses_inbound_startup(self):
        self.node("a")
        self.node("b", "a")
        self.join("a", "one")
        self.channel("a", "one", "create", "release", PLAN)
        for _ in range(2):
            self.join("a", "two")
            self.channel("a", "two", "join", "release")
        self.assertEqual(len(self.inbox("a", "one")), 1)
        shown = subprocess.run([sys.executable, MESH, "channels"], env=self.env("a"),
                               capture_output=True, text=True, timeout=10)
        self.assertEqual(shown.stdout.splitlines()[2:], ["  two@a", "release  " + PLAN, "  one@a", "  two@a"])
        self.run_mesh("a", "stop")
        self.run_mesh("b", "start")
        self.wait_for(lambda: self.run_mesh("b", "status"), lambda s: "a" in s["errors"])
        self.assertFalse(self.run_mesh("a", "status")["running"])
        self.run_mesh("a", "start")
        self.wait_for(lambda: self.roster("b"), lambda rows: rows == {"one@a", "two@a"})


class MixedVersions(Cluster):
    """Hosts upgrade one at a time and may roll back. Run the last release without channels beside this one."""
    BEFORE = "eda651d"
    fake_rex = Commands.fake_rex

    def setUp(self):
        super().setUp()
        archive = subprocess.run(["git", "-C", str(SHELL), "archive", self.BEFORE, "."], capture_output=True)
        if archive.returncode:
            self.skipTest("needs the repository history")
        with tarfile.open(fileobj=io.BytesIO(archive.stdout)) as files:
            files.extractall(self.root / "before", filter="data")
        self.old = self.root / "before/mesh.py"

    def test_old_relay_keeps_its_links_and_loses_only_channels(self):
        for host, peers, script in (("a", "", MESH), ("c", "", MESH), ("b", "a c", self.old)):
            self.node(host, peers, script)
        longest = "x" * 63
        self.join("a", longest)
        self.channel("a", longest, "create", "release", PLAN)
        self.join("c", "writer")
        self.join("b", "relay")
        everyone = {longest + "@a", "relay@b", "writer@c"}
        for host in "abc":
            self.wait_for(lambda: self.roster(host), lambda rows: rows == everyone)
        self.in_channel("c", "release")
        self.in_channel("c", "general", *everyone)
        for host in ("b", "c"):
            self.run_mesh(host, "send", longest, "hi", "--agent", "relay" if host == "b" else "writer")
        sent = self.run_mesh("a", "broadcast", "all", "--agent", longest)
        self.assertEqual({r["status"] for r in sent}, {"received"})
        self.assertEqual(self.inbox("c", "writer")[-1]["channel"], "general")
        self.assertEqual(self.inbox("b", "relay")[-1]["message"], "all")
        self.assertEqual(self.run_mesh("b", "status")["roster_acks"], {"a": True, "c": True})
        self.assertEqual(len((self.root / "dials").read_text().splitlines()), 2)

        self.run_mesh("b", "stop")
        self.node("b", "a c")
        self.run_mesh("b", "start")
        self.in_channel("c", "release", longest + "@a")
        self.channel("c", "writer", "join", "release")
        self.in_channel("a", "release", longest + "@a", "writer@c")
        sent, = self.run_mesh("a", "broadcast", "plan", "--channel", "release", "--agent", longest)
        self.assertEqual((sent["to"], sent["status"]), ("writer@c", "received"))

    def test_new_command_reads_from_an_older_daemon(self):
        self.node("a", script=self.old)
        self.join("a", "bob")
        self.join("a", "alice")
        self.run_mesh("a", "send", "bob", "hi", "--agent", "alice")
        def plain(*args):
            result = subprocess.run([sys.executable, MESH, *args], env=self.env("a"),
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual((result.returncode, result.stderr), (0, ""), args)
            return result.stdout
        self.assertEqual(plain("join", "--agent", "bob", "--role", "dev", "--from", "inbox"), "Joined as bob@a  dev\n")
        self.assertIn("alice@a", plain("list"))
        self.assertIn("alice@a  hi", plain("inbox", "--agent", "bob"))
        self.assertIn("mesh stop && mesh start", plain("status"))

    def test_channel_commands_refuse_an_older_daemon(self):
        self.node("a", script=self.old)
        self.join("a", "bob")
        self.join("a", "alice")
        self.node("a")
        for command in (("broadcast", "scoped", "--channel", "release"), ("broadcast", "all", "--channel", "general"),
                        ("channel", "create", "release", PLAN), ("channel", "join", "release"),
                        ("channel", "leave", "release")):
            failure = self.run_mesh("a", *command, "--agent", "alice", error=True)
            self.assertIn("mesh stop && mesh start", failure["error"])
        for command in (("list", "--channel", "release"), ("channels",), ("inbox", "--agent", BLOCK)):
            self.assertIn("mesh stop && mesh start", self.run_mesh("a", *command, error=True)["error"])
        self.assertFalse([r for r in self.inbox("a", "bob") if r["kind"] == "message"])
        self.run_mesh("a", "stop")
        self.channel("a", "alice", "create", "release", PLAN)
        self.assertEqual(self.run_mesh("a", "broadcast", "scoped", "--channel", "release", "--agent", "alice"), [])
        self.assertNotIn("mesh start", self.channel("a", "bob", "join", "missing", error=True)["error"])

    def test_rollback_reads_a_mailbox_with_channel_rows(self):
        self.fake_rex()
        self.node("a")
        (self.root / "draft").touch()
        self.join("a", "bob")
        self.join("a", "alice", endpoint="rex:" + BLOCK)
        self.channel("a", "alice", "create", "release", PLAN)
        self.channel("a", "bob", "join", "release")
        self.run_mesh("a", "broadcast", "Freeze", "--channel", "release", "--agent", "bob")
        self.wait_for(lambda: self.inbox("a", "alice"), lambda rows: rows[0]["delivery"] == "held")
        self.run_mesh("a", "stop")
        (self.root / "draft").unlink()
        (self.root / "notifications").unlink()
        self.node("a", script=self.old)
        self.assertEqual(self.roster("a"), {"bob@a", ALICE + "@a"})
        self.wait_for(lambda: self.inbox("a", ALICE), lambda rows: {r["delivery"] for r in rows} == {"delivered"})
        self.assertEqual((self.root / "notifications").read_text().splitlines(),
                         ["[bob@a specialist] #release joined", "[bob@a specialist] #release Freeze"])
        self.run_mesh("a", "send", ALICE, "still here", "--agent", "bob")
        self.assertEqual(self.inbox("a", ALICE)[-1]["message"], "still here")
        self.run_mesh("a", "stop")
        self.node("a")
        self.in_channel("a", "release", ALICE + "@a", "bob@a")
        old = subprocess.run([sys.executable, str(self.old), "start", "--json"], env=self.env("a"),
                             capture_output=True, text=True, timeout=20)
        self.assertEqual(old.returncode, 0, old.stderr)
        self.assertIn("build", self.run_mesh("a", "status"))


class Protocol(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.directory = Directory("here", ":memory:")
        self.addCleanup(self.directory.store.db.close)
        self.source, self.target = [await self.member(agent) for agent in ("lead", "worker")]
        self.doc = self.directory.pair(self.source, self.target, "message", message="original", id=new_id())

    async def member(self, agent, endpoint="inbox"):
        """Join the mesh and a channel, because only channels have presence notices."""
        directory = self.directory
        joined = await directory.join({"agent": agent, "role": "dev", "from": endpoint, "description": ""})
        action = "join" if any(row["id"] == "work" for row in directory.channels()) else "create"
        directory.channel(joined, {"action": action, "name": "work", "description": "Use this channel to test"})
        return directory.registered(joined["id"])

    async def test_agents_from_before_channels_are_only_in_general(self):
        directory = self.directory
        old = dict(self.source, agent="old", id=new_id())
        del old["channels"]
        directory.update(directory.local() + [directory.validate(old, "peer")], {"here", "peer"})
        general, work = directory.channels()
        self.assertIn("old@peer", general["agents"])
        self.assertEqual(work["agents"], ["lead@here", "worker@here"])

    async def test_bad_channel_data_is_dropped_and_keeps_the_link(self):
        directory = self.directory
        network = directory.network
        writer = mock.Mock()
        writer.is_closing.return_value = False
        writer.transport.get_write_buffer_size.return_value = 0
        link = network.links["peer"] = Link(network, None, writer)
        link.peer = "peer"
        bad = ([], "x", None, {"": "no name"}, {"empty": ""}, {"number": 1}, {"block:x": "colon"})
        members = [dict(self.source, agent=f"bad-{i}", id=new_id(), channels=c) for i, c in enumerate(bad)]
        members.append(dict(self.source, agent="busy", id=new_id(), channels={str(i): "many" for i in range(40)}))
        link.receive({"type": "table", "revision": 1, "routes": [{"path": ["peer"], "members": members}]})
        for i in range(len(bad)):
            self.assertEqual(list(directory.members[f"bad-{i}@peer"]["channels"]), ["general"])
        self.assertEqual(len(directory.members["busy@peer"]["channels"]), MAX_CHANNELS + 1)
        writer.close.assert_not_called()

    async def test_an_agent_joins_a_limited_number_of_channels(self):
        directory = self.directory
        def create(i):
            directory.channel(directory.registered(self.source["id"]),
                              {"action": "create", "name": f"c{i}", "description": "Use this channel to test"})
        for i in range(MAX_CHANNELS - len(directory.registered(self.source["id"])["channels"])):
            create(i)
        with self.assertRaisesRegex(MeshError, "up to"):
            create("-extra")

    async def test_only_direct_messages_start_the_expiry_timer(self):
        directory = self.directory
        def waiting():
            return directory.store.registration(self.target["id"])["waiting"]
        for channel in (None, "work"):
            await directory.command({"op": "broadcast", "agent": "lead", "message": "news", "channel": channel})
        self.assertEqual([r["channel"] for r in directory.store.unread(self.target["id"])], ["general", "work"])
        self.assertIsNone(waiting())
        await directory.send(self.source, self.target, "direct")
        self.assertTrue(waiting())

    async def test_channels_created_at_once_on_two_hosts_agree(self):
        directory = self.directory
        remote = dict(self.source, address="alpha@peer", agent="alpha", host="peer", id=new_id(),
                      channels={"general": "x", "work": "Use this channel to do something else"})
        directory.update(directory.local() + [remote], {"here", "peer"})
        work = directory.channels()[1]
        self.assertEqual(work["description"], "Use this channel to do something else")
        self.assertEqual(work["agents"], ["alpha@peer", "lead@here", "worker@here"])

    async def test_channel_messages_do_not_reach_an_agent_that_left(self):
        directory = self.directory
        directory.channel(self.target, {"action": "leave", "name": "work"})
        with self.assertRaisesRegex(MeshError, "left work"):
            await directory.receive("here", dict(self.doc, channel="work"))
        await directory.receive("here", dict(self.doc, channel="general"))
        self.assertEqual(directory.store.inbox(self.target["id"], 10)[-1]["channel"], "general")

    async def test_roster_ack_after_apply_and_replay_without_duplicate_notices(self):
        network = self.directory.network
        writer = mock.Mock()
        writer.is_closing.return_value = False
        writer.transport.get_write_buffer_size.return_value = 0
        link = Link(network, None, writer)
        link.peer = "peer"
        network.links["peer"] = link
        link.advertise()
        self.assertEqual(network.status()["roster_acks"], {"peer": False})
        link.heartbeat()
        self.assertEqual(writer.write.call_args_list[0], writer.write.call_args_list[1])
        link.receive({"type": "table_ack", "revision": 1})
        self.assertEqual(network.status()["roster_acks"], {"peer": True})
        member = dict(self.source, agent="remote", id=new_id())
        frame = {"type": "table", "revision": 1, "routes": [{"path": ["peer"], "members": [member]}]}
        link.receive(frame)
        link.receive(frame)
        self.assertIn("remote@peer", self.directory.members)
        sent = [json.loads(c.args[0]) for c in writer.write.call_args_list]
        self.assertEqual([m["revision"] for m in sent if m["type"] == "table_ack"], [1, 1])
        row, = self.directory.store.inbox(self.target["id"], 10)
        self.assertEqual((row["kind"], row["from"]), ("join", "remote@peer"))
        with self.assertRaises(MeshError):
            link.receive(dict(frame, revision=3))
        link.last_progress -= 3 * HEARTBEAT
        link.heartbeat()
        writer.close.assert_called_once()

    async def test_routing_gap_does_not_invent_departures_or_hide_new_peers(self):
        directory = self.directory
        remote = dict(self.source, address="remote@peer", agent="remote", host="peer", id=new_id())

        def reconnect():
            directory.update(directory.local() + [remote], {"here", "peer"})

        def notices(member):
            return [r["kind"] for r in directory.store.inbox(member["id"], 20) if r["from"] == "remote@peer"]

        reconnect()
        directory.update(directory.local(), {"here"})
        with self.assertRaises(MeshError):
            directory.resolve("remote")  # The route goes away immediately.
        newcomer = await self.member("new")
        reconnect()
        self.assertEqual(notices(self.target), ["join"])
        self.assertEqual(notices(newcomer), ["join"])
        directory.update(directory.local(), {"here", "peer"})
        self.assertEqual(notices(self.target), ["join", "leave"])  # Explicit leave.
        reconnect()
        directory.update(directory.local(), {"here"})
        with mock.patch("meshlib.directory.time") as clock:
            clock.monotonic.return_value = time.monotonic() + ROUTE_GRACE + 1
            directory.flush_departures({"here"})
            directory.flush_departures({"here"})
        self.assertEqual(notices(self.target), ["join", "leave", "join", "leave"])

    async def test_lost_reply_is_retried_with_one_delivery(self):
        directory = self.directory
        async def lost(host, doc):
            await directory.receive(host, doc)
            raise Unreachable("lost reply")
        with mock.patch.object(directory.network, "call", lost):
            result = await directory.send(self.source, self.target, "once")
        self.assertEqual(result["status"], "pending")
        target = self.target["id"]
        row = directory.store.next_pending(target)
        self.assertEqual(row["id"], result["id"])
        waiting = directory.store.registration(target)["waiting"]
        await directory.transmit(json.loads(row["document"]))
        self.assertEqual(directory.store.receipt(self.source["id"], row["id"])["status"], "received")
        self.assertEqual(directory.store.registration(target)["waiting"], waiting)
        self.assertEqual(len(directory.store.inbox(target, 10)), 1)
        self.assertFalse(directory.store.pending_targets())

    async def test_stale_retries_do_not_reach_a_replacement(self):
        directory = self.directory
        directory.leave(self.target)
        replacement = await directory.join(dict(self.target, description="replacement", workspace=None))
        self.assertNotEqual(replacement["id"], self.target["id"])
        with self.assertRaises(MeshError):
            await directory.receive("here", self.doc)
        self.assertFalse(directory.store.inbox(replacement["id"], 10))

    async def test_offline_route_cannot_starve_other_sends_or_acknowledgements(self):
        directory = self.directory
        store = directory.store
        for host in ["offline"] * 100 + ["back"]:
            remote = dict(self.target, address="worker@" + host, host=host, id=new_id())
            doc = directory.pair(self.source, remote, "message", message="retry", id=new_id())
            store.queue(doc)
            incoming = new_id()
            store.accept(self.source, remote, "ack this", ident=incoming)
            store.acknowledge(store.incoming(self.source["id"], incoming))

        async def route(host, request):
            if host == "offline":
                raise Unreachable("offline")
            return {"status": "received" if request["op"] == "message" else "acknowledged"}

        with mock.patch.object(directory.network, "call", route):
            self.assertEqual((await directory.command({"op": "status"}))["pending"], 101)
            await directory.retry_batch()
            await directory.retry_batch()
        self.assertEqual(store.pending_count(), 100)
        self.assertEqual(store.receipt(self.source["id"], doc["id"])["status"], "received")
        self.assertEqual(store.incoming(self.source["id"], incoming)["ack"], 2)
        self.assertEqual(len(store.acknowledgements()), 100)

    async def test_messages_to_one_agent_stay_in_order_across_an_outage(self):
        directory = self.directory
        down, up = [dict(self.target, address="worker@" + host, host=host, id=new_id()) for host in ("down", "up")]
        directory.update(directory.local() + [down, up], {"here", "down", "up"})
        offline, tried = {"down"}, []

        async def route(host, doc):
            tried.append(doc["message"])
            await asyncio.sleep(0)
            if host in offline:
                raise Unreachable("offline")
            return {"status": "received"}

        with mock.patch.object(directory.network, "call", route):
            sent = await asyncio.gather(*(directory.send(self.source, down, body) for body in ("one", "two")))
            self.assertEqual([(r["status"], r["error"]) for r in sent], [("pending", "offline")] * 2)
            self.assertEqual(tried, ["one"])
            self.assertEqual((await directory.send(self.source, up, "other host"))["status"], "received")
            await directory.retry_batch()
            self.assertNotIn("two", tried)
            offline.clear()
            tried.clear()
            # A new message waits its turn behind the queued ones, also while a retry is running.
            _, last = await asyncio.gather(directory.retry_batch(), directory.send(self.source, down, "three"))
        self.assertEqual(tried, ["one", "two", "three"])
        self.assertEqual(last["status"], "received")
        self.assertNotIn("error", last)
        self.assertEqual((directory.store.pending_count(), directory.flushing), (0, {}))

    async def test_a_slow_recipient_does_not_hold_the_command(self):
        directory = self.directory
        release = asyncio.Event()

        async def slow(host, doc):
            await release.wait()
            return {"status": "received"}

        with mock.patch.object(directory.network, "call", slow), mock.patch("meshlib.directory.SEND_WAIT", 0.05):
            sent = await directory.send(self.source, self.target, "slow")
            self.assertEqual(sent["status"], "pending")
            task = directory.flushing[self.target["id"]]
            release.set()
            await task
        self.assertEqual(directory.store.receipt(self.source["id"], sent["id"])["status"], "received")

    async def test_broadcast_queues_for_members_behind_a_lost_route(self):
        directory = self.directory
        def remote(agent, *channels):
            return dict(self.source, address=agent + "@peer", agent=agent, host="peer", id=new_id(),
                        channels={c: "x" for c in ("general", *channels)})
        member, outsider = remote("member", "work"), remote("outsider")

        async def post(**filters):
            rows = await directory.command({"op": "broadcast", "agent": "lead", "message": "hi",
                                            "channel": "work", **filters})
            return [(r["to"], r["status"]) for r in rows]

        directory.update(directory.local() + [member, outsider], {"here", "peer"})
        directory.update(directory.local(), {"here"})
        local = ("worker@here", "received")
        self.assertEqual(await post(), [("member@peer", "pending"), local])
        self.assertEqual(await post(role="none"), [])
        self.assertNotIn("member@peer", [m["address"] for m in await directory.command({"op": "list"})])
        with mock.patch("meshlib.directory.time") as clock:
            clock.monotonic.return_value = time.monotonic() + RETRY_FOR + 1
            self.assertEqual(await post(), [local])
        # Its host is back without it, so it left.
        directory.update(directory.local(), {"here", "peer"})
        directory.update(directory.local(), {"here"})
        self.assertEqual(await post(), [local])

    async def test_reading_a_held_notice_cancels_the_paste(self):
        directory = self.directory
        store = directory.store
        pane = dict(self.target, **{"from": "rex:" + BLOCK})
        store.accept(pane, self.source, "already seen")
        row, = store.notices()
        store.set_delivery(row, "held")
        store.acknowledge(row)
        self.assertEqual(store.notices(), [])
        self.assertFalse(store.begin_delivery(row))
        self.assertEqual(store.incoming(pane["id"], row["id"])["delivery"], "inbox")

    async def test_probe_distinguishes_kept_open_exit_from_missing_foreground(self):
        directory = self.directory
        owner = {"pid": 42, "name": "codex"}
        process = {"foreground": owner, "last_exit": None}

        async def report(*args):
            if "inspect" in args:
                return {"label": "work"} if "session" in args else {"block": {"label": "builder"}}
            if "program_status" in args:
                return {"records": [{"app": "codex", "owner": owner}]}
            return process

        with mock.patch("meshlib.backends.Rex.run", side_effect=report):
            member = await self.member(None, "rex:" + BLOCK)
            del process["foreground"]
            with self.assertLogs(level="WARNING"):
                await directory.probe(member)
            self.assertEqual(directory.resolve("builder"), member)
            process["last_exit"] = {"exit_code": 0}
            await directory.probe(member)
            with self.assertRaises(MeshError):
                directory.resolve("builder")
        notices = directory.store.inbox(self.target["id"], 10)
        self.assertEqual([r["kind"] for r in notices], ["join", "leave"])

    async def test_pruning_during_push_does_not_stop_delivery(self):
        directory = self.directory
        store = directory.store
        pane = dict(self.target, **{"from": "rex:" + BLOCK})
        store.accept(pane, self.source, "old notice")
        store.accept(pane, self.source, "new notice")
        old, next_row = store.notices()
        store.db.execute("UPDATE inbox SET created=0 WHERE id=?", (old["id"],))
        submitted = asyncio.Event()

        async def notify(owner, text):
            if "old notice" in text:
                store.prune()
                return "held"
            submitted.set()
            return "delivered"

        with mock.patch("meshlib.backends.Inbox.notify", side_effect=notify):
            worker = asyncio.create_task(directory.deliver())
            try:
                await asyncio.wait_for(submitted.wait(), 2)
                self.assertEqual(store.incoming(pane["id"], next_row["id"])["delivery"], "delivered")
            finally:
                worker.cancel()
                with self.assertRaises(asyncio.CancelledError):
                    await worker

    async def test_stopping_finishes_the_notice_being_submitted(self):
        directory = self.directory
        store = directory.store
        pane = dict(self.target, **{"from": "rex:" + BLOCK})
        store.accept(pane, self.source, "first notice")
        store.accept(pane, self.source, "second notice")
        started, release, sent = asyncio.Event(), asyncio.Event(), []

        async def notify(owner, text):
            started.set()
            await release.wait()
            sent.append(text)
            return "delivered"

        with mock.patch("meshlib.backends.Inbox.notify", side_effect=notify):
            worker = asyncio.create_task(directory.deliver())
            await asyncio.wait_for(started.wait(), 2)
            stopping = asyncio.create_task(directory.drain(worker))
            await asyncio.sleep(0.05)
            self.assertFalse(worker.done())
            release.set()
            await asyncio.wait_for(stopping, 2)
        self.assertEqual(len(sent), 1)
        self.assertTrue(worker.done())
        self.assertEqual([r["delivery"] for r in store.inbox(pane["id"], 10)], ["delivered", "pending"])

    async def test_only_real_participation_restarts_ttl(self):
        directory = self.directory
        receiver = self.target["id"]
        await directory.receive("here", self.doc)
        self.assertTrue(directory.store.registration(receiver)["waiting"])
        await directory.send(self.target, self.source, "ack by reply")
        self.assertIsNone(directory.store.registration(receiver)["waiting"])
        await directory.receive("here", self.doc)
        self.assertIsNone(directory.store.registration(receiver)["waiting"])
        await directory.receive("here", dict(self.doc, id=new_id()))
        self.assertTrue(directory.store.registration(receiver)["waiting"])

    async def notices(self, directory, member):
        """What Mesh types into a pane for each waiting row."""
        sent = []
        pane = dict(member, **{"from": "rex:" + BLOCK})
        directory.store.db.execute("UPDATE agents SET public=? WHERE id=?", (json.dumps(pane), member["id"]))
        directory.store.db.execute("UPDATE inbox SET delivery='pending' WHERE agent=?", (member["id"],))

        async def notify(owner, text):
            sent.append(text)
            return "delivered"

        with mock.patch("meshlib.backends.Rex.notify", side_effect=notify):
            for row in directory.store.notices():
                await directory.push(row)
        return sent

    async def test_notice_header_is_agent_id_role_and_channel(self):
        directory = self.directory
        agent = "build-lead-" + BLOCK[6:]
        sender = dict(self.source, **{"address": agent + "@hub", "agent": agent, "host": "hub",
                                      "role": "lead", "from": "rex:" + BLOCK, "id": new_id()})
        store = directory.store
        for listener, message, kind in ((self.target, "Ready", "message"), (self.target, "lead in work", "join"),
                                        (self.target, "lead in work", "leave")):
            store.accept(listener, sender, message, kind, channel=None if kind == "message" else "release")
        store.accept(self.target, self.source, "from an inbox", channel="general")
        # The sender has left: nothing is looked up in the roster any more.
        head = f"[{agent}@hub lead]"
        self.assertEqual(await self.notices(directory, self.target),
                         [head + " Ready", head + " #release joined", head + " #release left",
                          "[lead@here dev] #general from an inbox"])

    async def test_longest_notice_stays_below_the_paste_placeholder(self):
        directory = self.directory
        sender = dict(self.source, address="a" * 63 + "@" + "h" * 63, role="r" * 64)
        for message in ("word " * 800, "🎉" * 4000, "short\nbut on two lines"):
            directory.store.accept(self.target, sender, message, channel="c" * 63)
        pointer = " Read the full message with mesh inbox --agent worker."
        long, emoji, lines = await self.notices(directory, self.target)
        for notice in (long, emoji, lines):
            self.assertLessEqual(len(notice.encode("utf-16-le")) // 2, 600)
            self.assertTrue(notice.startswith("[" + "a" * 63))
            self.assertTrue(notice.endswith(pointer))
            self.assertNotIn("\n", notice)
        self.assertIn("…", long)
        self.assertIn("short but on two lines", lines)

    async def test_ack_without_an_id_acknowledges_all_unread_messages(self):
        directory = self.directory
        for body in ("one", "two"):
            await directory.send(self.source, self.target, body)
        row = directory.store.unread(self.target["id"])[0]
        directory.store.set_delivery(row, "held")  # Never typed into a pane.
        ask = {"op": "ack", "agent": "worker", "id": None}
        results = await directory.command(ask)
        self.assertEqual([(r["from"], r["message"], r["status"]) for r in results],
                         [("lead@here", "one", "acknowledged"), ("lead@here", "two", "acknowledged")])
        self.assertFalse(directory.store.unread(self.target["id"]))
        self.assertIsNone(directory.store.registration(self.target["id"])["waiting"])
        self.assertEqual(await directory.command(ask), [])

    async def test_expiry_removes_the_agent_with_its_unread_mail(self):
        directory = self.directory
        await directory.send(self.source, self.target, "never read")
        directory.store.db.execute("UPDATE agents SET waiting=0 WHERE id=?", (self.target["id"],))
        self.assertEqual(directory.store.expire(), 1)
        self.assertIsNone(directory.store.registration(self.target["id"]))
        self.assertFalse(directory.store.unread(self.target["id"]))

    async def test_mailbox_from_before_headers_is_upgraded_in_place(self):
        with tempfile.TemporaryDirectory() as scratch:
            path = Path(scratch) / "mail.sqlite3"
            Store(path).db.close()
            old = sqlite3.connect(path)
            for column in ("header", "channel"):
                old.execute(f"ALTER TABLE inbox DROP COLUMN {column}")
            old.close()
            for _ in range(2):
                store = Store(path)
                self.assertLessEqual({"header", "channel"},
                                     {r["name"] for r in store.db.execute("PRAGMA table_info(inbox)")})
                store.db.close()

    async def test_peer_frames_cannot_issue_local_commands(self):
        for op in ("join", "leave", "stop", "inbox", "start"):
            with self.assertRaises(MeshError):
                await self.directory.receive("here", dict(self.doc, op=op))
        with self.assertRaises(MeshError):
            await self.directory.receive("wrong", self.doc)
        with self.assertRaises(MeshError):
            path_of(["a", "b", "a"])
        self.assertEqual(len(self.directory.local()), 2)
        self.assertFalse(self.directory.store.inbox(self.target["id"], 10))

    async def test_destinations_default_to_the_rex_hosts(self):
        def host(label, *endpoints):
            return {"host": {"label": label, "endpoints": list(endpoints)}}
        listed = {"hosts": [host("Aelita", "ssh://alex@aelita.example.net"), host("Lab box", "ssh://lab.example.net"),
                            host("Ported", "ssh://me@ported.example.net:2222"), host("Local", "unix:///tmp/rex.sock"),
                            host("Bad", "ssh://-oProxyCommand=x"), host("Here", "ssh://here.example.net"),
                            host("Mac mini", "ssh://100.64.1.2"), host("Mac studio", "ssh://100.64.1.3")]}
        done = subprocess.CompletedProcess([], 0, json.dumps(listed))
        with tempfile.TemporaryDirectory() as home, mock.patch.dict(os.environ, HOME=home, MESH_HOST="here"):
            os.environ.pop("MESH_SSH_HOSTS", None)
            os.environ.pop("ZDOTDIR", None)
            with mock.patch("meshlib.subprocess.run", return_value=done):
                self.assertEqual(destinations(), {"aelita": "alex@aelita.example.net", "lab": "lab.example.net",
                                                  "ported": "ssh://me@ported.example.net:2222",
                                                  "100": "100.64.1.2", "100-2": "100.64.1.3"})
            with mock.patch("meshlib.subprocess.run", side_effect=OSError):
                self.assertIsNone(destinations())
            Path(home, ".zshenv.local").write_text("export MESH_SSH_HOSTS=\n")
            with mock.patch("meshlib.subprocess.run", side_effect=AssertionError("Rex must not be asked")):
                self.assertEqual(destinations(), {})
            os.environ["MESH_SSH_HOSTS"] = ""
            with mock.patch("meshlib.subprocess.run", side_effect=AssertionError("Rex must not be asked")):
                self.assertEqual(destinations(), {})

    async def test_changed_hosts_replace_their_diallers(self):
        network = self.directory.network

        async def dial(peer, target):
            await asyncio.Event().wait()

        with mock.patch.object(network, "dial", side_effect=dial):
            network.connect({"a": "a", "b": "b", "here": "here"})
            first = dict(network.diallers)
            self.assertEqual(sorted(first), ["a", "b"])
            network.connect({"a": "a", "c": "c"})
            self.assertEqual(sorted(network.diallers), ["a", "c"])
            self.assertIs(network.diallers["a"], first["a"])
            await asyncio.sleep(0)
            self.assertTrue(first["b"][1].cancelled())
            network.connect({})

    async def test_destinations_are_aliases_and_explicit_names(self):
        with mock.patch.dict(os.environ, MESH_SSH_HOSTS="worker, worker hub=user@jump"):
            self.assertEqual(destinations(), {"worker": "worker", "hub": "user@jump"})
        with mock.patch.dict(os.environ, MESH_SSH_HOSTS="-oBadOption"):
            with self.assertRaises(MeshError):
                destinations()
