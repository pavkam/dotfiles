"""Check the directory, the network and the mailbox in one process, on a backend without panes."""
import asyncio
import json
import os
import re
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mesh_rig import Fake, caller  # noqa: E402
from meshlib import MAX_CHANNELS, MeshError, Unreachable, destinations, new_id  # noqa: E402
from meshlib import identity  # noqa: E402
from meshlib.backend import Gone, Unconfirmed  # noqa: E402
from meshlib.directory import (CHANNEL_IDLE, HELD_MOST, NOTICE_EVERY, ROUTE_GRACE, BATCH, CODE_FOR,  # noqa: E402
                               Directory)
from meshlib.identity import Caller, Process  # noqa: E402
from meshlib.network import HEARTBEAT, Link, path_of  # noqa: E402
from meshlib.rex import NoAction, Rex, queue_codex  # noqa: E402
from meshlib.store import ATTEMPTS, BURST, KEEP_FOR, PACE, REMIND_AFTER, RETRY_FOR, Store  # noqa: E402

WORK = "Use this channel to test"
THREAD = "11111111-2222-4333-8444-666666666666"


class Clock:
    """Time that a test moves. Asyncio keeps its own."""

    def __init__(self, test):
        self.ahead = 0
        real, wall = time.monotonic, time.time
        for module in ("directory", "store"):
            clock = mock.Mock(wraps=time)
            clock.monotonic = lambda: real() + self.ahead
            clock.time = lambda: wall() + self.ahead
            patch = mock.patch(f"meshlib.{module}.time", clock)
            patch.start()
            test.addCleanup(patch.stop)

    def move(self, seconds):
        self.ahead += seconds


class Case(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name) / "mail"
        self.backend = Fake()
        self.directory = Directory("here", ":memory:", self.folder, self.backend)
        self.store = self.directory.store
        self.addCleanup(self.store.db.close)
        self.callers = {}
        self.clock = Clock(self)
        self.source, self.target = [await self.member(label) for label in ("lead", "worker")]
        self.doc = self.directory.pair(self.source, self.target, "message", message="original", id=new_id())

    async def run_as(self, label, op, **args):
        return await self.directory.command({"op": op, **args}, self.callers[label])

    async def join(self, label):
        self.callers.setdefault(label, caller(label, 101 + len(self.callers)))
        joined = await self.run_as(label, "join", role="dev", description="")
        return self.directory.registered(joined["id"])

    async def member(self, label):
        """Join the mesh and a channel, because only channels have presence notices."""
        joined = await self.join(label)
        exists = any(row["id"] == "work" for row in self.directory.channels())
        await self.run_as(label, "channel", action="join" if exists else "create", name="work", description=WORK)
        return self.directory.registered(joined["id"])

    def remote(self, label, host="peer", channels=("general",)):
        return dict(self.source, address=f"{label}-1@{host}", agent=label + "-1", host=host, id=new_id(),
                    channels={c: WORK for c in channels}, **{"from": f"fake:{label}"})

    def see(self, *members, hosts=("peer",)):
        """What the network reports about other computers."""
        self.directory.update([*self.directory.local(), *members], {"here", *hosts})

    def delivery(self, member):
        return [r["delivery"] for r in self.store.inbox(member["id"], 50) if r["kind"] == "message"]

    async def tick(self):
        """One round of the delivery worker."""
        ready, _ = self.directory.due()
        await asyncio.gather(*(self.directory.push(ident, rows) for ident, rows in ready.items()))

    def mail(self, index=-1):
        """The file named by a notice."""
        return Path(self.backend.typed[index][1].rpartition(": ")[2]).read_text()


class Protocol(Case):
    async def test_agents_from_before_channels_are_only_in_general(self):
        directory = self.directory
        old = self.remote("old")
        del old["channels"]
        directory.update(directory.local() + [directory.validate(old, "peer")], {"here", "peer"})
        general, work = directory.channels()
        self.assertIn("old-1@peer", general["agents"])
        self.assertEqual(work["agents"], [self.source["address"], self.target["address"]])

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
        for i in range(MAX_CHANNELS - len(self.source["channels"])):
            await self.run_as("lead", "channel", action="create", name=f"c{i}", description=WORK)
        with self.assertRaisesRegex(MeshError, "up to"):
            await self.run_as("lead", "channel", action="create", name="extra", description=WORK)

    async def test_channels_created_at_once_on_two_hosts_agree(self):
        remote = self.remote("alpha", channels=("general", "work"))
        remote["address"], remote["channels"]["work"] = "alpha@peer", "Use this channel to do something else"
        self.see(remote)
        work = self.directory.channels()[1]
        self.assertEqual(work["description"], "Use this channel to do something else")
        self.assertEqual(work["agents"], ["alpha@peer", self.source["address"], self.target["address"]])

    async def test_channel_messages_do_not_reach_an_agent_that_left(self):
        directory = self.directory
        await self.run_as("worker", "channel", action="leave", name="work")
        with self.assertRaisesRegex(MeshError, "left work"):
            await directory.receive("here", dict(self.doc, channel="work"))
        await directory.receive("here", dict(self.doc, channel="general"))
        self.assertEqual(self.store.inbox(self.target["id"], 10)[-1]["channel"], "general")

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
        row, = self.store.inbox(self.target["id"], 10)
        self.assertEqual((row["kind"], row["from"]), ("join", "remote@peer"))
        with self.assertRaises(MeshError):
            link.receive(dict(frame, revision=3))
        link.last_progress -= 3 * HEARTBEAT
        link.heartbeat()
        writer.close.assert_called_once()

    async def test_routing_gap_does_not_invent_departures_or_hide_new_peers(self):
        directory = self.directory
        remote = self.remote("remote", channels=("general", "work"))

        def notices(member):
            return [r["kind"] for r in self.store.inbox(member["id"], 20) if r["from"] == remote["address"]]

        self.see(remote)
        self.see(hosts=())
        with self.assertRaises(MeshError):
            directory.resolve("remote")  # The route goes away immediately.
        newcomer = await self.member("new")
        self.see(remote)
        self.assertEqual(notices(self.target), ["join"])
        self.assertEqual(notices(newcomer), ["join"])
        self.see()
        self.assertEqual(notices(self.target), ["join", "leave"])  # Explicit leave.
        self.see(remote)
        self.see(hosts=())
        self.clock.move(ROUTE_GRACE + 1)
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
        row = self.store.next_pending(target)
        self.assertEqual(row["id"], result["id"])
        await directory.transmit(json.loads(row["document"]))
        self.assertEqual(self.store.receipt(self.source["id"], row["id"])["status"], "received")
        self.assertEqual(len(self.store.inbox(target, 10)), 1)
        self.assertFalse(self.store.pending_targets())

    async def test_stale_retries_do_not_reach_a_replacement(self):
        await self.run_as("worker", "leave")
        replacement = await self.join("worker")
        self.assertNotEqual(replacement["id"], self.target["id"])
        with self.assertRaises(MeshError):
            await self.directory.receive("here", self.doc)
        self.assertFalse(self.store.inbox(replacement["id"], 10))

    async def test_offline_route_cannot_starve_other_sends_or_acknowledgements(self):
        directory, store = self.directory, self.store
        for host in ["offline"] * 100 + ["back"]:
            remote = self.remote("worker", host)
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
        down, up = self.remote("worker", "down"), self.remote("worker", "up")
        self.see(down, up, hosts=("down", "up"))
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
        self.assertEqual((self.store.pending_count(), directory.flushing), (0, {}))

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
        self.assertEqual(self.store.receipt(self.source["id"], sent["id"])["status"], "received")

    async def test_broadcast_queues_for_members_behind_a_lost_route(self):
        member, outsider = self.remote("member", channels=("general", "work")), self.remote("outsider")

        async def post(**filters):
            rows = await self.run_as("lead", "broadcast", message="hi", channel="work", **filters)
            return {r["to"]: r["status"] for r in rows}

        self.see(member, outsider)
        self.see(hosts=())
        local = {self.target["address"]: "received"}
        self.assertEqual(await post(), {member["address"]: "pending", **local})
        self.assertEqual(await post(role="none"), {})
        self.assertNotIn(member["address"], [m["address"] for m in await self.run_as("lead", "list")])
        self.clock.move(RETRY_FOR + 1)
        self.assertEqual(await post(), local)
        # Its host is back without it, so it left.
        self.see()
        self.see(hosts=())
        self.assertEqual(await post(), local)

    async def test_peer_frames_cannot_issue_local_commands(self):
        for op in ("join", "leave", "stop", "inbox", "start", "whoami", "channel"):
            with self.assertRaises(MeshError):
                await self.directory.receive("here", dict(self.doc, op=op))
        with self.assertRaises(MeshError):
            await self.directory.receive("wrong", self.doc)
        with self.assertRaises(MeshError):
            path_of(["a", "b", "a"])
        self.assertEqual(len(self.directory.local()), 2)
        self.assertFalse(self.store.inbox(self.target["id"], 10))

    async def test_a_peer_cannot_send_as_an_agent_of_another_host(self):
        remote = self.remote("remote")
        self.see(remote, hosts=("peer", "evil"))
        for forged in (self.source, remote):
            doc = dict(self.directory.pair(forged, self.target, "message", message="hi", id=new_id()))
            with self.assertRaisesRegex(MeshError, "registration changed"):
                await self.directory.receive("evil", doc)
        self.assertFalse(self.store.inbox(self.target["id"], 10))
        doc = self.directory.pair(remote, self.target, "message", message="hi", id=new_id())
        self.assertEqual((await self.directory.receive("peer", doc))["status"], "received")


class Claims(Case):
    """Who may use an ID. The Rex side is in Panes below."""

    def code(self):
        return re.search(r"--code (\w+)", self.backend.asked[-1][1])[1]

    async def rival(self):
        """An agent the kernel cannot place, which says that it runs in the worker's pane."""
        self.callers["rival"] = caller("rival", 999)
        self.backend.unplaced.add(999)
        return await self.run_as("rival", "join", role="dev", description="", **{"from": self.target["from"]})

    async def test_only_the_agent_that_reads_a_pane_can_take_its_id(self):
        for days in range(3):
            self.assertEqual(await self.rival(), {"confirm": self.target["from"]})
            self.assertEqual(self.backend.asked[-1][0], self.target["from"])
            with self.assertRaisesRegex(MeshError, "not joined"):
                await self.run_as("rival", "whoami")
            # The line reaches the agent whose pane it is, and that agent cannot join the rival by mistake.
            with self.assertRaisesRegex(MeshError, "Another agent asked"):
                await self.run_as("worker", "join", code=self.code())
            self.assertEqual((await self.run_as("worker", "whoami"))["id"], self.target["id"])
            self.clock.move(86400)
        self.assertEqual(len(self.backend.asked), 3)

    async def test_a_new_thread_in_the_same_pane_joins_with_the_code(self):
        await self.run_as("lead", "send", to="worker", message="for the old thread")
        await self.rival()
        code = self.code()
        joined = await self.run_as("rival", "join", code=code)
        self.assertEqual((joined["from"], joined["role"]), (self.target["from"], "dev"))
        self.assertNotEqual(joined["id"], self.target["id"])
        self.assertIsNone(self.store.registration(self.target["id"]))
        self.assertEqual(await self.run_as("rival", "inbox", limit=10), [])
        with self.assertRaisesRegex(MeshError, "not valid"):
            await self.run_as("rival", "join", code=code)
        # It is known now, so an update needs no other code.
        self.assertEqual((await self.rival())["id"], joined["id"])
        self.assertEqual(len(self.backend.asked), 1)

    async def test_a_code_ends_and_is_not_typed_often(self):
        await self.rival()
        with self.assertRaisesRegex(MeshError, "join again in 3[01] seconds"):
            await self.rival()
        self.clock.move(NOTICE_EVERY)
        await self.rival()
        self.clock.move(CODE_FOR)
        for code in (self.code(), "made-up"):
            with self.assertRaisesRegex(MeshError, "not valid"):
                await self.run_as("rival", "join", code=code)
        # A notice and a code share one pace.
        await self.run_as("lead", "send", to="worker", message="hi")
        await self.tick()
        with self.assertRaisesRegex(MeshError, "just typed a line"):
            await self.rival()
        self.clock.move(NOTICE_EVERY)
        await self.rival()
        self.assertNotIn(self.target["id"], self.directory.due()[0])
        await self.run_as("lead", "send", to="worker", message="hi again")
        self.assertNotIn(self.target["id"], self.directory.due()[0])

    async def test_a_code_that_was_not_typed_leaves_nothing_behind(self):
        for outcome, error in (("held", "could not type"), ("retry", "could not type"), ("down", "Rex is down")):
            self.backend.outcomes = [outcome]
            with self.assertRaisesRegex(MeshError, error):
                await self.rival()
            self.assertEqual(self.directory.asked, {})
        self.backend.outcomes = ["unconfirmed"]
        await self.rival()
        self.assertEqual((await self.run_as("rival", "join", code=self.code()))["from"], self.target["from"])

    async def test_one_agent_has_one_id(self):
        with self.assertRaisesRegex(MeshError, "You are already worker-102@here. Run mesh leave"):
            await self.run_as("worker", "join", role="dev", description="", **{"from": "fake:elsewhere"})
        await self.run_as("worker", "leave")
        joined = await self.run_as("worker", "join", role="dev", description="", **{"from": "fake:elsewhere"})
        self.assertEqual(joined["address"], "worker-elsewhere@here")

    async def test_an_unanswered_agent_keeps_its_id_and_mail_until_it_stops(self):
        await self.run_as("lead", "send", to="worker", message="hello")
        await self.tick()
        for _ in range(3):
            self.clock.move(KEEP_FOR)
            self.store.prune()
            self.directory.sweep_mail()
        await self.directory.probe(self.target)
        self.assertEqual(len(self.store.unread(self.target["id"])), 1)
        self.assertIn("hello", self.mail())
        self.assertEqual((await self.run_as("worker", "ack"))[0]["status"], "acknowledged")
        self.clock.move(KEEP_FOR)
        self.store.prune()
        os.utime(Path(self.backend.typed[0][1].rpartition(": ")[2]), (0, 0))
        self.directory.sweep_mail()
        self.assertEqual((self.store.inbox(self.target["id"], 10), list(self.folder.iterdir())), ([], []))
        with mock.patch.object(self.backend, "check", side_effect=MeshError("Rex timed out")):
            with self.assertLogs(level="WARNING"):
                await self.directory.probe(self.target)
        self.assertTrue(self.directory.registered(self.target["id"]))
        self.backend.gone.add(self.target["from"])
        await self.directory.probe(self.target)
        self.assertIsNone(self.directory.registered(self.target["id"]))
        self.assertEqual([r["kind"] for r in self.store.inbox(self.source["id"], 10)], ["leave"])  # The join was days ago.


class Traffic(Case):
    async def test_one_notice_covers_everything_that_waits(self):
        other = await self.join("other")
        await self.run_as("lead", "send", to="worker", message="first")
        await self.tick()
        self.assertEqual([where for where, _ in self.backend.typed], [self.target["from"]])
        for label, body in (("lead", "second"), ("lead", "third"), ("other", "fourth")):
            await self.run_as(label, "send", to="worker", message=body)
        await self.tick()
        self.clock.move(NOTICE_EVERY - 1)
        await self.tick()
        self.assertEqual(len(self.backend.typed), 1)
        self.assertEqual(self.delivery(self.target), ["delivered", "pending", "pending", "pending"])
        self.clock.move(1)
        await self.tick()
        self.assertEqual(len(self.backend.typed), 2)
        self.assertRegex(self.backend.typed[-1][1], r"^\[mesh\] 3 direct messages from lead-101@here and 1 more\. Read")
        text = self.mail()
        for body in ("second", "third", "fourth", other["address"], self.source["address"]):
            self.assertIn(body, text)
        self.assertNotIn("first", text)
        self.assertEqual(self.delivery(self.target), ["delivered"] * 4)

    async def test_an_hour_of_chatter_stays_within_the_limits(self):
        """Ten agents that never stop talking to one another, the worst flood there is."""
        labels = ["lead", "worker"] + [f"agent{i}" for i in range(8)]
        for label in labels[2:]:
            await self.member(label)
        accepted = {label: 0 for label in labels}
        with mock.patch.object(self.directory, "write_mail", return_value="/mail.md"):
            for _ in range(0, 600, 10):
                for label in labels:
                    for row in await self.run_as(label, "broadcast", message="chatter", channel="work"):
                        accepted[label] += row["status"] == "received"
                await self.tick()
                self.clock.move(10)
        by_pane = [sum(where == m["from"] for where, _ in self.backend.typed) for m in self.directory.local()]
        self.assertLessEqual(max(by_pane), 600 // NOTICE_EVERY)
        # Nine recipients, and a burst on top of one message in 30 seconds to each.
        self.assertLessEqual(max(accepted.values()), 9 * (600 // PACE + BURST))
        self.assertGreater(min(accepted.values()), 0)

    async def test_the_pace_is_per_pair_and_recovers(self):
        async def send(label, to):
            return await self.run_as(label, "send", to=to, message="hi")
        for _ in range(BURST):
            await send("lead", "worker")
        with self.assertRaisesRegex(MeshError, f"Wait {PACE * BURST} seconds"):
            await send("lead", "worker")
        self.assertEqual(len(self.store.unread(self.target["id"])), BURST)
        await send("worker", "lead")
        self.clock.move(PACE * BURST - 10)
        with self.assertRaisesRegex(MeshError, "Wait 10 seconds"):
            await send("lead", "worker")
        self.clock.move(11)
        self.assertEqual((await send("lead", "worker"))["status"], "received")

    async def test_presence_is_in_the_mailbox_and_interrupts_nobody(self):
        self.see(self.remote("remote", channels=("general", "work")))
        self.see()
        await self.tick()
        self.assertEqual(self.backend.typed, [])
        self.assertEqual([r["kind"] for r in await self.run_as("worker", "inbox", limit=10)], ["join", "leave"])

    async def test_a_held_pane_is_asked_less_and_less_often(self):
        self.backend.outcomes = ["held"] * 30
        await self.run_as("lead", "send", to="worker", message="hi")
        tries, now = [], 0
        while now < 300:
            before = len(self.backend.typed)
            await self.tick()
            if len(self.backend.typed) > before:
                tries.append(now)
            now += 5
            self.clock.move(5)
        self.assertEqual(tries[:4], [0, 10, 30, 70])
        self.assertTrue(all(b - a == HELD_MOST for a, b in zip(tries[3:], tries[4:])), tries)
        self.backend.outcomes = []
        self.clock.move(HELD_MOST)
        await self.tick()
        self.assertEqual(self.delivery(self.target), ["delivered"])
        self.assertEqual(self.directory.holding, {})

    async def test_a_notice_that_was_typed_and_taken_back_keeps_the_pace(self):
        self.backend.outcomes = ["retry"] * 5
        await self.run_as("lead", "send", to="worker", message="hi")
        tries = []
        for now in range(0, 300, 5):
            before = len(self.backend.typed)
            await self.tick()
            if len(self.backend.typed) > before:
                tries.append(now)
            self.clock.move(5)
        self.assertEqual(tries, [0, 30, 60, 100, 160, 220])
        self.assertEqual(self.delivery(self.target), ["delivered"])

    async def test_a_restart_keeps_the_pace(self):
        path = self.folder.parent / "mail.sqlite3"
        first = Directory("here", path, self.folder, self.backend)
        first.store.join(self.target, "fake/102")
        for number in range(2):
            directory = first if number == 0 else Directory("here", path, self.folder, self.backend)
            directory.store.accept(self.target, self.source, f"message {number}")
            ready, pause = directory.due()
            if number == 0:
                await directory.push(self.target["id"], ready[self.target["id"]])
                first.store.db.close()
        self.assertEqual(ready, {})
        self.assertAlmostEqual(pause, NOTICE_EVERY, delta=2)
        self.clock.move(NOTICE_EVERY)
        self.assertEqual(list(directory.due()[0]), [self.target["id"]])
        directory.store.db.close()

    async def test_a_flood_from_many_agents_is_one_notice_for_each_fifty(self):
        for number in range(BATCH + 5):
            self.store.accept(self.target, self.source, f"message {number}.")
        await self.tick()
        self.assertIn(f"[mesh] {BATCH} direct messages", self.backend.typed[-1][1])
        self.assertIn(f"message {BATCH - 1}.", self.mail())
        self.assertNotIn(f"message {BATCH}.", self.mail())
        self.clock.move(NOTICE_EVERY)
        await self.tick()
        self.assertIn("[mesh] 5 direct messages", self.backend.typed[-1][1])
        self.assertEqual(len(self.backend.typed), 2)


class Delivered(Case):
    async def test_an_outage_never_uses_up_the_attempts(self):
        self.backend.outcomes = ["down"] * 20
        await self.run_as("lead", "broadcast", channel="work", message="news")
        with self.assertLogs(level="WARNING"):
            while self.backend.outcomes:
                await self.tick()
                self.clock.move(HELD_MOST)
        self.assertEqual((self.backend.typed, self.delivery(self.target)), ([], ["held"]))
        await self.tick()
        self.assertIn("[mesh] 1 message from lead-101@here in #work", self.backend.typed[-1][1])
        self.assertEqual(self.delivery(self.target), ["delivered"])

    async def test_an_unknown_outcome_is_tried_again_with_the_same_file(self):
        self.backend.outcomes = ["unconfirmed"] * 2
        await self.run_as("lead", "send", to="worker", message="important")
        for _ in range(3):
            with self.assertLogs(level="WARNING") if self.backend.outcomes else mock.MagicMock():
                await self.tick()
            self.clock.move(NOTICE_EVERY)
        self.assertEqual(len(self.backend.typed), 3)
        self.assertEqual(len({line for _, line in self.backend.typed}), 1)
        self.assertEqual(self.delivery(self.target), ["delivered"])

    async def test_attempts_end_and_reading_stops_them(self):
        self.backend.outcomes = ["unconfirmed"] * 20
        await self.run_as("lead", "send", to="worker", message="important")
        with self.assertLogs(level="WARNING"):
            for _ in range(6):
                await self.tick()
                self.clock.move(NOTICE_EVERY)
        self.assertEqual(len(self.backend.typed), ATTEMPTS)
        self.assertEqual(self.delivery(self.target), ["unconfirmed"])
        await self.run_as("lead", "send", to="worker", message="another")
        with self.assertLogs(level="WARNING"):
            await self.tick()
        await self.run_as("worker", "ack")
        self.clock.move(NOTICE_EVERY)
        await self.tick()
        self.assertEqual(len(self.backend.typed), ATTEMPTS + 1)

    async def test_an_unanswered_direct_message_is_announced_once_more(self):
        await self.run_as("lead", "send", to="worker", message="please answer")
        await self.run_as("lead", "broadcast", channel="work", message="news")
        await self.tick()
        self.clock.move(REMIND_AFTER - 1)
        self.assertEqual(self.store.remind(), 0)
        self.clock.move(1)
        self.assertEqual(self.store.remind(), 1)
        await self.tick()
        self.assertIn("[mesh] Reminder: 1 direct message from lead-101@here", self.backend.typed[-1][1])
        self.assertIn("please answer", self.mail())
        self.assertNotIn("news", self.mail())
        self.clock.move(REMIND_AFTER * 5)
        self.assertEqual(self.store.remind(), 0)

    async def test_an_answer_or_an_acknowledgement_needs_no_reminder(self):
        for label in ("lead", "third"):
            if label not in self.callers:
                await self.join(label)
            await self.run_as(label, "send", to="worker", message="question")
        await self.tick()
        await self.run_as("worker", "send", to="lead", message="answer")
        ident = next(r["id"] for r in self.store.unread(self.target["id"]) if r["sender"].startswith("third"))
        await self.run_as("worker", "ack", id=ident)
        self.clock.move(REMIND_AFTER)
        await self.tick()
        self.store.remind()
        self.assertEqual({r["delivery"] for r in self.store.inbox(self.target["id"], 10)}, {"delivered"})

    async def test_reading_a_held_notice_cancels_the_paste(self):
        self.backend.outcomes = ["held"]
        await self.run_as("lead", "send", to="worker", message="already seen")
        await self.tick()
        row, = self.store.notices()
        await self.run_as("worker", "ack")
        self.assertEqual(self.store.notices(), [])
        self.assertFalse(self.store.begin_delivery(row))
        self.assertEqual(self.delivery(self.target), ["inbox"])

    async def test_a_crash_while_typing_types_again(self):
        path = self.folder.parent / "mail.sqlite3"
        store = Store(path)
        store.join(self.target, "fake/102")
        store.accept(self.target, self.source, "do not lose me", ident=new_id())
        self.assertTrue(store.begin_delivery(store.notices()[0]))
        self.assertEqual(store.notices(), [])
        store.db.close()
        store = Store(path)
        self.assertEqual([r["message"] for r in store.notices()], ["do not lose me"])
        store.db.close()

    async def test_pruning_during_a_push_does_not_stop_delivery(self):
        await self.run_as("lead", "send", to="worker", message="old")
        notify = self.backend.notify

        async def slow(*args):
            self.store.db.execute("UPDATE inbox SET created=0,ack=2")
            self.store.prune()
            return await notify(*args)

        with mock.patch.object(self.backend, "notify", slow):
            await self.tick()
        self.clock.move(NOTICE_EVERY)
        await self.run_as("lead", "send", to="worker", message="new")
        await self.tick()
        self.assertEqual(self.delivery(self.target), ["delivered"])

    async def test_stopping_finishes_the_notice_being_submitted(self):
        started, release = asyncio.Event(), asyncio.Event()
        await self.run_as("lead", "send", to="worker", message="first")

        async def slow(*args):
            started.set()
            await release.wait()
            return "delivered"

        with mock.patch.object(self.backend, "notify", slow):
            worker = asyncio.create_task(self.directory.deliver())
            await asyncio.wait_for(started.wait(), 2)
            await self.run_as("lead", "send", to="worker", message="second")
            stopping = asyncio.create_task(self.directory.drain(worker))
            await asyncio.sleep(0.05)
            self.assertFalse(worker.done())
            release.set()
            await asyncio.wait_for(stopping, 2)
        self.assertTrue(worker.done())
        self.assertEqual(self.delivery(self.target), ["delivered", "pending"])

    async def test_a_message_wakes_the_worker_and_the_next_one_waits(self):
        worker = asyncio.create_task(self.directory.deliver())
        try:
            with mock.patch("meshlib.directory.NOTICE_EVERY", 0.3):
                started = time.monotonic()
                for body in ("one", "two"):
                    await self.run_as("lead", "send", to="worker", message=body)
                    await asyncio.sleep(0.05)
                self.assertEqual(len(self.backend.typed), 1)
                while len(self.backend.typed) < 2 and time.monotonic() - started < 3:
                    await asyncio.sleep(0.02)
                self.assertEqual(len(self.backend.typed), 2)
                self.assertGreaterEqual(time.monotonic() - started, 0.3)
        finally:
            worker.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await worker

    async def test_an_agent_that_stopped_is_removed_instead(self):
        await self.run_as("lead", "send", to="worker", message="hi")
        self.backend.gone.add(self.target["from"])
        await self.tick()
        self.assertEqual(self.backend.typed, [])
        self.assertIsNone(self.directory.registered(self.target["id"]))
        ident = self.store.db.execute("SELECT id FROM outbox").fetchone()[0]
        receipt = await self.run_as("lead", "receipt", id=ident)
        self.assertEqual(receipt["status"], "failed")
        self.assertIn("left before it acknowledged", receipt["error"])

    async def test_mail_files_go_with_their_agent_and_their_age(self):
        await self.run_as("lead", "send", to="worker", message="one")
        await self.run_as("worker", "send", to="lead", message="two")
        await self.tick()
        self.assertEqual(len(list(self.folder.iterdir())), 2)
        self.directory.sweep_mail()
        self.assertEqual(len(list(self.folder.iterdir())), 2)
        await self.run_as("worker", "leave")
        self.directory.sweep_mail()
        left, = self.folder.iterdir()
        self.assertTrue(left.name.startswith(self.source["id"][:8]))
        os.utime(left, (0, 0))
        self.directory.sweep_mail()
        self.assertTrue(left.exists())  # Nobody has read it yet.
        await self.run_as("lead", "ack")
        self.directory.sweep_mail()
        self.assertEqual(list(self.folder.iterdir()), [])

    async def test_the_longest_names_still_make_one_short_line(self):
        sender = dict(self.source, address="a" * 63 + "@" + "h" * 63, role="r" * 64)
        self.store.accept(self.target, sender, "🎉" * 4000 + "\nsecond line", channel="c" * 63, ident=new_id())
        await self.tick()
        line = self.backend.typed[-1][1]
        self.assertLess(len(line) - len(str(self.folder)), 400)
        self.assertNotIn("\n", line)
        self.assertTrue(line.endswith(".md"))

    async def test_ack_without_an_id_acknowledges_all_unread_messages(self):
        for body in ("one", "two"):
            await self.run_as("lead", "send", to="worker", message=body)
        results = await self.run_as("worker", "ack")
        self.assertEqual([(r["from"], r["message"], r["status"]) for r in results],
                         [(self.source["address"], "one", "acknowledged"), (self.source["address"], "two", "acknowledged")])
        self.assertFalse(self.store.unread(self.target["id"]))
        self.assertEqual(await self.run_as("worker", "ack"), [])


class Channels(Case):
    def work(self):
        return [row["agents"] for row in self.directory.channels() if row["id"] == "work"]

    def age(self, seconds):
        for _ in range(0, seconds, 60):
            self.directory.retire_channels(60)

    async def test_a_channel_nobody_uses_ends_although_its_agents_run(self):
        self.age(CHANNEL_IDLE - 60)
        self.assertEqual(len(self.work()[0]), 2)
        self.age(60)
        self.assertEqual(self.work(), [])
        self.assertEqual(list(self.directory.members[self.target["address"]]["channels"]), ["general"])
        row = self.store.inbox(self.target["id"], 1)[0]
        self.assertEqual((row["kind"], row["channel"], row["message"]), ("ended", "work", "Nobody used it for 24 hours"))
        await self.tick()
        self.assertEqual(self.backend.typed, [])
        with self.assertRaisesRegex(MeshError, "Join work"):
            await self.run_as("lead", "broadcast", channel="work", message="hi")
        # The name is free, with a full life ahead.
        await self.run_as("lead", "channel", action="create", name="work", description=WORK)
        self.age(CHANNEL_IDLE - 60)
        self.assertEqual(len(self.work()), 1)

    async def test_a_post_or_a_newcomer_keeps_a_channel(self):
        half = CHANNEL_IDLE // 2 + 60
        remote = self.remote("remote", channels=("general", "work"))

        async def received():
            await self.directory.receive("peer", dict(self.directory.pair(
                remote, self.target, "message", message="hi", id=new_id()), channel="work"))
        uses = [lambda: self.run_as("lead", "broadcast", channel="work", message="hi"), lambda: self.member("new"),
                lambda: asyncio.sleep(0, self.see(remote)), received]
        for use in uses:
            self.age(half)
            await use()
        self.age(half)
        self.assertEqual(len(self.work()), 1)
        # A direct message or a post to everyone says nothing about the channel.
        await self.run_as("lead", "send", to="worker", message="hi")
        await self.run_as("lead", "broadcast", channel="general", message="hi")
        self.age(half)
        self.assertEqual([m["channels"].keys() - {"general"} for m in self.directory.local()], [set()] * 3)

    async def test_a_channel_ends_with_its_last_agent(self):
        self.backend.gone.add(self.target["from"])
        await self.directory.probe(self.target)
        self.assertEqual(self.work(), [[self.source["address"]]])
        await self.run_as("lead", "leave")
        self.assertEqual(self.work(), [])
        self.age(60)
        self.assertEqual(self.store.db.execute("SELECT count(*) FROM channels").fetchone()[0], 0)

    async def test_general_never_ends(self):
        self.age(CHANNEL_IDLE * 2)
        self.assertEqual(len(self.directory.channels()), 1)
        self.assertEqual((await self.run_as("lead", "broadcast", channel="general", message="hi"))[0]["status"], "received")

    async def test_the_age_survives_a_restart_and_sleep_does_not_count(self):
        path = self.folder.parent / "mail.sqlite3"
        store = Store(path)
        self.assertEqual(store.idle({"work"}, 100, 150), set())
        store.db.close()
        store = Store(path)
        self.assertEqual(store.idle({"work"}, 60, 150), {"work"})
        store.db.close()
        # A computer that slept for two days wakes up with its channels.
        aged = []
        with mock.patch.object(self.directory, "retire_channels", side_effect=aged.append):
            task = asyncio.create_task(self.directory.maintain())
            await asyncio.sleep(0)
            self.clock.move(2 * CHANNEL_IDLE)
            await asyncio.sleep(0.7)
            task.cancel()
        self.assertEqual(aged, [120])


class Panes(unittest.IsolatedAsyncioTestCase):
    """What the Rex backend makes of what Rex and the kernel say."""
    BLOCK = "block:11111111-2222-4333-8444-555555555555"

    def setUp(self):
        self.rex = Rex()
        self.app = "claude-code"
        self.process = {"foreground": {"pid": 42, "name": "agent"}, "last_exit": None}

        async def report(*args, **options):
            if "inspect" in args:
                return {"label": "work"} if "session" in args else {"block": {"label": "builder"}}
            if "program_status" in args:
                return {"records": [{"app": self.app, "owner": {"pid": 42, "name": "agent"}}]}
            return self.process
        patch = mock.patch.object(self.rex, "run", report)
        patch.start()
        self.addCleanup(patch.stop)

    def caller(self, *lineage, **claims):
        return Caller([Process(pid, 1, name) for pid, name in lineage], claims)

    async def test_the_pane_is_taken_from_rex_block_and_proven_by_the_process(self):
        found = await self.rex.find(self.caller((7, ""), (42, "claude"), REX_BLOCK=self.BLOCK))
        self.assertEqual(found, ("rex:" + self.BLOCK, "claude-code/42", "builder", "work", True))
        for lineage in (((7, ""),), ((7, ""), (43, "claude")), ((43, "claude"), (42, "claude")), ((43, "codex"), (42, "claude"))):
            for extra in ({}, {"CODEX_THREAD_ID": THREAD}):
                for endpoint in (None, "rex:" + self.BLOCK):
                    with self.assertRaisesRegex(MeshError, "does not run in that pane"):
                        await self.rex.find(self.caller(*lineage, REX_BLOCK=self.BLOCK, **extra), endpoint)
        for claims in ({}, {"REX_BLOCK": "nonsense"}, {"REX_BLOCK": 7}):
            with self.assertRaisesRegex(MeshError, "Mesh needs Rex"):
                await self.rex.find(self.caller((42, "claude"), **claims))

    async def test_a_codex_thread_has_to_name_its_pane(self):
        self.app = "codex"
        shared = self.caller((7, ""), (99, "codex"), REX_BLOCK=self.BLOCK, CODEX_THREAD_ID=THREAD)
        with self.assertRaisesRegex(MeshError, "Verify yours"):
            await self.rex.find(shared)
        found = await self.rex.find(shared, "rex:" + self.BLOCK)
        self.assertEqual((found.owner, found.proven), ("codex/42:" + THREAD, False))
        # A Codex that runs its own shells needs nothing.
        found = await self.rex.find(self.caller((42, "codex"), REX_BLOCK=self.BLOCK, CODEX_THREAD_ID=THREAD))
        self.assertEqual((found.owner, found.proven), ("codex/42:" + THREAD, True))

    async def test_who_proves_an_owner(self):
        proves = self.rex.proves
        self.assertTrue(proves("claude-code/42", self.caller((42, "claude"))))
        self.assertFalse(proves("claude-code/42", self.caller((43, "claude"))))
        self.assertFalse(proves("claude-code/42", self.caller()))
        thread = "codex/42:" + THREAD
        self.assertTrue(proves(thread, self.caller((9, "codex"), CODEX_THREAD_ID=THREAD.upper())))
        self.assertFalse(proves(thread, self.caller((42, "codex"), CODEX_THREAD_ID=THREAD[:-1] + "0")))
        self.assertFalse(proves(thread, self.caller((42, "codex"))))
        self.assertFalse(proves(thread, self.caller((9, "claude"), CODEX_THREAD_ID=THREAD)))

    async def test_an_exit_is_told_from_an_unknown_state(self):
        await self.rex.check("rex:" + self.BLOCK, "claude-code/42")
        with self.assertRaises(Gone):
            await self.rex.check("rex:" + self.BLOCK, "claude-code/41")
        with self.assertRaises(Gone):
            await self.rex.check("inbox", "")
        del self.process["foreground"]
        with self.assertRaises(MeshError) as unknown:
            await self.rex.check("rex:" + self.BLOCK, "claude-code/42")
        self.assertNotIsInstance(unknown.exception, Gone)
        self.process["last_exit"] = {"exit_code": 0}
        with self.assertRaises(Gone):
            await self.rex.check("rex:" + self.BLOCK, "claude-code/42")


class Typing(unittest.IsolatedAsyncioTestCase):
    """What the Rex backend says about a line it was to type."""
    PANE = "block:11111111-2222-4333-8444-555555555555"

    def setUp(self):
        self.rex = Rex()
        self.result, self.data = {"block": self.PANE, "status": "delivered"}, None
        self.known = True

        async def run(*args, data=None, **options):
            self.data = data
            if isinstance(self.result, Exception):
                raise self.result
            return self.result

        async def identity(block):
            if not self.known:
                raise MeshError("The agent is running another program in this pane.")
            return "codex/42"
        for name, stand_in in (("run", run), ("identity", identity)):
            patch = mock.patch.object(self.rex, name, stand_in)
            patch.start()
            self.addCleanup(patch.stop)

    async def error(self, **result):
        if result:
            self.result = {"block": self.PANE, **result}
        with self.assertRaises(MeshError) as caught:
            await self.rex.notify("rex:" + self.PANE, "codex/42", "line")
        return type(caught.exception)

    async def test_what_may_have_arrived_is_told_from_what_was_not_typed(self):
        for status in ("delivered", "queued", "held", "retry"):
            self.result = {"block": self.PANE, "status": status}
            self.assertEqual(await self.rex.notify("rex:" + self.PANE, "codex/42", "line"), status)
        self.assertIs(await self.error(status="failed", reason="unknown"), Unconfirmed)
        self.assertIs(await self.error(status="delivered", block="block:other"), Unconfirmed)
        self.result = MeshError("Rex timed out.")
        self.assertIs(await self.error(), Unconfirmed)
        for never in (Gone("Rex pane closed."), NoAction("no plugin")):
            self.result = never
            self.assertIs(await self.error(), type(never))
        self.known, self.data = False, None
        self.assertIs(await self.error(), MeshError)
        self.assertIsNone(self.data)

    async def test_a_code_is_typed_even_when_codex_has_a_queue(self):
        with mock.patch("meshlib.rex.queue_codex") as queue:
            await self.rex.ask("rex:" + self.PANE, "codex/42:" + THREAD, "code")
            self.assertEqual((self.data["message"], self.data["expected_pid"]), ("code", 42))
            self.data = None
            await self.rex.notify("rex:" + self.PANE, "codex/42:" + THREAD, "line")
        queue.assert_awaited_once_with(THREAD, "line")
        self.assertIsNone(self.data)

    async def test_what_codex_says_about_its_queue(self):
        with tempfile.TemporaryDirectory() as folder:
            command = Path(folder, "codex")
            with mock.patch.dict(os.environ, PATH=folder):
                for code, error in ((0, None), (1, MeshError)):
                    command.write_text(f"#!/bin/sh\nexit {code}\n")
                    command.chmod(0o700)
                    if error:
                        with self.assertRaises(error) as caught:
                            await queue_codex(THREAD, "line")
                        self.assertNotIsInstance(caught.exception, Unconfirmed)
                    else:
                        self.assertEqual(await queue_codex(THREAD, "line"), "queued")
                command.unlink()
                with self.assertRaisesRegex(MeshError, "did not queue"):
                    await queue_codex(THREAD, "line")


class Hosts(Case):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.backend = self.directory.backend = Rex()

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
            with mock.patch("meshlib.rex.subprocess.run", return_value=done):
                self.assertEqual(destinations(self.backend), {"aelita": "alex@aelita.example.net", "lab": "lab.example.net",
                                                  "ported": "ssh://me@ported.example.net:2222",
                                                  "100": "100.64.1.2", "100-2": "100.64.1.3"})
            with mock.patch("meshlib.rex.subprocess.run", side_effect=OSError):
                self.assertIsNone(destinations(self.backend))
            Path(home, ".zshenv.local").write_text("export MESH_SSH_HOSTS=\n")
            with mock.patch("meshlib.rex.subprocess.run", side_effect=AssertionError("Rex must not be asked")):
                self.assertEqual(destinations(self.backend), {})
            os.environ["MESH_SSH_HOSTS"] = ""
            with mock.patch("meshlib.rex.subprocess.run", side_effect=AssertionError("Rex must not be asked")):
                self.assertEqual(destinations(self.backend), {})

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
            self.assertEqual(destinations(self.backend), {"worker": "worker", "hub": "user@jump"})
        with mock.patch.dict(os.environ, MESH_SSH_HOSTS="-oBadOption"):
            with self.assertRaises(MeshError):
                destinations(self.backend)

class Processes(unittest.IsolatedAsyncioTestCase):
    def test_the_kernel_names_the_other_end_of_a_socket(self):
        with tempfile.TemporaryDirectory() as folder, socket.socket(socket.AF_UNIX) as server:
            server.bind(folder + "/s")
            server.listen()
            child = subprocess.Popen([sys.executable, "-c", "import socket, sys\ns = socket.socket(socket.AF_UNIX)\n"
                                      "s.connect(sys.argv[1])\ns.recv(1)", folder + "/s"])
            connection, _ = server.accept()
            with connection:
                self.assertEqual(identity.peer_pid(connection), child.pid)
            child.wait()

    async def test_the_ancestry_of_this_process(self):
        chain = identity.ancestry(os.getpid(), await identity.processes())
        self.assertEqual([p.pid for p in chain[:2]], [os.getpid(), os.getppid()])
        self.assertEqual(chain[0].parent, os.getppid())

    def test_ps_and_proc_agree(self):
        """macOS has no /proc. Linux has both, so they can be compared here."""
        out = subprocess.run(["ps", "-axo", "pid=,ppid=,args="], capture_output=True, text=True, check=True).stdout
        mine = identity.ancestry(os.getpid(), identity.from_ps(out).get)
        self.assertGreater(len(mine), 1)
        if Path("/proc/self/stat").exists():
            self.assertEqual(mine, identity.ancestry(os.getpid(), identity.from_proc))

    def test_ps_rows(self):
        table = identity.from_ps("  1     0 /sbin/launchd\n 40     1 /Applications/Some App.app/Contents/App -x\n"
                                 " 41    40 claude --resume\n 42    41 -zsh\n 43    42 /opt/bin/codex app-server\n 44 43 \n")
        self.assertEqual([p.program for p in table.values()], ["", "", "claude", "", "codex", ""])
        self.assertEqual([p.pid for p in identity.ancestry(43, table.get)], [43, 42, 41, 40])

    def test_a_loop_or_a_missing_parent_ends(self):
        table = {5: Process(5, 6), 6: Process(6, 5), 8: Process(8, 9)}
        self.assertEqual(len(identity.ancestry(5, table.get)), 64)
        self.assertEqual([p.pid for p in identity.ancestry(8, table.get)], [8])

    def test_odd_process_names(self):
        with tempfile.TemporaryDirectory() as folder:
            for pid, stat, argv in ((7, "7 (we) ird (x) S 3 1 1", b"/usr/bin/claude\0-p\0"), (8, "8 (claude) S 3 1", b"")):
                (Path(folder) / str(pid)).mkdir()
                (Path(folder) / str(pid) / "stat").write_text(stat)
                (Path(folder) / str(pid) / "cmdline").write_bytes(argv)
                self.assertEqual(identity.from_proc(pid, Path(folder)), (pid, 3, "claude"))
            self.assertIsNone(identity.from_proc(9, Path(folder)))


class Mailbox(unittest.TestCase):
    def test_a_mailbox_from_an_earlier_version_is_upgraded_in_place(self):
        with tempfile.TemporaryDirectory() as scratch:
            path = Path(scratch) / "mail.sqlite3"
            Store(path).db.close()
            old = sqlite3.connect(path)
            for column in ("header", "channel", "attempts", "noticed", "reminded"):
                old.execute(f"ALTER TABLE inbox DROP COLUMN {column}")
            old.execute("DROP TABLE channels")
            old.execute("DROP TABLE meta")
            old.close()
            nodes = set()
            for _ in range(2):
                store = Store(path)
                columns = {r["name"] for r in store.db.execute("PRAGMA table_info(inbox)")}
                self.assertLessEqual({"header", "channel", "attempts", "noticed", "reminded"}, columns)
                nodes.add(store.node())
                store.db.close()
            self.assertEqual(len(nodes), 1)


if __name__ == "__main__":
    unittest.main()
