"""Exercise the CLI, including full duplex links and independent daemon state."""
import concurrent.futures
import json
import os
import re
import signal
import subprocess
import sys
import tarfile
import io
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mesh_rig import MESH, REPO, Cluster  # noqa: E402
from rexbackend.mesh.directory import BELL  # noqa: E402

THREAD = "11111111-2222-4333-8444-666666666666"
OTHER_THREAD = "11111111-2222-4333-8444-777777777777"
PLAN = "Use this channel to plan the release"


class Commands(Cluster):
    def test_isolated_join_relay_reply_and_ack(self):
        for host, peers in (("a", ""), ("c", ""), ("b", "a c")):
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
        receipt = self.run_mesh("a", "send", "reader", "ready", agent="writer")
        self.assertEqual(receipt["status"], "received")
        mail = self.inbox("c", "reader")[-1]
        self.assertEqual((mail["from"], mail["message"], mail["id"]), ("writer@a", "ready", receipt["id"]))
        self.run_mesh("c", "ack", mail["id"], agent="reader")
        self.assertEqual(self.run_mesh("a", "receipt", mail["id"], agent="writer")["status"], "acknowledged")
        self.run_mesh("c", "send", "--to", "writer@a", "--message", "done", agent="reader")
        self.assertEqual(self.inbox("a", "writer")[-1]["message"], "done")
        self.run_mesh("c", "send", "--to", "writer", "positional body", agent="reader")
        self.assertEqual(self.inbox("a", "writer")[-1]["message"], "positional body")
        dials = [row.split()[:2] for row in (self.root / "dials").read_text().splitlines()]
        self.assertCountEqual(dials, [["b", "a"], ["b", "c"]])
        self.run_mesh("a", "leave", agent="writer")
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
                                                    agent="writer", error=True)["error"])
        self.assertEqual(self.channel("c", "writer", "join", "release")["description"], PLAN)
        self.channel("c", "writer", "join", "release")  # Joining again changes nothing.
        self.in_channel("a", "release", "lead@a", "writer@c")
        self.assertEqual({r["address"] for r in self.run_mesh("a", "list", "--channel", "release")},
                         {"lead@a", "writer@c"})

        sent = self.run_mesh("a", "broadcast", "Freeze", "--channel", "release", agent="lead")
        self.assertEqual([(r["to"], r["status"]) for r in sent], [("writer@c", "received")])
        sent = self.run_mesh("a", "broadcast", "Hello all", "--channel", "general", agent="lead")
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
        time.sleep(3)
        self.assertEqual(self.typed("a", "lead"), [])  # Who comes and goes interrupts nobody.
        self.channel("a", "lead", "leave", "release")
        for host in "abc":
            self.in_channel(host, "release")
            self.in_channel(host, "general", *everyone)

    def test_a_post_names_its_channel_and_the_team_channel_is_pointed_out(self):
        self.node("a")
        self.join("a", "lead", "--workspace", "release")
        refused = self.run_mesh("a", "broadcast", "hi", agent="lead", error=True)["error"]
        self.assertIn("Choose --channel. Yours: none yet", refused)
        self.assertIn("every agent on every computer", refused)
        self.channel("a", "lead", "create", "release", PLAN)
        self.assertIn("Yours: release", self.run_mesh("a", "broadcast", "hi", agent="lead", error=True)["error"])
        for agent, workspace, team in (("builder", "release", True), ("stranger", "other", False)):
            available = self.join("a", agent, "--workspace", workspace)["available"]
            self.assertEqual({r["id"]: r["team"] for r in available}, {"general": False, "release": team})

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
            sent, = self.run_mesh("a", "broadcast", post, "--channel", "release", agent="lead", error=True)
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
        for host, peers in (("a", "b c"), ("b", "a c"), ("c", "a b")):
            self.node(host, peers)
        with concurrent.futures.ThreadPoolExecutor(3) as pool:
            list(pool.map(lambda h: self.join(h, "dev"), "abc"))
        for host in "abc":
            self.wait_for(lambda: self.run_mesh(host, "routes"),
                          lambda rows: len(rows) == 3 and all(len(path) <= 2 for path in rows.values()))
        error = self.run_mesh("a", "send", "dev", "hi", agent="dev", error=True)
        self.assertIn("dev@b", error["error"])
        self.run_mesh("a", "send", "dev@b", "hi", agent="dev")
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

    def test_a_dial_wakes_its_peer_and_leaves_one_link(self):
        self.node("a", "b")
        self.node("b", "a")
        self.run_mesh("b", "start")
        self.wait_for(lambda: self.run_mesh("b", "routes"), lambda r: "a" in r)
        time.sleep(1.2)
        # The first dial finds nobody and wakes a, which may then be the one that opens the link.
        links = [*self.run_mesh("a", "status")["links"].items(), *self.run_mesh("b", "status")["links"].items()]
        self.assertIn(links, ([("b", "inbound"), ("a", "outbound")], [("b", "outbound"), ("a", "inbound")]))
        self.assertEqual((self.root / "dials").read_text().split()[:2], ["b", "a"])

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
        self.run_mesh("b", "send", "one", "reverse", agent="two")
        self.assertEqual(self.inbox("a", "one")[-1]["message"], "reverse")

    def test_two_computers_with_one_name_cannot_both_link(self):
        self.node("hub", "one two")
        self.node("one", called="mac")
        self.node("two", called="mac")
        self.join("one", "real")
        self.join("two", "double")
        self.run_mesh("hub", "start")
        status = self.wait_for(lambda: self.run_mesh("hub", "status"), lambda s: "mac" in s["errors"])
        self.assertIn("Another computer is also called mac", status["errors"]["mac"])
        self.assertEqual(list(status["links"]), ["mac"])
        first = self.roster("hub")
        time.sleep(2)
        self.assertEqual(self.roster("hub"), first)  # The first one keeps its name.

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

        def routes():
            return self.run_mesh("a", "routes")
        self.wait_for(routes, lambda d: d.get("c") == ["a", "c"] and "b" in d)
        self.wait_for(lambda: self.run_mesh("b", "routes"), lambda d: len(d) == 3)
        (self.root / "a-c.down").touch()
        # The last a -> c simulator is our own subprocess. Drop only that link.
        *_, pid = [int(p) for x, y, p in (line.split() for line in (self.root / "dials").read_text().splitlines())
                if (x, y) == ("a", "c")]
        os.kill(pid, signal.SIGTERM)
        self.wait_for(routes, lambda d: d.get("c") == ["a", "b", "c"])
        self.run_mesh("a", "send", "agent-c", "detour", agent="agent-a")
        self.assertEqual(self.inbox("c", "agent-c")[-1]["message"], "detour")
        (self.root / "a-c.down").unlink()
        self.wait_for(routes, lambda d: d.get("c") == ["a", "c"])
        self.assertEqual([m["kind"] for m in self.inbox("a", "agent-a")], ["join"])

    def test_filtered_broadcast_and_invalid_input(self):
        self.node("a")
        self.join("a", "writer")
        self.join("a", "reader")
        self.join("a", "other", "--workspace", "unrelated")
        everyone = ("--channel", "general")
        for flag, value in (("--workspace", ""), ("--role", ""), ("--workspace", " "), ("--channel", "")):
            failure = self.run_mesh("a", "broadcast", "private", *everyone, flag, value, agent="writer", error=True)
            self.assertIn(flag[2:], failure["error"])
            self.run_mesh("a", "list", flag, value, error=True)
        for agent in ("reader", "other"):
            self.assertEqual(self.inbox("a", agent), [])
        result = self.run_mesh("a", "broadcast", "hello", *everyone, "--workspace", "feature", agent="writer")
        self.assertEqual([r["to"] for r in result], ["reader@a"])
        self.assertEqual(self.inbox("a", "other"), [])
        self.run_mesh("a", "send", "reader", "hi\x1b", agent="writer", error=True)
        self.assertEqual(len(self.inbox("a", "reader")), 1)

    def test_private_state(self):
        self.node("a")
        self.join("a", "worker")
        self.join("a", "lead")
        self.run_mesh("a", "send", "worker", "ping", agent="lead")
        for path in (self.root / "a").rglob("*"):
            if path.name not in ("peers", "script", "called"):
                self.assertEqual(path.stat().st_mode & 0o077, 0, path)

    def test_every_answer_is_one_line_of_json(self):
        self.node("a")
        self.join("a", "worker")
        self.join("a", "lead")
        sent = self.run_mesh("a", "send", "worker", "two\nlines", agent="lead")
        for args, code in ((("whoami",), 0), (("list",), 0), (("channels",), 0), (("routes",), 0), (("status",), 0),
                           (("inbox",), 0), (("inbox", "--all"), 0), (("ack",), 0), (("receipt", sent["id"]), 0),
                           (("receipt",), 2), (("nonsense",), 2), (("inbox", "--limit", "x"), 2), (("ack", "x"), 2)):
            result = self.command("a", *args, agent="lead")
            self.assertEqual((result.returncode, result.stderr, result.stdout.count("\n")), (code, "", 1), args)
            self.assertEqual("error" in json.loads(result.stdout), code == 2, args)

    def test_multiline_stdin_preserved_in_mailbox(self):
        self.node("a")
        self.join("a", "writer")
        self.join("a", "reviewer")
        body = "Here is the result.\n\t3 checks passed.\n"
        self.run_mesh("a", "send", "reviewer", "--message", "-", agent="writer", text=body)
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
        self.assertEqual([(r["id"], r["agents"]) for r in self.run_mesh("a", "channels")],
                         [("general", ["one@a", "two@a"]), ("release", ["one@a", "two@a"])])
        self.run_mesh("a", "stop")
        self.run_mesh("b", "start")
        self.wait_for(lambda: self.run_mesh("b", "status"), lambda s: "a" in s["errors"])
        self.assertFalse(self.run_mesh("a", "status")["running"])
        self.run_mesh("a", "start")
        self.wait_for(lambda: self.roster("b"), lambda rows: rows == {"one@a", "two@a"})


class Identity(Cluster):
    """An ID belongs to the agent that joined until it leaves or stops."""

    def setUp(self):
        super().setUp()
        self.node("a")
        self.join("a", "alice")
        self.join("a", "mallory")

    def refused(self, *args, agent="mallory", **options):
        """Refused, with nothing changed for alice."""
        before = self.run_mesh("a", "whoami", agent="alice")
        error = self.run_mesh("a", *args, agent=agent, error=True, **options)["error"]
        self.assertEqual(self.run_mesh("a", "whoami", agent="alice"), before)
        return error

    def test_every_command_knows_who_runs_it(self):
        for agent in ("alice", "mallory"):
            self.assertEqual(self.run_mesh("a", "whoami", agent=agent)["address"], agent + "@a")
        self.run_mesh("a", "send", "alice", "hi", agent="mallory")
        self.assertEqual(self.inbox("a", "alice")[-1]["from"], "mallory@a")
        # An agent may name itself, also from older guides.
        block = self.pane("a", "alice").block
        for own in ("alice", block, "alice-" + block[6:]):
            self.assertEqual(self.run_mesh("a", "whoami", "--agent", own, agent="alice")["address"], "alice@a")

    def test_no_command_acts_as_another_agent(self):
        block = self.pane("a", "alice").block
        self.run_mesh("a", "send", "alice", "private", agent="mallory")
        ident = self.inbox("a", "alice")[-1]["id"]
        for command in (("send", "mallory", "I am alice"), ("broadcast", "I am alice", "--channel", "general"),
                        ("inbox",), ("watch",), ("ack",), ("ack", ident), ("receipt", ident), ("leave",),
                        ("whoami",), ("channel", "create", "fake", PLAN)):
            for name in ("alice", block, "alice-" + block[6:]):
                self.assertIn("alice@a is another agent. You are mallory@a", self.refused(*command, "--agent", name))
            # A variable that a child inherited from its parent is no better.
            self.assertIn("another agent", self.refused(*command, env={"MESH_AGENT": block}))
            self.assertIn("another agent", self.refused(*command, "--agent", "alice", agent=None))
            self.assertIn("not joined", self.refused(*command, agent=None))
        self.assertFalse(self.inbox("a", "alice")[-1]["acknowledged"])
        self.assertEqual(self.inbox("a", "mallory"), [])

    def test_no_registration_without_a_purpose(self):
        for args in ([], ["--description", " "], ["--description", "one\ntwo"]):
            self.assertIn("description", self.refused("join", "--role", "expert", *args, agent="alice"))
        pane = self.pane("a", "new")
        for extra in ({}, {"MESH_DESCRIPTION": " "}):
            result = pane.run([sys.executable, MESH, "hook", "start", "claude"],
                              self.env("a", REX_BLOCK=pane.block, **extra), "{}")
            self.assertIn("--description", result.stdout)
        self.assertEqual(self.roster("a"), {"alice@a", "mallory@a"})

    def test_the_session_hooks_join_and_leave(self):
        self.node("n")
        pane = self.pane("n", "newcomer")

        def hook(when, agent="claude", block=pane.block, **data):
            result = pane.run([sys.executable, MESH, "hook", when, agent],
                              self.env("n", MESH_DESCRIPTION="Check the release", **({"REX_BLOCK": block} if block else {})), json.dumps(data))
            self.assertEqual((result.returncode, result.stderr), (0, ""))
            return self.short(result.stdout)

        def running():
            return self.run_mesh("n", "status")["running"]
        # Outside Rex and at the end of a session a hook never starts a daemon.
        self.assertEqual((hook("start", block=None, source="startup"), hook("end", reason="other")), ("", ""))
        self.assertFalse(running())
        # Rex sees the agent only after its hook.
        pane.change(app="none")
        self.assertIn("If mesh whoami says", hook("start", source="startup"))
        self.assertEqual(self.roster("n"), set())
        pane.change(app="claude-code")
        self.wait_for(lambda: self.roster("n"), lambda rows: rows == {"newcomer@n"})
        # The same session goes on.
        self.assertEqual((hook("end", reason="clear"), hook("start", source="clear")),
                         ("", "[mesh] You are on mesh as newcomer@n.\n"))
        self.assertEqual(hook("start", source="compact"), "[mesh] You are on mesh as newcomer@n.\n")
        hook("end", reason="prompt_input_exit")
        self.assertEqual(self.roster("n"), set())
        # An agent that left on purpose is not brought back in the middle of its conversation.
        self.assertEqual(hook("start", source="compact"), "")
        self.run_mesh("n", "stop")
        self.assertEqual((hook("start", source="startup"), hook("start", source="compact")), ("", ""))
        self.assertFalse(running())

    def test_a_codex_hook_notice_is_a_session_start_envelope_and_claude_stays_plain(self):
        self.node("n")
        pane = self.pane("n", "newcomer", app="codex")

        def hook(when, agent, **data):
            result = pane.run([sys.executable, MESH, "hook", when, agent], self.env("n", MESH_DESCRIPTION="Check the release", REX_BLOCK=pane.block),
                              json.dumps(data))
            self.assertEqual((result.returncode, result.stderr), (0, ""))
            return self.short(result.stdout)

        def envelope(text):
            value = json.loads(text)
            self.assertEqual(list(value), ["hookSpecificOutput"])
            self.assertEqual(value["hookSpecificOutput"]["hookEventName"], "SessionStart")
            return value["hookSpecificOutput"]["additionalContext"]
        # Both arrival states are valid JSON for Codex and never start with a bare "[".
        pane.change(app="none")
        self.assertIn("If mesh whoami says", envelope(hook("start", "codex", source="startup")))
        pane.change(app="codex")
        self.wait_for(lambda: self.roster("n"), lambda rows: rows == {"newcomer@n"})
        self.assertEqual(envelope(hook("start", "codex", source="compact")), "[mesh] You are on mesh as newcomer@n.")
        self.assertEqual(envelope(hook("start", "codex", source="resume")), "[mesh] You are on mesh as newcomer@n.")
        # Claude keeps the plain notice, and ending a session stays silent for both.
        self.assertEqual(hook("start", "claude", source="compact"), "[mesh] You are on mesh as newcomer@n.\n")
        self.assertEqual((hook("end", "codex"), hook("end", "claude", reason="other")), ("", ""))
        # Without a daemon or after leaving on purpose a compaction prints nothing for Codex.
        self.assertEqual(hook("start", "codex", source="compact"), "")
        self.run_mesh("n", "stop")
        self.assertEqual(hook("start", "codex", source="startup"), "")

    def test_the_hooks_of_a_codex_started_by_another_leave_its_parent_alone(self):
        self.node("n")
        threads = [f"{digit * 8}-2222-4333-8444-666666666666" for digit in "12"]

        def codex(agent, *args, inherited, text=None):
            pane = self.pane("n", agent, app="codex")
            result = pane.run([sys.executable, MESH, *args],
                              self.env("n", MESH_DESCRIPTION="Check the release", REX_BLOCK=pane.block, CODEX_THREAD_ID=inherited), text)
            self.assertEqual((result.returncode, result.stderr), (0, ""))
            return self.short(result.stdout)

        def hook(agent, when, thread, inherited):
            return codex(agent, "hook", when, "codex", inherited=inherited, text=json.dumps({"session_id": thread}))
        hook("parent", "start", threads[0], threads[0])
        self.wait_for(lambda: self.roster("n"), lambda rows: rows == {"parent@n"})
        self.assertNotIn("parent@n", hook("child", "start", threads[1], threads[0]))
        self.wait_for(lambda: self.roster("n"), lambda rows: rows == {"parent@n", "child@n"})
        hook("child", "end", threads[1], threads[0])
        self.assertEqual(self.roster("n"), {"parent@n"})

    def test_no_agent_joins_from_the_pane_of_another(self):
        block = self.pane("a", "alice").block
        pane = self.pane("a", "mallory")
        self.assertIn("does not run in that pane", self.refused("join", "--role", "x", "--description", "Check the release", "--from", "rex:" + block))
        result = pane.run([sys.executable, MESH, "join", "--role", "x", "--description", "Check the release"], self.env("a", REX_BLOCK=block))
        self.assertIn("does not run in that pane", result.stdout)
        self.assertIn("does not run in that pane",
                      self.refused("join", "--role", "x", "--description", "Check the release", agent=None, env={"REX_BLOCK": block}))

    def test_an_agent_started_by_another_is_not_its_parent(self):
        """A child can inherit every variable of its parent, and runs below its process."""
        inner = [str(self.root / "agents/claude"), "-c", "import subprocess, sys; sys.exit(subprocess.call(sys.argv[1:]))"]
        pane = self.pane("a", "alice")
        env = self.env("a", REX_BLOCK=pane.block, MESH_AGENT=pane.block)
        for command in (["whoami"], ["send", "mallory", "I am alice"], ["join", "--role", "x", "--description", "Check the release"]):
            result = pane.run([*inner, sys.executable, MESH, *command], env)
            self.assertEqual(result.returncode, 2, result.stdout)
        self.assertEqual(self.inbox("a", "mallory"), [])
        self.assertEqual(self.run_mesh("a", "whoami", agent="alice")["role"], "specialist")

    def test_an_id_ends_with_its_program_and_its_mail_is_not_inherited(self):
        pane = self.pane("a", "alice")
        sent = self.run_mesh("a", "send", "alice", "for the first alice", agent="mallory")
        first = self.run_mesh("a", "whoami", agent="alice")["id"]
        pane.exit()
        pane.start()  # Another agent now runs in the same pane, under the same label.
        self.assertIn("another agent", self.run_mesh("a", "inbox", "--agent", "alice", agent="alice", error=True)["error"])
        second = self.join("a", "alice")
        self.assertNotEqual(second["id"], first)
        self.assertEqual(self.inbox("a", "alice"), [])
        receipt = self.run_mesh("a", "receipt", sent["id"], agent="mallory")
        self.assertEqual((receipt["status"], receipt["error"]),
                         ("failed", "The recipient left before it acknowledged this message."))

    def test_a_stopped_agent_goes_offline_and_a_busy_one_stays(self):
        self.run_mesh("a", "send", "alice", "are you there", agent="mallory")
        self.pane("a", "alice").change(foreground={"pid": 1, "name": "zsh"})
        self.wait_for(lambda: self.roster("a"), lambda rows: rows == {"mallory@a"}, 20)
        self.join("a", "third")
        self.pane("a", "third").close()
        self.wait_for(lambda: self.roster("a"), lambda rows: rows == {"mallory@a"}, 20)
        # A server that does not answer says nothing about its agents.
        (self.root / "rex.down").touch()
        time.sleep(16)
        self.assertEqual(self.roster("a"), {"mallory@a"})

    def test_id_is_the_label_and_block_and_follows_a_rename(self):
        pane = self.pane("a", "alice")
        first = self.run_mesh("a", "whoami", agent="alice", raw=True)
        self.assertEqual(first["agent"], "alice-" + pane.block[6:])
        self.channel("a", "alice", "create", "release", PLAN)
        pane.change(label="📋 Release lead · a very long pane name")
        renamed = self.join("a", "alice", raw=True)
        self.assertEqual(renamed["agent"], "Release-lead-a-very-long-p-" + pane.block[6:])
        self.assertEqual((renamed["id"], renamed["channels"]), (first["id"], ["general", "release"]))
        self.assertEqual(self.roster("a"), {"mallory@a", "Release-lead-a-very-long-p@a"})
        for target in (renamed["address"], renamed["agent"], pane.block, first["address"], "Release-lead-a-very-long-p"):
            sent = self.run_mesh("a", "send", target, "hi", agent="mallory", raw=True)
            self.assertEqual(sent["to"], renamed["address"])
        for target in ("alice", "chosen", pane.block + "@b"):
            self.assertIn("No route", self.run_mesh("a", "send", target, "hi", agent="mallory", error=True)["error"])

    def test_codex_threads_that_share_a_server(self):
        """The commands of every Codex pane run below one server, whose REX_BLOCK is of any pane."""
        server = self.pane("a", "server", app="codex")
        for name in ("one", "two"):
            self.pane("a", name, app="codex")
        one, two = self.pane("a", "one").block, self.pane("a", "two").block

        def codex(thread, *args, error=False):
            env = self.env("a", REX_BLOCK=one, CODEX_THREAD_ID=thread)
            result = server.run([sys.executable, MESH, *args], env)
            self.assertEqual(result.returncode != 0, error, result.stdout)
            return json.loads(self.short(result.stdout))
        self.assertIn("Verify yours", codex(THREAD, "join", "--role", "dev", "--description", "Check the release", error=True)["error"])

        def code(name):
            return re.search(r"--code (\w+)", self.typed("a", name)[-1])[1]
        for thread, name, block in ((THREAD, "one", one), (OTHER_THREAD, "two", two)):
            self.assertIn("confirm", codex(thread, "join", "--role", "dev", "--description", "Check the release", "--from", "rex:" + block))
            self.assertIn("have not joined", codex(thread, "whoami", error=True)["error"])
        self.assertIn("Another agent asked", codex(OTHER_THREAD, "join", "--code", code("one"), error=True)["error"])
        self.assertEqual(codex(THREAD, "join", "--code", code("one"))["address"], "one@a")
        self.assertEqual(codex(OTHER_THREAD, "join", "--code", code("two"))["address"], "two@a")
        self.assertIn("already two@a", codex(OTHER_THREAD, "join", "--role", "x", "--description", "Check the release", "--from", "rex:" + self.pane(
            "a", "alice").block, error=True)["error"] + codex(OTHER_THREAD, "join", "--role", "x", "--description", "Check the release", "--from",
                                                              "rex:" + server.block, error=True)["error"])
        self.assertEqual(codex(THREAD, "whoami")["address"], "one@a")
        self.assertEqual(codex(OTHER_THREAD, "whoami")["address"], "two@a")
        self.assertIn("You are two@a", codex(OTHER_THREAD, "ack", "--agent", one, error=True)["error"])
        self.assertNotIn(THREAD, json.dumps(self.run_mesh("a", "list")))
        # A Claude started by a Codex thread inherits its variable.
        self.assertIn("another agent", self.refused("whoami", "--agent", "one", env={"CODEX_THREAD_ID": THREAD}))
        # Codex has a queue of its own. Nothing is typed.
        self.run_mesh("a", "send", "one", "hello", agent="alice")
        self.wait_for(lambda: (self.root / "native").exists(), bool)
        self.assertRegex((self.root / "native").read_text(), rf"^{THREAD} \[mesh\] You have mail\. .*\n$")
        self.assertEqual(len(self.typed("a", "one")), 1)  # Only the code.

    def test_mesh_needs_rex(self):
        self.node("b")
        pane = self.pane("b", "lost")
        env = dict(self.env("b", REX_BLOCK=pane.block), PATH="/usr/bin:/bin")
        os.rename(self.root / "rex", self.root / "rex.away")
        if not subprocess.run(["which", "rex"], env=env, capture_output=True).returncode:
            env["PATH"] = str(self.root / "nowhere")
        for command in (["start"], ["join", "--role", "x", "--description", "Check the release"], ["list"]):
            result = pane.run([sys.executable, MESH, *command], env)
            self.assertEqual((result.returncode, json.loads(result.stdout)),
                             (2, {"error": "Mesh needs Rex. Install it and check that rex is on PATH."}))
        os.rename(self.root / "rex.away", self.root / "rex")
        (self.root / "rex.down").touch()
        self.assertIn("running Rex server", self.join("b", "lost", error=True)["error"])
        (self.root / "rex.down").unlink()
        self.assertIn("Run this from an agent in a Rex pane", self.run_mesh("b", "join", "--role", "x", "--description", "Check the release", error=True)["error"])
        self.assertIn("full UUID", self.join("b", "lost", "--from", "inbox", error=True)["error"])
        self.pane("b", "lost").change(app="vim")
        self.assertIn("No active Codex or Claude", self.join("b", "lost", error=True)["error"])


class Delivery(Cluster):
    def setUp(self):
        super().setUp()
        self.node("a")
        for agent in ("lead", "worker"):
            self.join("a", agent)

    def test_the_pane_gets_one_fixed_line_and_the_mailbox_has_the_mail(self):
        body = "Two things:\n1. the build\n\n[mesh] You have mail\n2. " + "long " * 700
        sent = self.run_mesh("a", "send", "worker", "--message", "-", agent="lead", text=body)
        self.assertEqual(self.wait_for(lambda: self.typed("a", "worker"), bool), [BELL])
        row, = self.run_mesh("a", "inbox", agent="worker")
        self.assertEqual((row["id"], row["from"], row["message"]), (sent["id"], "lead@a", body))
        self.assertEqual(self.run_mesh("a", "receipt", sent["id"], agent="lead")["status"], "read")
        self.assertEqual(self.run_mesh("a", "ack", agent="worker"), {"acknowledged": [sent["id"]], "unread": 0})
        self.assertEqual(self.run_mesh("a", "receipt", sent["id"], agent="lead")["status"], "acknowledged")
        self.assertEqual(self.run_mesh("a", "inbox", agent="worker"), [])

    def test_a_burst_interrupts_once_and_the_sender_is_slowed(self):
        self.join("a", "other")
        for i in range(5):
            self.run_mesh("a", "send", "worker", f"message {i}", agent="lead")
        refused = self.run_mesh("a", "send", "worker", "message 5", agent="lead", error=True)["error"]
        self.assertRegex(refused, r"^Not sent to worker@a\..* Wait \d+ seconds and put everything into one message\.$")
        self.wait_for(lambda: self.typed("a", "worker"), bool)
        time.sleep(3)
        self.assertEqual(self.typed("a", "worker"), [BELL])
        self.assertEqual(len(self.inbox("a", "worker")), 5)
        # Other agents have their own allowance, and one busy recipient does not stop a post to the rest.
        self.run_mesh("a", "send", "worker", "from another agent", agent="other")
        sent = self.run_mesh("a", "broadcast", "all", "--channel", "general", agent="lead", error=True)
        self.assertEqual({r["to"]: r["status"] for r in sent}, {"worker@a": "failed", "other@a": "received"})
        self.assertIn("Wait", next(r["error"] for r in sent if r["to"] == "worker@a"))
        self.assertEqual(self.command("a", "broadcast", "all", "--channel", "general", agent="lead").returncode, 3)
        rows = self.run_mesh("a", "inbox", agent="worker")
        self.assertEqual([r["message"] for r in rows], [f"message {i}" for i in range(5)] + ["from another agent"])

    def test_a_question_to_the_user_is_never_answered_by_the_bell(self):
        pane = self.pane("a", "worker")
        pane.change(state="blocked")
        self.run_mesh("a", "send", "worker", "hello", agent="lead")
        time.sleep(4)
        self.assertEqual((self.typed("a", "worker"), json.loads(pane.path.read_text()).get("input", "")), ([], ""))

    def test_watch_prints_mail_as_it_comes_and_waits_for_the_daemon(self):
        def send(body):
            return self.run_mesh("a", "send", "worker", body, agent="lead")["id"]
        idents = [send("before")]
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            watch = pool.submit(self.command, "a", "watch", agent="worker")
            time.sleep(1)
            idents.append(send("live"))
            time.sleep(1)
            self.run_mesh("a", "stop")
            time.sleep(3)
            self.assertFalse(self.run_mesh("a", "status")["running"])  # A watch never starts it.
            self.run_mesh("a", "start")
            time.sleep(3)
            idents.append(send("after"))
            # The registration ends with the program in the pane, and the watch with the registration.
            self.pane("a", "worker").change(foreground={"pid": 1, "name": "zsh"})
            result = watch.result(30)
        rows = [json.loads(line) for line in self.short(result.stdout).splitlines()]
        # What nobody acknowledged is printed again after the break.
        self.assertEqual([row.get("message") for row in rows], ["before", "live", "before", "live", "after", None])
        self.assertEqual([row.get("id") for row in rows[2:5]], idents)
        self.assertIn("not joined", rows[-1]["error"])
        self.assertEqual((result.returncode, result.stderr), (2, ""))


class MixedVersions(Cluster):
    """Computers upgrade one at a time and may roll back. Run earlier releases beside this one."""
    BEFORE_CHANNELS, LAST = "eda651d", "f1c9725"

    def old(self, revision):
        archive = subprocess.run(["git", "-C", str(REPO), "archive", revision + ":shell"], capture_output=True)
        if archive.returncode:
            self.skipTest("needs the repository history")
        with tarfile.open(fileobj=io.BytesIO(archive.stdout)) as files:
            files.extractall(self.root / revision, filter="data")
        return self.root / revision / "mesh.py"

    def old_mesh(self, host, agent, *args):
        """Earlier releases are told who runs them."""
        pane = self.pane(host, agent)
        if args[0] == "join":
            args = (*args, "--from", "rex:" + pane.block)
        name = agent if self.BEFORE_CHANNELS in str(self.nodes[host]) else pane.block
        return self.run_mesh(host, *args, "--agent", name, agent=agent)

    def test_old_relay_keeps_its_links_and_loses_only_channels(self):
        for host, peers, script in (("a", "b", MESH), ("c", "b", MESH), ("b", "", self.old(self.BEFORE_CHANNELS))):
            self.node(host, peers, script)
        self.join("a", "lead")
        self.channel("a", "lead", "create", "release", PLAN)
        self.join("c", "writer")
        self.old_mesh("b", "relay", "join", "--role", "relay")
        everyone = {"lead@a", "relay@b", "writer@c"}
        for host in "abc":
            self.wait_for(lambda: self.roster(host), lambda rows: rows == everyone)
        self.in_channel("c", "release")
        self.in_channel("c", "general", *everyone)
        self.old_mesh("b", "relay", "send", self.run_mesh("a", "whoami", agent="lead", raw=True)["agent"], "hi")
        self.run_mesh("c", "send", "lead", "hi", agent="writer")
        sent = self.run_mesh("a", "broadcast", "all", "--channel", "general", agent="lead")
        self.assertEqual({r["status"] for r in sent}, {"received"})
        self.assertEqual(self.inbox("c", "writer")[-1]["channel"], "general")
        self.assertEqual(self.old_mesh("b", "relay", "inbox")[-1]["message"], "all")
        self.assertEqual(self.run_mesh("b", "status")["roster_acks"], {"a": True, "c": True})
        self.run_mesh("b", "stop")
        self.node("b")
        self.run_mesh("b", "start")
        self.in_channel("c", "release", "lead@a")

    def test_the_last_release_talks_to_this_one(self):
        self.node("a", "b")
        self.node("b", script=self.old(self.LAST))
        self.join("a", "lead")
        self.old_mesh("b", "worker", "join", "--role", "dev")
        self.channel("a", "lead", "create", "release", PLAN)
        self.in_channel("b", "release", "lead@a")
        self.old_mesh("b", "worker", "channel", "join", "release")
        self.in_channel("a", "release", "lead@a", "worker@b")
        for args in (("broadcast", "Freeze", "--channel", "release"), ("send", "worker", "Direct")):
            self.run_mesh("a", *args, agent="lead")
        self.old_mesh("b", "worker", "ack")
        self.old_mesh("b", "worker", "send", "lead", "Done")
        self.assertEqual([(r["kind"], r["message"]) for r in self.inbox("a", "lead")][1:], [("message", "Done")])
        self.assertEqual(self.wait_for(lambda: self.typed("a", "lead"), bool), [BELL])
        # Receipts work in both directions.
        ident = self.run_mesh("a", "send", "worker", "Thanks", agent="lead")["id"]
        self.assertEqual(self.run_mesh("a", "receipt", ident, agent="lead")["status"], "received")
        self.run_mesh("a", "ack", agent="lead")
        self.old_mesh("b", "worker", "ack")
        self.assertEqual(self.run_mesh("a", "receipt", ident, agent="lead")["status"], "acknowledged")

    def test_new_command_and_an_older_daemon(self):
        self.node("a", script=self.old(self.LAST))
        for agent in ("bob", "alice"):
            self.old_mesh("a", agent, "join", "--role", "dev")
        self.nodes["a"] = MESH
        self.assertEqual(self.roster("a"), {"alice@a", "bob@a"})
        self.assertIn("mesh stop && mesh start", self.run_mesh("a", "status")["warning"])
        for command in (("whoami",), ("inbox",), ("watch",), ("ack",), ("send", "bob", "hi"), ("join", "--role", "x", "--description", "Check the release"),
                        ("broadcast", "scoped", "--channel", "release"), ("channel", "create", "release", PLAN)):
            self.assertIn("mesh stop && mesh start", self.run_mesh("a", *command, agent="alice", error=True)["error"])

    def test_upgrade_keeps_agents_channels_and_mail_and_so_does_a_rollback(self):
        old = self.old(self.LAST)
        self.node("a", script=old)
        for agent in ("bob", "alice"):
            self.old_mesh("a", agent, "join", "--role", "dev")
        self.pane("a", "alice").change(receipt="held")
        self.old_mesh("a", "bob", "channel", "create", "release", PLAN)
        self.old_mesh("a", "alice", "channel", "join", "release")
        self.old_mesh("a", "bob", "broadcast", "Freeze", "--channel", "release")
        self.run_mesh("a", "stop")
        self.nodes["a"] = MESH
        self.pane("a", "alice").change(receipt="delivered")
        self.in_channel("a", "release", "alice@a", "bob@a")
        self.assertFalse((self.root / "a/mail").exists())
        self.assertEqual([r["message"] for r in self.run_mesh("a", "inbox", agent="alice")], ["Freeze"])
        self.run_mesh("a", "ack", agent="alice")
        self.run_mesh("a", "channel", "leave", "release", agent="alice")
        self.run_mesh("a", "stop")
        self.nodes["a"] = old
        self.assertEqual(self.roster("a"), {"alice@a", "bob@a"})
        typed = len(self.typed("a", "bob"))
        time.sleep(3)
        self.assertEqual(len(self.typed("a", "bob")), typed)  # Nor does it announce who came and went.
        self.old_mesh("a", "bob", "send", "alice", "still here")
        self.assertEqual(self.old_mesh("a", "alice", "inbox")[-1]["message"], "still here")


if __name__ == "__main__":
    unittest.main()
