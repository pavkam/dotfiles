"""Check the directory, the network and the mailbox in one process, on a backend without panes."""
import asyncio
import contextlib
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
from rexbackend.mesh import MAX_CHANNELS, MeshError, Unreachable, destinations, new_id, setting  # noqa: E402
from rexbackend.mesh import identity  # noqa: E402
from rexbackend.mesh.backend import Gone  # noqa: E402
from rexbackend.mesh.directory import (BATCH, BELL, BELL_AFTER, BELL_AGAIN, CHANNEL_IDLE, CODE_FOR, ROUTE_GRACE,  # noqa: E402
                               TYPE_EVERY, Directory)
from rexbackend.mesh.identity import Caller, Process  # noqa: E402
from rexbackend.mesh.network import HEARTBEAT, Link, path_of  # noqa: E402
from rexbackend.mesh.overview import AGAIN, PAGE, PAGES, POSTS, RECIPIENTS, posts, shown as shown_posts  # noqa: E402
from rexbackend.mesh.rex import Rex, queue_codex  # noqa: E402
from rexbackend.mesh.store import BURST, EXCERPT, KEEP_FOR, PACE, RETRY_FOR, Store  # noqa: E402

WORK = "Use this channel to test"
THREAD = "11111111-2222-4333-8444-666666666666"


class Clock:
    """Time that a test moves. Asyncio keeps its own."""

    def __init__(self, test):
        self.ahead = 0
        real, wall = time.monotonic, time.time
        for module in ("directory", "store", "overview"):
            clock = mock.Mock(wraps=time)
            clock.monotonic = lambda: real() + self.ahead
            clock.time = lambda: wall() + self.ahead
            patch = mock.patch(f"rexbackend.mesh.{module}.time", clock)
            patch.start()
            test.addCleanup(patch.stop)

    def move(self, seconds):
        self.ahead += seconds


class Case(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "mail.sqlite3"
        # The real config.yaml of whoever runs the tests must not change them.
        isolated = mock.patch.dict(os.environ, DOTFILES_CONFIG=str(Path(folder.name) / "config.yaml"))
        isolated.start()
        self.addCleanup(isolated.stop)
        self.backend = Fake()
        self.directory = Directory("here", ":memory:", self.backend)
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
        joined = await self.run_as(label, "join", role="dev", description="Check the search index")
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

    async def tick(self, seconds=0):
        """One round of the bell, after this much time."""
        self.clock.move(seconds)
        await asyncio.gather(*map(self.directory.ring, self.directory.due()))

    def rings(self, member=None):
        """How often the bell rang in a pane."""
        where = (member or self.target)["from"]
        self.assertEqual({line for _, line in self.backend.typed} - {BELL}, set())
        return sum(at == where for at, _ in self.backend.typed)

    def bodies(self, rows):
        return [row["message"] for row in rows]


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
        self.assertEqual((row["kind"], row["sender"]), ("join", "remote@peer"))
        with self.assertRaises(MeshError):
            link.receive(dict(frame, revision=3))
        link.last_progress -= 3 * HEARTBEAT
        link.heartbeat()
        writer.close.assert_called_once()

    async def test_routing_gap_does_not_invent_departures_or_hide_new_peers(self):
        directory = self.directory
        remote = self.remote("remote", channels=("general", "work"))

        def notices(member):
            return [r["kind"] for r in self.store.inbox(member["id"], 20) if r["sender"] == remote["address"]]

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

        with mock.patch.object(directory.network, "call", slow), mock.patch("rexbackend.mesh.directory.SEND_WAIT", 0.05):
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
        for op in ("join", "leave", "stop", "inbox", "watch", "start", "whoami", "channel", "screen"):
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


class ConditionalNotices(Case):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        block = "block:11111111-2222-4333-8444-555555555555"
        self.pane = {"op": "join", "from": "rex:" + block, "role": "reader", "workspace": "demo",
                     "description": "Read notices"}
        self.member_id = (await self.directory.command(self.pane, caller("desk", 301)))["id"]
        self.notice = dict(op="notice_if", host="here", block=block, target=self.member_id,
                           role="reader", workspace="demo", id=new_id(), message="Check the board")

    async def test_a_replacement_in_the_same_pane_gets_no_mail_or_bell(self):
        other = await self.directory.command(self.pane, caller("desk", 302))
        self.assertNotEqual(other["id"], self.member_id)
        with self.assertRaisesRegex(MeshError, "registration"):
            await self.directory.command(self.notice)
        await self.tick(BELL_AFTER)
        self.assertFalse(self.store.unread(other["id"]))
        self.assertFalse(self.backend.typed)
        # Ordinary notices still follow the pane.
        await self.directory.command(dict(self.notice, op="notice"))
        self.assertEqual(self.bodies(self.store.unread(other["id"])), ["Check the board"])

    async def test_duplicate_pane_or_role_in_the_workspace_is_ambiguous(self):
        member = self.directory.registered(self.member_id)
        other = {**member, "id": new_id(), "agent": "other"}
        for changes in ({"role": "other"}, {"from": "rex:block:22222222-2222-4333-8444-555555555555"}):
            self.store.join({**other, **changes}, "fake/302")
            with self.subTest(changes=changes), self.assertRaisesRegex(MeshError, "ambiguous"):
                await self.directory.command(self.notice)
        self.assertFalse(self.store.traffic())

    async def test_a_conditional_notice_never_routes_or_accepts_a_sender(self):
        with mock.patch.object(self.directory.network, "call") as route:
            for changes in (dict(host="peer"), dict(block="block:short"), dict(target=new_id()), dict(target=None),
                            dict(block="block:22222222-2222-4333-8444-555555555555"),
                            dict(role="other"), dict(workspace="elsewhere"), dict(id="invalid"), dict(message=""),
                            dict(source=self.source["id"]), {"from": self.source["address"]}):
                with self.subTest(changes=changes), self.assertRaises(MeshError):
                    await self.directory.command({**self.notice, **changes})
            with self.assertRaisesRegex(MeshError, "Unknown peer"):
                await self.directory.receive("peer", self.notice)
            route.assert_not_called()
        self.assertFalse(self.store.traffic())

    async def test_local_receipts_share_the_board_limit_and_replay_once(self):
        self.assertIs((await self.directory.command({"op": "status"}))["notice_if"], True)
        with mock.patch("rexbackend.mesh.boards.NOTICES", 2):
            await self.directory.command(dict(self.notice, op="notice", id=new_id()))
            for _ in range(3):
                self.assertEqual(await self.directory.command(self.notice), {"status": "received"})
            with self.assertRaisesRegex(MeshError, "already in use"):
                await self.directory.command(dict(self.notice, message="Changed"))
            with self.assertRaisesRegex(MeshError, "Too many"):
                await self.directory.command(dict(self.notice, id=new_id()))
        rows = self.store.unread(self.member_id)
        self.assertEqual([r["sender"] for r in rows], ["project@here"] * 2)
        self.assertEqual(rows[-1]["id"], self.notice["id"])


class Claims(Case):
    """Who may use an ID. The Rex side is in Panes below."""

    def code(self):
        return re.search(r"--code (\w+)", self.backend.asked[-1][1])[1]

    async def rival(self):
        """An agent the kernel cannot place, which says that it runs in the worker's pane."""
        self.callers["rival"] = caller("rival", 999)
        self.backend.unplaced.add(999)
        return await self.run_as("rival", "join", role="dev", description="Check the search index", **{"from": self.target["from"]})

    async def test_only_the_agent_that_reads_a_pane_can_take_its_id(self):
        for days in range(3):
            self.assertEqual((await self.rival())["confirm"], self.target["from"])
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
        self.assertEqual(await self.run_as("rival", "inbox"), [])
        with self.assertRaisesRegex(MeshError, "not valid"):
            await self.run_as("rival", "join", code=code)
        # It is known now, so an update needs no other code.
        self.assertEqual((await self.rival())["id"], joined["id"])
        self.assertEqual(len(self.backend.asked), 1)

    async def test_a_code_ends_and_is_not_typed_often(self):
        await self.rival()
        with self.assertRaisesRegex(MeshError, "join again in 3[01] seconds"):
            await self.rival()
        self.clock.move(TYPE_EVERY)
        await self.rival()
        self.clock.move(CODE_FOR)
        for code in (self.code(), "made-up"):
            with self.assertRaisesRegex(MeshError, "not valid"):
                await self.run_as("rival", "join", code=code)
        # The bell and a code share one pace.
        await self.run_as("lead", "send", to="worker", message="hi")
        await self.tick(BELL_AFTER)
        with self.assertRaisesRegex(MeshError, "just typed a line"):
            await self.rival()
        self.clock.move(TYPE_EVERY)
        await self.run_as("lead", "send", to="worker", message="hi again")
        self.clock.move(BELL_AFTER)
        self.assertEqual(self.directory.due(), [self.target["id"]])
        await self.rival()
        self.assertEqual(self.directory.due(), [])

    async def test_a_code_that_was_not_typed_leaves_nothing_behind(self):
        self.backend.down = 1
        with self.assertRaisesRegex(MeshError, "Rex is down"):
            await self.rival()
        self.assertEqual(self.directory.asked, {})
        await self.rival()
        self.assertEqual((await self.run_as("rival", "join", code=self.code()))["from"], self.target["from"])

    async def test_one_agent_has_one_id(self):
        with self.assertRaisesRegex(MeshError, "You are already worker-102@here. Run mesh leave"):
            await self.run_as("worker", "join", role="dev", description="Check the search index", **{"from": "fake:elsewhere"})
        await self.run_as("worker", "leave")
        joined = await self.run_as("worker", "join", role="dev", description="Check the search index", **{"from": "fake:elsewhere"})
        self.assertEqual(joined["address"], "worker-elsewhere@here")

    async def test_an_unanswered_agent_keeps_its_id_and_mail_until_it_stops(self):
        await self.run_as("lead", "send", to="worker", message="hello")
        await self.tick()
        for _ in range(3):
            self.clock.move(KEEP_FOR)
            self.store.prune()
        await self.directory.probe(self.target)
        row, = await self.run_as("worker", "inbox")
        self.assertEqual(row["message"], "hello")
        self.assertEqual(await self.run_as("worker", "ack"), {"acknowledged": [row["id"]], "unread": 0})
        self.clock.move(KEEP_FOR)
        self.store.prune()
        self.assertEqual(self.store.inbox(self.target["id"], 10), [])
        with mock.patch.object(self.backend, "check", side_effect=MeshError("Rex timed out")):
            with self.assertLogs(level="WARNING"):
                await self.directory.probe(self.target)
        self.assertTrue(self.directory.registered(self.target["id"]))
        self.backend.gone.add(self.target["from"])
        await self.directory.probe(self.target)
        self.assertIsNone(self.directory.registered(self.target["id"]))
        self.assertEqual([r["kind"] for r in self.store.inbox(self.source["id"], 10)], ["leave"])  # The join was days ago.


class Sessions(Case):
    """What the session hooks do. They run before Rex sees the agent, so it joins in the background."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.callers["new"] = caller("new", 500)
        patch = mock.patch("rexbackend.mesh.directory.SETTLE", (0.01,) * 30)
        patch.start()
        self.addCleanup(patch.stop)

    async def settled(self):
        await asyncio.gather(*self.directory.arriving.values(), return_exceptions=True)
        self.assertEqual(self.directory.arriving, {})

    async def test_purpose_required_even_for_raw_requests_and_start_hooks(self):
        for purpose in (None, "", "   ", "a\nb", "a" * 257):
            with self.subTest(purpose=purpose), self.assertRaisesRegex(MeshError, "description"):
                await self.run_as("new", "join", role="dev", description=purpose)
        self.assertEqual(await self.run_as("new", "arrive"), {"needs_description": True})
        await self.settled()
        self.assertEqual(len(self.directory.local()), 2)
        self.assertEqual(self.backend.asked, [])
        # Keep accepting rosters and mailboxes from earlier versions.
        old = {**self.remote("old"), "description": ""}
        self.assertEqual(self.directory.validate(old, "peer")["description"], "")

    async def test_a_new_session_joins_once_rex_sees_it(self):
        self.backend.unseen.add(500)
        self.assertEqual(await self.run_as("new", "arrive", description="Fix the index"), {"arriving": True})
        await asyncio.sleep(0.05)
        with self.assertRaisesRegex(MeshError, "not joined"):
            await self.run_as("new", "whoami")
        self.backend.unseen.clear()
        await self.settled()
        member = await self.run_as("new", "whoami")
        self.assertEqual((member["role"], member["description"], member["channels"]), ("agent", "Fix the index", ["general"]))
        # After /clear the same agent starts again and stays who it is.
        self.assertEqual((await self.run_as("new", "arrive", description="Fix the index"))["id"], member["id"])
        self.assertEqual(self.directory.arriving, {})

    async def test_a_passing_problem_of_rex_does_not_end_it(self):
        find, busy = self.backend.find, [MeshError("Rex timed out."), OSError("busy")]

        async def flaky(*args):
            if busy:
                raise busy.pop()
            return await find(*args)
        with mock.patch.object(self.backend, "find", flaky):
            await self.run_as("new", "arrive", description="Fix the index")
            await self.settled()
        self.assertEqual((await self.run_as("new", "whoami"))["role"], "agent")

    async def test_what_an_agent_said_itself_stays(self):
        self.backend.unseen.add(500)
        await self.run_as("new", "arrive", description="Fix the index")
        self.backend.unseen.clear()
        mine = await self.run_as("new", "join", role="lead", description="Search")
        await self.settled()
        now = await self.run_as("new", "whoami")
        self.assertEqual((now["id"], now["role"], now["description"]), (mine["id"], "lead", "Search"))
        # And an agent that joined through the hook can still say what it does.
        await self.run_as("new", "leave")
        await self.run_as("new", "arrive", description="Fix the index")
        await self.settled()
        self.assertEqual((await self.run_as("new", "join", role="lead", description="Search"))["role"], "lead")

    async def test_a_session_that_ends_early_never_joins(self):
        self.backend.unseen.add(500)
        await self.run_as("new", "arrive", description="Fix the index")
        with self.assertRaisesRegex(MeshError, "not joined"):
            await self.run_as("new", "leave")
        self.backend.unseen.clear()
        await self.settled()
        self.assertEqual(len(self.directory.local()), 2)

    async def test_an_agent_without_a_pane_of_its_own_gets_neither_an_id_nor_a_code(self):
        self.backend.unplaced.add(500)
        await self.run_as("new", "arrive", description="Fix the index")
        await self.settled()
        self.assertEqual((len(self.directory.local()), self.backend.asked), (2, []))
        with self.assertRaisesRegex(MeshError, "Only an agent"):
            self.directory.arrive(Caller([], {"label": "shell"}))

    async def test_it_gives_up_and_a_second_start_replaces_the_first(self):
        self.backend.unseen.add(500)
        await self.run_as("new", "arrive", description="Fix the index")
        first = self.directory.arriving[500]
        await self.run_as("new", "arrive", description="Fix the index")
        await self.settled()
        self.assertTrue(first.cancelled())
        self.assertEqual(len(self.directory.local()), 2)


class Bell(Case):
    """The line in the pane, for mail that nobody acknowledged."""

    async def test_it_rings_for_mail_without_an_acknowledgement_after_half_a_minute(self):
        await self.run_as("lead", "send", to="worker", message="please answer")
        await self.run_as("lead", "broadcast", channel="work", message="news")
        await self.tick()
        await self.tick(BELL_AFTER - 1)
        self.assertEqual(self.backend.typed, [])
        await self.tick(1)
        self.assertEqual(self.backend.typed, [(self.target["from"], BELL)])
        for number in range(2, 5):
            await self.tick(BELL_AGAIN - 1)
            self.assertEqual(self.rings(), number - 1)
            await self.tick(1)
            await self.tick()
            self.assertEqual(self.rings(), number)
        # Reading is no acknowledgement, and neither is an answer.
        await self.run_as("worker", "inbox")
        await self.run_as("worker", "send", to="lead", message="answer")
        await self.tick(BELL_AGAIN)
        self.assertEqual(self.rings(), 5)
        await self.run_as("worker", "ack")
        await self.tick(BELL_AGAIN)
        self.assertEqual(self.rings(), 5)

    async def test_it_stays_silent_for_an_agent_that_acknowledges(self):
        for _ in range(20):
            await self.run_as("lead", "send", to="worker", message="hi")
            await self.tick(BELL_AFTER - 1)
            await self.run_as("worker", "inbox")
            await self.run_as("worker", "ack")
            await self.tick(1)
        self.assertEqual(self.backend.typed, [])

    async def test_one_ring_covers_everything_that_waits(self):
        await self.run_as("lead", "send", to="worker", message="first")
        self.clock.move(BELL_AFTER - 1)
        await self.run_as("lead", "send", to="worker", message="second")
        await self.tick(1)
        await self.tick(BELL_AFTER)
        self.assertEqual(self.rings(), 1)
        # What comes after the ring has half a minute of its own.
        await self.run_as("lead", "send", to="worker", message="third")
        await self.tick(BELL_AFTER)
        self.assertEqual(self.rings(), 2)
        self.assertEqual(self.bodies(await self.run_as("worker", "inbox")), ["first", "second", "third"])

    async def test_an_hour_of_chatter_stays_within_the_limits(self):
        """Ten agents that never stop talking to one another, the worst flood there is."""
        labels = ["lead", "worker"] + [f"agent{i}" for i in range(8)]
        for label in labels[2:]:
            await self.member(label)
        accepted = {label: 0 for label in labels}
        for _ in range(0, 600, 10):
            for label in labels:
                for row in await self.run_as(label, "broadcast", message="chatter", channel="work"):
                    accepted[label] += row["status"] == "received"
            await self.tick()
            self.clock.move(10)
        self.assertLessEqual(max(map(self.rings, self.directory.local())), 600 // BELL_AFTER)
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
        await self.tick(BELL_AGAIN)
        self.assertEqual(self.backend.typed, [])
        self.assertEqual(await self.run_as("worker", "inbox"), [])
        rows = await self.run_as("worker", "inbox", all=True)
        self.assertEqual([r["kind"] for r in rows], ["join", "leave"])
        self.assertNotIn("acknowledged", rows[0])

    async def test_a_ring_that_failed_is_tried_again(self):
        self.backend.down = 3
        await self.run_as("lead", "send", to="worker", message="hi")
        with self.assertLogs(level="WARNING") as logs:
            for _ in range(0, BELL_AFTER + 3 * TYPE_EVERY, 10):
                self.assertEqual(self.rings(), 0)
                await self.tick(10)
        self.assertEqual((self.rings(), len(logs.records)), (1, 3))

    async def test_a_restart_rings_no_sooner(self):
        first = Directory("here", self.path, self.backend)
        first.store.join(self.target, "fake/102")
        first.store.accept(self.target, self.source, "one")
        self.clock.move(BELL_AFTER)
        await first.ring(*first.due())
        first.store.db.close()
        second = Directory("here", self.path, self.backend)
        self.addCleanup(second.store.db.close)
        self.clock.move(BELL_AGAIN - 1)
        self.assertEqual(second.due(), [])
        self.clock.move(1)
        self.assertEqual(second.due(), [self.target["id"]])

    async def test_stopping_finishes_the_line_being_typed(self):
        started, release = asyncio.Event(), asyncio.Event()
        await self.run_as("lead", "send", to="worker", message="first")
        self.clock.move(BELL_AFTER)

        async def slow(*args):
            started.set()
            await release.wait()

        with mock.patch.object(self.backend, "notify", slow):
            worker = asyncio.create_task(self.directory.deliver())
            await asyncio.wait_for(started.wait(), 2)
            stopping = asyncio.create_task(self.directory.drain(worker))
            await asyncio.sleep(0.05)
            self.assertFalse(worker.done())
            release.set()
            await asyncio.wait_for(stopping, 2)
        self.assertTrue(worker.done())
        self.assertIsNotNone(self.store.unread(self.target["id"])[0]["noticed"])

    async def test_an_agent_that_stopped_is_removed_instead(self):
        await self.run_as("lead", "send", to="worker", message="hi")
        self.backend.gone.add(self.target["from"])
        await self.tick(BELL_AFTER)
        self.assertEqual(self.backend.typed, [])
        self.assertIsNone(self.directory.registered(self.target["id"]))
        ident = self.store.db.execute("SELECT id FROM outbox").fetchone()[0]
        receipt = await self.run_as("lead", "receipt", id=ident)
        self.assertEqual(receipt["status"], "failed")
        self.assertIn("left before it acknowledged", receipt["error"])


class Reading(Case):
    async def test_an_acknowledgement_covers_what_was_shown(self):
        sent = [await self.run_as("lead", "send", to="worker", message=body) for body in ("one", "two")]
        self.assertEqual(await self.run_as("worker", "ack"), {"acknowledged": [], "unread": 2})
        rows = await self.run_as("worker", "inbox")
        self.assertEqual([(r["id"], r["from"], r["message"], r["acknowledged"]) for r in rows],
                         [(sent[0]["id"], self.source["address"], "one", False),
                          (sent[1]["id"], self.source["address"], "two", False)])
        self.assertRegex(rows[0]["sent"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
        # One more arrives between reading and acknowledging.
        late = await self.run_as("lead", "send", to="worker", message="late")
        done = await self.run_as("worker", "ack")
        self.assertEqual(done, {"acknowledged": [r["id"] for r in sent], "unread": 1})
        self.assertEqual(self.bodies(await self.run_as("worker", "inbox")), ["late"])
        done = await self.run_as("worker", "ack", ids=[late["id"], late["id"]])
        self.assertEqual(done, {"acknowledged": [late["id"]], "unread": 0})
        with self.assertRaisesRegex(MeshError, "No such message"):
            await self.run_as("worker", "ack", ids=[new_id()])

    async def test_the_sender_sees_what_became_of_a_message(self):
        ident = (await self.run_as("lead", "send", to="worker", message="hi"))["id"]

        async def status():
            return (await self.run_as("lead", "receipt", id=ident))["status"]
        self.assertEqual(await status(), "received")
        await self.run_as("worker", "inbox")
        self.assertEqual(await status(), "read")
        await self.run_as("worker", "ack")
        self.assertEqual(await status(), "acknowledged")

    async def test_a_long_backlog_is_read_in_parts_without_a_gap(self):
        for number in range(BATCH + 5):
            self.store.accept(self.target, self.source, str(number), ident=new_id())
        seen = []
        for _ in range(2):
            seen += self.bodies(await self.run_as("worker", "inbox"))
            await self.run_as("worker", "ack")
        self.assertEqual(seen, [str(number) for number in range(BATCH + 5)])


class Watching(Case):
    async def watch(self, label="worker"):
        """A mesh watch command: what it printed, and how to end it."""
        reader, writer, rows = asyncio.StreamReader(), mock.Mock(), []
        writer.write = lambda raw: rows.append(json.loads(raw))
        writer.close = reader.feed_eof
        task = asyncio.create_task(self.directory.watch({}, self.callers[label], reader, writer))
        await asyncio.sleep(0)

        async def stop():
            reader.feed_eof()
            await asyncio.wait_for(task, 2)
        self.addAsyncCleanup(stop)
        return rows, stop, task

    async def test_mail_is_printed_as_it_comes(self):
        await self.run_as("lead", "send", to="worker", message="before")
        rows, stop, _ = await self.watch()
        self.assertEqual(self.bodies(rows), ["before"])
        for body in ("one", "two"):
            await self.run_as("lead", "send", to="worker", message=body)
        self.assertEqual(self.bodies(rows), ["before", "one", "two"])
        self.see(self.remote("remote", channels=("general", "work")))  # Who comes and goes is not mail.
        self.assertEqual(rows, await self.run_as("worker", "inbox"))
        await stop()
        await self.run_as("lead", "send", to="worker", message="after")
        self.assertEqual(len(rows), 3)

    async def test_an_acknowledgement_without_an_id_leaves_out_what_only_a_watch_printed(self):
        rows, _, _ = await self.watch()
        await self.run_as("lead", "send", to="worker", message="seen")
        await self.run_as("worker", "inbox")
        await self.run_as("lead", "send", to="worker", message="perhaps not")
        self.assertEqual(await self.run_as("worker", "ack"), {"acknowledged": [rows[0]["id"]], "unread": 1})
        receipt = await self.run_as("lead", "receipt", id=rows[1]["id"])
        self.assertEqual(receipt["status"], "received")
        done = await self.run_as("worker", "ack", ids=[rows[1]["id"]])
        self.assertEqual(done, {"acknowledged": [rows[1]["id"]], "unread": 0})

    async def test_two_watches_get_the_same(self):
        (one, stop, _), (two, _, _) = await self.watch(), await self.watch()
        await self.run_as("lead", "send", to="worker", message="both")
        await stop()
        await self.run_as("lead", "send", to="worker", message="one left")
        self.assertEqual((self.bodies(one), self.bodies(two)), (["both"], ["both", "one left"]))

    async def test_a_replayed_message_is_printed_once(self):
        rows, _, _ = await self.watch()
        for _ in range(2):
            await self.directory.receive("here", self.doc)
        self.assertEqual(self.bodies(rows), ["original"])

    async def test_the_bell_rings_when_nobody_reads_the_output(self):
        rows, _, _ = await self.watch()
        await self.run_as("lead", "send", to="worker", message="unseen")
        await self.tick(BELL_AFTER)
        self.assertEqual((self.bodies(rows), self.rings()), (["unseen"], 1))

    async def test_a_watch_ends_with_its_registration(self):
        for end in (lambda: self.run_as("worker", "leave"), lambda: self.directory.probe(self.target)):
            _, _, task = await self.watch()
            self.backend.gone.add(self.target["from"])
            await end()
            await asyncio.wait_for(task, 2)
            self.backend.gone.clear()
            self.target = await self.join("worker")

    async def test_only_the_agent_itself_can_watch(self):
        self.callers["stranger"] = caller("stranger", 999)
        with self.assertRaisesRegex(MeshError, "not joined"):
            await self.directory.watch({}, self.callers["stranger"], None, None)
        with self.assertRaisesRegex(MeshError, "another agent"):
            await self.directory.watch({"agent": "worker"}, self.callers["lead"], None, None)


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
        path = self.path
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


class Overview(Case):
    """What the Mesh pane shows."""

    def overview(self):
        return self.directory.command({"op": "overview"})

    async def steps(self):
        return [[to["status"] for to in post["to"]] for post in (await self.overview())["posts"]]

    async def test_a_message_moves_from_sent_to_acknowledged_and_never_back(self):
        sent = await self.run_as("lead", "send", to="worker", message="ready")
        self.assertEqual(await self.steps(), [["received"]])
        await self.run_as("worker", "inbox")
        self.assertEqual(await self.steps(), [["read"]])
        self.store.result(sent["id"], "received")
        self.assertEqual(await self.steps(), [["read"]])
        await self.run_as("worker", "ack")
        await self.run_as("worker", "inbox", all=True)
        self.assertEqual(await self.steps(), [["acknowledged"]])

    async def test_a_post_to_a_channel_is_one_entry_with_every_recipient(self):
        third = await self.join("third")
        await self.run_as("lead", "broadcast", channel="general", message="news")
        await self.run_as("lead", "broadcast", channel="work", message="news")
        await self.run_as("lead", "send", to="worker", message="news")
        shown = await self.overview()
        self.assertEqual([(p["from"], p["channel"], p["message"], sorted(to["address"] for to in p["to"]))
                          for p in shown["posts"]],
                         [(self.source["address"], None, "news", [self.target["address"]]),
                          (self.source["address"], "work", "news", [self.target["address"]]),
                          (self.source["address"], "general", "news",
                           sorted([third["address"], self.target["address"]]))])
        self.assertEqual([(c["id"], c["posts"]) for c in shown["channels"]], [("general", 1), ("work", 1)])
        self.clock.ahead += RETRY_FOR + 1
        await self.run_as("lead", "broadcast", channel="work", message="news")
        self.assertEqual((await self.overview())["messages"], 4)
        self.clock.ahead += 60
        await self.run_as("lead", "broadcast", channel="work", message="news")
        shown = await self.overview()
        self.assertEqual((shown["messages"], [len(p["to"]) for p in shown["posts"][:2]]), (5, [1, 1]))

    def test_a_reply_stays_within_its_frame(self):
        def row(number, recipient, channel):
            return {"id": f"{number}-{recipient}", "sender": "lead-1@here", "recipient": f"agent-{recipient}@here",
                    "channel": channel, "message": str(number), "size": 1, "created": 1000.0 - number, "status": "acknowledged",
                    "error": "", "acked": 1000.5}
        self.assertEqual(len(shown_posts(posts([row(n, 0, None) for n in range(POSTS + 5)]))), POSTS)
        busy = shown_posts(posts([row(n, to, "work") for n in range(50) for to in range(100)]))
        self.assertEqual(sum(len(post["to"]) for post in busy), RECIPIENTS)

    async def test_a_message_outlives_its_agents_and_goes_after_a_day(self):
        long = "x" * (EXCERPT + 5)
        sent = await self.run_as("lead", "send", to="worker", message=long)
        post = (await self.overview())["posts"][0]
        self.assertEqual((post["message"], post["cut"]), (long[:EXCERPT], True))
        self.assertEqual(await self.directory.command({"op": "text", "id": sent["id"]}), {"message": long})
        await self.run_as("worker", "leave")
        await self.run_as("lead", "leave")
        shown = await self.overview()
        self.assertEqual([(p["from"], p["message"]) for p in shown["posts"]], [(self.source["address"], long[:EXCERPT])])
        self.assertEqual(await self.directory.command({"op": "text", "id": sent["id"]}), {"message": long})
        self.clock.ahead += KEEP_FOR + 1
        self.store.prune()
        self.assertEqual((await self.overview())["posts"], [])
        self.assertNotIn(long[:20], "\n".join(self.store.db.iterdump()))

    async def test_a_message_nobody_could_deliver_says_why(self):
        gone = self.remote("gone")
        self.directory.update(self.directory.local() + [self.directory.validate(gone, "peer")], {"here", "peer"})
        with mock.patch.object(self.directory.network, "call", side_effect=Unreachable("No route to peer.")):
            await self.run_as("lead", "send", to="gone-1@peer", message="hello")
        to = {"address": "gone-1@peer", "status": "pending", "error": "No route to peer."}
        self.assertEqual((await self.overview())["posts"][0]["to"], [to])
        self.clock.ahead += RETRY_FOR + 1
        self.store.prune()
        self.assertEqual((await self.overview())["posts"][0]["to"][0]["status"], "failed")

    async def other(self, answer):
        """A linked computer whose daemon answers with this."""
        network = self.directory.network
        network.table = {**network.table, "peer": (("here", "peer"), [])}
        patch = mock.patch.object(network, "call", side_effect=answer)
        patch.start()
        self.addCleanup(patch.stop)

    async def both(self):
        """What the pane shows once the other computers have answered."""
        await self.overview()
        await asyncio.gather(*self.directory.traffic.tasks.values())
        return await self.overview()

    async def test_messages_between_agents_of_another_computer_show_with_their_text(self):
        await self.run_as("lead", "send", to="worker", message="mine")
        there = Store(":memory:")
        self.addCleanup(there.db.close)
        asked = []

        async def answer(host, doc):
            asked.append(doc)
            if doc["op"] == "text":
                return {"message": there.body(doc["id"])}
            rows = there.traffic(doc["after"] if doc["node"] == there.node() else 0, PAGE)
            return json.loads(json.dumps({"node": there.node(), "rows": rows, "more": len(rows) == PAGE}))
        await self.other(answer)
        long, ident = "word " * 200, new_id()

        def tell(number, message):
            with there.db:
                there.track(number, "one@peer", "two@peer", None, message, "received")
        tell(ident, long)
        for _ in range(PAGE):
            tell(new_id(), "more")
        shown = await self.both()
        self.assertEqual(shown["messages"], PAGE + 2)
        self.assertEqual({n["host"]: n["messages"] for n in shown["nodes"]}, {"here": 1, "peer": PAGE + 1})
        self.assertEqual(await self.directory.command({"op": "text", "id": ident}), {"message": long})
        # Later only what changed crosses the link.
        with there.db:
            there.tracked(ident, "acknowledged")
        del asked[:]
        await self.both()
        self.assertEqual(self.directory.traffic.rows["peer"][ident]["status"], "acknowledged")
        self.assertGreater(asked[0]["after"], PAGE)
        # Nothing of it is stored here, and it goes after a day.
        self.assertNotIn("word word", "\n".join(self.store.db.iterdump()))
        self.clock.ahead += KEEP_FOR + 1
        await self.overview()
        self.assertEqual(self.directory.traffic.rows["peer"], {})

    async def test_a_new_database_at_the_other_computer_starts_over(self):
        def row(number, changed):
            return {"id": number, "sender": "one@peer", "recipient": "two@peer", "channel": None, "message": "x", "size": 1,
                    "created": time.time(), "status": "read", "error": "", "changed": changed}
        first, second = new_id(), new_id()
        replies = [{"node": "a", "rows": [row(first, 9)], "more": False}, {"node": "b", "rows": [row(second, 1)], "more": False}]
        await self.other(lambda host, doc: replies.pop(0) if replies else {"node": "b", "rows": [], "more": False})
        await self.both()
        await self.both()
        self.assertEqual((list(self.directory.traffic.rows["peer"]), self.directory.traffic.seen["peer"]), ([second], ("b", 1)))

    async def test_both_ends_of_a_message_make_one_entry(self):
        sent = await self.run_as("lead", "send", to="worker", message="hi")
        mine = self.store.traffic()[0]
        reply = {"node": "a", "more": False, "rows": [dict(mine, recipient="two@peer", status="acknowledged")]}
        await self.other(lambda host, doc: reply)
        shown = await self.both()
        self.assertEqual([(p["id"], [to["status"] for to in p["to"]]) for p in shown["posts"]], [(sent["id"], ["acknowledged"])])

    async def test_the_clock_of_another_computer_changes_neither_the_time_nor_the_latency(self):
        with self.store.db:
            for ident, to in (("1" * 32, "near@here"), ("2" * 32, "far@peer")):
                self.store.track(ident, "lead@here", to, "work", "news", "received")
        self.store.db.execute("UPDATE messages SET created=created-60")
        self.store.db.execute("UPDATE messages SET status='acknowledged',acked=created+6 WHERE recipient='near@here'")
        far = self.store.traffic()[1]
        sent = far["created"]
        for wrong in (0, -20, -RETRY_FOR - 60, -3600):
            came = dict(far, status="acknowledged", created=sent + wrong, acked=sent + wrong + 5)
            self.directory.traffic.pause.clear()
            self.directory.traffic.seen.clear()
            await self.other(lambda host, doc, came=came: {"node": new_id(), "more": False, "rows": [came]})
            post, = (await self.both())["posts"]
            self.assertAlmostEqual(post["sent"], sent, delta=0.1)
            self.assertEqual({to["address"]: round(to["acked"] - sent) for to in post["to"]}, {"near@here": 6, "far@peer": 5})
        # A message from there has its time from there.
        self.store.db.execute("DELETE FROM messages")
        with self.store.db:
            self.store.track("3" * 32, "far@peer", "near@here", None, "hi", "received")
        theirs = dict(self.store.traffic()[0], created=sent, acked=sent + 40, status="acknowledged")
        self.directory.traffic.pause.clear()
        self.directory.traffic.seen.clear()
        await self.other(lambda host, doc: {"node": new_id(), "more": False, "rows": [theirs]})
        post, = (await self.both())["posts"]
        self.assertEqual((post["sent"], post["to"][0]["acked"]), (sent, round(sent + 40, 1)))

    async def test_a_time_that_makes_no_sense_is_left_out(self):
        row = {"id": new_id(), "sender": "one@peer", "recipient": "two@peer", "channel": None, "message": "x", "size": 1,
               "created": time.time() - 9, "status": "acknowledged", "error": "", "changed": 1}
        rows = [dict(row, id=new_id(), acked=1), dict(row, id=new_id(), status="received", acked=time.time())]
        await self.other(lambda host, doc: {"node": "a", "more": False, "rows": rows})
        self.assertEqual([to.get("acked") for post in (await self.both())["posts"] for to in post["to"]], [None, None])

    async def test_the_time_of_an_acknowledgement_stays_as_it_was_first(self):
        sent = await self.run_as("lead", "send", to="worker", message="hi")
        await self.run_as("worker", "inbox", limit=5)
        self.assertIsNone(self.store.traffic()[0]["acked"])
        await self.run_as("worker", "ack", ids=[sent["id"]])
        first = self.store.traffic()[0]["acked"]
        self.assertGreaterEqual(first, self.store.traffic()[0]["created"])
        self.clock.ahead += 60
        await self.run_as("worker", "ack", ids=[sent["id"]])
        self.assertEqual(self.store.traffic()[0]["acked"], first)

    async def test_a_computer_with_an_earlier_release_is_named_and_left_alone(self):
        calls = []

        def refuse(host, doc):
            calls.append(host)
            raise MeshError("Unknown peer operation.")
        await self.other(refuse)
        shown = await self.both()
        self.assertEqual({n["host"]: n["earlier"] for n in shown["nodes"]}, {"here": False, "peer": True})
        await self.both()
        self.assertEqual(len(calls), 1)
        self.clock.ahead += AGAIN + 1
        await self.both()
        self.assertEqual(len(calls), 2)

    async def test_a_bad_row_hides_only_itself(self):
        good = {"id": new_id(), "sender": "one@peer", "recipient": "two@peer", "channel": None, "message": "x", "size": 1,
                "created": time.time() + 9999, "status": "read", "error": "", "changed": 1}
        bad = [dict(good, id=new_id(), changed=n + 2, **change) for n, change in enumerate((
            {"sender": "one@else", "recipient": "two@else"}, {"status": "odd"}, {"created": float("nan")},
            {"created": float("inf")}, {"size": float("inf")}, {"channel": 7}, {"acked": float("nan")}))] + [dict(good, id="no", changed=10)]
        await self.other(lambda host, doc: {"node": "a", "rows": [good, *bad], "more": False})
        shown = await self.both()
        self.assertEqual([p["id"] for p in shown["posts"]], [good["id"]])
        self.assertLessEqual(shown["posts"][0]["sent"], shown["now"])
        self.assertEqual(({n["host"]: n["earlier"] for n in shown["nodes"]}["peer"], self.directory.traffic.seen["peer"]),
                         (False, ("a", 10)))

    async def test_a_reply_without_sense_neither_breaks_the_pane_nor_blames_the_release(self):
        for reply in ({}, {"node": "a", "rows": [{}], "more": False}, {"node": "a", "rows": 7, "more": False}):
            self.directory.traffic.pause.clear()
            await self.other(lambda host, doc: reply)
            shown = await self.both()
            self.assertEqual((shown["messages"], [n["earlier"] for n in shown["nodes"]]), (0, [False, False]))
        calls = []

        def endless(host, doc):
            calls.append(doc)
            return {"node": new_id(), "rows": [], "more": True}
        self.directory.traffic.pause.clear()
        await self.other(endless)
        await self.overview()
        await asyncio.gather(*self.directory.traffic.tasks.values())
        self.assertEqual(len(calls), PAGES)

    async def test_a_lost_link_keeps_what_was_known_and_asks_again_at_once(self):
        there = Store(":memory:")
        self.addCleanup(there.db.close)
        with there.db:
            there.track(new_id(), "one@peer", "two@peer", None, "x", "received")
        away = []

        def answer(host, doc):
            if away:
                raise Unreachable("No route to peer.")
            return {"node": there.node(), "rows": there.traffic(doc["after"]), "more": False}
        await self.other(answer)
        await self.both()
        away.append(1)
        shown = await self.both()
        self.assertEqual((shown["messages"], [n["earlier"] for n in shown["nodes"]]), (1, [False, False]))
        self.assertEqual(self.directory.traffic.pause, {})

    async def test_many_messages_for_one_agent_cross_a_page_boundary(self):
        there = Store(":memory:")
        self.addCleanup(there.db.close)
        with there.db:
            for _ in range(PAGE - 2):
                there.track(new_id(), "one@peer", "two@peer", None, "x", "received")
        there.join({"id": "a" * 32, "agent": "one"}, "")
        for _ in range(6):
            there.queue({"id": new_id(), "source": "a" * 32, "target": "b" * 32, "from": "one@peer", "to": "far@away", "message": "y"})
        there.postpone("b" * 32, "No route to away.")

        def answer(host, doc):
            rows = there.traffic(doc["after"], PAGE)
            return {"node": there.node(), "rows": rows, "more": len(rows) == PAGE}
        await self.other(answer)
        await self.both()
        self.assertEqual(len(self.directory.traffic.rows["peer"]), PAGE + 4)
        self.clock.ahead += RETRY_FOR + 1
        there.prune()
        changed = [row["changed"] for row in there.traffic()]
        self.assertEqual((len(changed), len(set(changed))), (PAGE + 4, PAGE + 4))

    async def test_the_text_comes_from_whichever_end_answers(self):
        ident = new_id()
        self.directory.traffic.rows = {"one": {ident: {}}, "two": {ident: {}}}

        def answer(host, doc):
            if host == "one":
                raise Unreachable("No route to one.")
            return {"message": "whole"}
        with mock.patch.object(self.directory.network, "call", side_effect=answer):
            self.assertEqual(await self.directory.traffic.text(ident), "whole")
        with mock.patch.object(self.directory.network, "call", side_effect=Unreachable("No route to one.")):
            with self.assertRaises(Unreachable):
                await self.directory.traffic.text(ident)

    async def test_an_upgrade_fills_the_list_from_the_mailboxes(self):
        read = await self.run_as("lead", "send", to="worker", message="read")
        await self.run_as("worker", "ack", ids=[read["id"]])
        new = await self.run_as("lead", "send", to="worker", message="new")
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder, "mail.sqlite3")
            copy = sqlite3.connect(path)
            self.store.db.backup(copy)
            copy.execute("DROP TABLE messages")
            # The sender's end does not know of the acknowledgement yet.
            copy.execute("UPDATE outbox SET status='received'")
            copy.execute("CREATE TABLE traffic(id TEXT)")
            copy.commit()
            copy.close()
            for _ in range(2):
                upgraded = Store(path)
                self.assertEqual([(r["id"], r["recipient"], r["message"], r["status"]) for r in upgraded.traffic()],
                                 [(read["id"], self.target["address"], "read", "acknowledged"),
                                  (new["id"], self.target["address"], "new", "received")])
                self.assertFalse(upgraded.db.execute("SELECT 1 FROM sqlite_master WHERE name='traffic'").fetchall())
                self.assertEqual([r["acked"] for r in upgraded.traffic()], [None, None])
                # The release before this one had the table without the time.
                upgraded.db.execute("ALTER TABLE messages DROP COLUMN acked")
                upgraded.db.close()

    async def test_a_linked_computer_gets_the_messages_and_their_text(self):
        sent = await self.run_as("lead", "send", to="worker", message="hello")
        reply = await self.directory.receive("peer", {"op": "traffic", "node": "", "after": 0})
        self.assertEqual([row["message"] for row in reply["rows"]], ["hello"])
        after = reply["rows"][-1]["changed"]
        again = await self.directory.receive("peer", {"op": "traffic", "node": reply["node"], "after": after})
        self.assertEqual(again["rows"], [])
        # The number comes from a database that is gone.
        fresh = await self.directory.receive("peer", {"op": "traffic", "node": new_id(), "after": after})
        self.assertEqual(len(fresh["rows"]), 1)
        self.assertEqual(await self.directory.receive("peer", {"op": "text", "id": sent["id"]}), {"message": "hello"})

    async def test_the_computers_with_their_agents_and_what_is_wrong(self):
        network = self.directory.network
        far = self.directory.validate(self.remote("far"), "far")
        network.table = {**network.table, "far": (("here", "near", "far"), [far])}
        network.diallers = {"lost": None, "far": None, "nick": None}
        network.learned = {"nick": "far"}
        network.errors = {"lost": "Mesh does not answer on lost. Run mesh start there.", "mesh.hosts": "Rex has no host x.",
                          "nick": "Lost the link to nick."}
        await self.run_as("lead", "send", to="worker", message="hi")
        shown = await self.overview()
        self.assertEqual([(n["host"], n["path"], len(n["agents"]), n["error"], n["messages"]) for n in shown["nodes"]],
                         [("here", ["here"], 2, "", 1), ("far", ["here", "near", "far"], 1, "Lost the link to nick.", 0),
                          ("lost", [], 0, "Mesh does not answer on lost. Run mesh start there.", 0)])
        lead, worker = shown["nodes"][0]["agents"]
        self.assertEqual((lead["channels"], lead["unread"], lead["watching"]), (["work"], 0, False))
        self.assertEqual(worker["unread"], 1)
        self.assertNotIn("unread", shown["nodes"][1]["agents"][0])
        self.assertEqual((shown["error"], shown["hourly"][-1], sum(shown["hourly"])), ("Rex has no host x.", 1, 1))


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

    async def test_any_record_can_say_that_the_agent_waits_for_the_user(self):
        records = [{"app": "claude-code", "state": "working", "owner": {"pid": 42, "name": "agent"}}]
        report = self.rex.run

        async def several(*args, **options):
            return {"records": records} if "program_status" in args else await report(*args, **options)
        with mock.patch.object(self.rex, "run", several):
            self.assertFalse(await self.rex.check("rex:" + self.BLOCK, "claude-code/42"))
            records.append({"app": "tool", "state": "blocked"})
            self.assertTrue(await self.rex.check("rex:" + self.BLOCK, "claude-code/42"))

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
    """How the Rex backend gives an agent a line."""
    PANE = "block:11111111-2222-4333-8444-555555555555"

    def setUp(self):
        self.rex = Rex()
        self.ran, self.states = [], [False, False]

        async def run(*args, **options):
            self.ran.append(args)

        async def identity(block):
            state = self.states.pop(0)
            if isinstance(state, Exception):
                raise state
            return "codex/42", state
        for name, stand_in in (("run", run), ("identity", identity)):
            patch = mock.patch.object(self.rex, name, stand_in)
            patch.start()
            self.addCleanup(patch.stop)
        patch = mock.patch("rexbackend.mesh.rex.ENTER_AFTER", 0)
        patch.start()
        self.addCleanup(patch.stop)

    async def notify(self, thread=""):
        await self.rex.notify("rex:" + self.PANE, "codex/42" + thread, "line")

    async def test_the_text_and_then_enter(self):
        await self.notify()
        target = ("-s", self.PANE, "-b", self.PANE)
        self.assertEqual(self.ran, [("send", *target, "line"), ("send-key", *target, "enter")])

    async def test_no_keys_go_to_a_shell_or_to_a_question_for_the_user(self):
        for problem in (True, Gone("exited"), MeshError("another program")):
            for before in ([], [False]):
                self.states, self.ran = [*before, problem], []
                with self.assertRaises(MeshError) as caught:
                    await self.notify()
                self.assertEqual(type(caught.exception), MeshError if problem is True else type(problem))
                self.assertEqual([args[0] for args in self.ran], ["send"] * len(before))

    async def test_a_code_is_typed_even_when_codex_has_a_queue(self):
        with mock.patch("rexbackend.mesh.rex.queue_codex") as queue:
            await self.rex.type("rex:" + self.PANE, "codex/42:" + THREAD, "code")
            self.assertEqual(len(self.ran), 2)
            self.states = [False]
            await self.notify(":" + THREAD)
        queue.assert_awaited_once_with(THREAD, "line")
        self.assertEqual(len(self.ran), 2)

    async def test_what_codex_says_about_its_queue(self):
        with tempfile.TemporaryDirectory() as folder:
            command = Path(folder, "codex")
            with mock.patch.dict(os.environ, PATH=folder):
                command.write_text("#!/bin/sh\nexit 0\n")
                command.chmod(0o700)
                await queue_codex(THREAD, "line")
                command.write_text("#!/bin/sh\nexit 1\n")
                with self.assertRaisesRegex(MeshError, "did not queue"):
                    await queue_codex(THREAD, "line")
                command.unlink()
                with self.assertRaisesRegex(MeshError, "did not queue"):
                    await queue_codex(THREAD, "line")


class Hosts(Case):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.backend = self.directory.backend = Rex()

    async def test_destinations_are_the_rex_hosts(self):
        def host(label):
            return {"host": {"label": label, "endpoints": ["https://rex.example.net", "ssh://me@example.net"]}}
        listed = {"hosts": [host(s) for s in ("Hub", "Lab box", "lab-box", "Here", "?")]}
        done = subprocess.CompletedProcess([], 0, json.dumps(listed))
        with tempfile.TemporaryDirectory() as home, mock.patch.dict(os.environ, HOME=home, MESH_HOST="here"):
            config = Path(home, "config.yaml")
            os.environ["DOTFILES_CONFIG"] = str(config)
            for key in ("MESH_HOSTS", "ZDOTDIR"):
                os.environ.pop(key, None)
            with mock.patch("rexbackend.mesh.rex.subprocess.run", return_value=done):
                self.assertEqual(destinations(self.backend),
                                 ({"hub": "Hub", "lab-box": "Lab box", "lab-box-2": "lab-box"}, ""))
                config.write_text("mesh:\n  hosts: [lab-box, Hub]\n")
                self.assertEqual(destinations(self.backend), ({"lab-box": "Lab box", "hub": "Hub"}, ""))
                # One name that Rex lost does not cut the other links.
                config.write_text("mesh:\n  hosts: [hub, gone]\n")
                self.assertEqual(destinations(self.backend), (
                    {"hub": "Hub"}, "Rex has no host gone. Compare mesh.hosts in config.yaml with rex hosts."))
                # The environment beats the file.
                os.environ["MESH_HOSTS"] = "hub"
                self.assertEqual(destinations(self.backend), ({"hub": "Hub"}, ""))
                del os.environ["MESH_HOSTS"]
            with mock.patch("rexbackend.mesh.rex.subprocess.run", side_effect=OSError):
                config.unlink()
                self.assertEqual(destinations(self.backend), (None, ""))
            with mock.patch("rexbackend.mesh.rex.subprocess.run", side_effect=AssertionError("Rex must not be asked")):
                os.environ["MESH_HOSTS"] = ""
                self.assertEqual(destinations(self.backend), ({}, ""))
                del os.environ["MESH_HOSTS"]
                config.write_text("mesh:\n  hosts: []\n")
                self.assertEqual(destinations(self.backend), ({}, ""))
                # A file that does not parse is an error to report, not a reason to link everything.
                config.write_text("mesh:\n\tx: 1\n")
                with self.assertRaises(MeshError):
                    destinations(self.backend)

    async def test_a_wake_that_fails_is_tried_again_and_one_that_works_is_not(self):
        network, wakes = self.directory.network, []

        @contextlib.asynccontextmanager
        async def reach(host):
            reader = asyncio.StreamReader()
            reader.feed_eof()
            yield reader, mock.Mock(**{"is_closing.return_value": False,
                                       "transport.get_write_buffer_size.return_value": 0})

        async def wake(host):
            wakes.append(host)
            if len(wakes) == 1:
                raise MeshError("Rex timed out.")

        real, rounds = asyncio.sleep, []

        async def sleep(seconds):
            rounds.append(seconds)
            if len(rounds) > 6:
                raise asyncio.CancelledError
            await real(0)
        with mock.patch.object(self.backend, "reach", reach), mock.patch.object(self.backend, "wake", wake), \
                mock.patch("rexbackend.mesh.network.asyncio.sleep", sleep):
            with self.assertRaises(asyncio.CancelledError):
                await network.dial("lab", "Lab")
        self.assertEqual(wakes, ["Lab", "Lab"])
        self.assertEqual(network.errors["lab"], "Mesh does not answer on Lab. Run mesh start there.")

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
            for column in ("channel", "noticed"):
                old.execute(f"ALTER TABLE inbox DROP COLUMN {column}")
            old.execute("DROP TABLE channels")
            old.execute("DROP TABLE meta")
            old.close()
            nodes = set()
            for _ in range(2):
                store = Store(path)
                columns = {r["name"] for r in store.db.execute("PRAGMA table_info(inbox)")}
                self.assertLessEqual({"channel", "noticed"}, columns)
                nodes.add(store.node())
                store.db.close()
            self.assertEqual(len(nodes), 1)


class Setting(unittest.TestCase):
    """setting() reads the environment first, then config.yaml, then the default."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.config = Path(folder.name) / "config.yaml"
        patch = mock.patch.dict(os.environ, DOTFILES_CONFIG=str(self.config))
        patch.start()
        self.addCleanup(patch.stop)
        for key in ("MESH_HOST", "MESH_HOSTS", "MESH_MACHINE"):
            os.environ.pop(key, None)

    def test_environment_beats_config_and_config_beats_default(self):
        self.assertEqual((setting("MESH_HOST"), setting("MESH_HOST", "fallback")), ("", "fallback"))
        self.config.write_text("mesh:\n  host: station\n")
        self.assertEqual(setting("MESH_HOST", "fallback"), "station")
        with mock.patch.dict(os.environ, MESH_HOST="desk"):
            self.assertEqual(setting("MESH_HOST", "fallback"), "desk")

    def test_hosts_become_names_and_an_empty_list_means_none(self):
        self.assertIsNone(setting("MESH_HOSTS", None))
        self.config.write_text("mesh:\n  hosts: [Hub, Lab box]\n")
        self.assertEqual(setting("MESH_HOSTS", None), "Hub Lab-box")
        self.config.write_text("mesh:\n  hosts: []\n")
        self.assertEqual(setting("MESH_HOSTS", None), "")
        self.config.write_text("mesh:\n  host: station\n")
        self.assertIsNone(setting("MESH_HOSTS", None))

    def test_a_machine_policy_is_read_as_json_and_a_broken_file_is_an_error_when_strict(self):
        self.config.write_text("mesh:\n  machine: {spawn: false, allow_projects: [app]}\n")
        self.assertEqual(json.loads(setting("MESH_MACHINE", "{}")), {"spawn": False, "allow_projects": ["app"]})
        self.config.write_text("mesh:\n\tx: 1\n")
        self.assertEqual(setting("MESH_HOST", "x"), "x")
        with self.assertRaises(MeshError):
            setting("MESH_HOSTS", None, strict=True)
        self.config.write_text("mesh: text\n")
        with self.assertRaises(MeshError):
            setting("MESH_HOSTS", None, strict=True)


if __name__ == "__main__":
    unittest.main()
