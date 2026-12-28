"""Fleet events: a service of one computer tells every agent in general that a machine is under pressure or healthy.
Directories and fake networks in memory, then separate daemons through the command."""
import asyncio
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mesh_rig import Cluster, Pane  # noqa: E402
from test_mesh_protocol import Case  # noqa: E402
from rexbackend.mesh import MeshError, Unreachable, fleet, new_id  # noqa: E402
from rexbackend.mesh.identity import Caller  # noqa: E402
from rexbackend.mesh.store import Store  # noqa: E402

EVENT = "0123456789abcdef0123456789abcdef"
LOAD = "Fleet alert: build-1 is under sustained load (CPU, memory). Serialize work until the load clears."
HEALTHY = "Fleet: build-1 is healthy again. Normal parallel work can resume."


def warning(**extra):
    return {"op": "fleet", "id": EVENT, "host": "build-1", "state": "warning", "reason": "cpu,memory", **extra}


class Words(unittest.TestCase):
    def test_the_words_come_from_mesh(self):
        event = fleet.parse(warning(reason="memory,cpu,cpu"))
        self.assertEqual((event["reasons"], fleet.text(event)), (["cpu", "memory"], LOAD))
        self.assertEqual(fleet.text(fleet.parse(warning(reason="unreachable"))),
                         "Fleet alert: build-1 is unreachable. Do not schedule new work there until it answers.")
        both = fleet.text(fleet.parse(warning(reason="disk,unreachable")))
        self.assertEqual(both, "Fleet alert: build-1 is unreachable and under sustained load (disk). "
                               "Serialize work until the load clears. Do not schedule new work there until it answers.")
        self.assertEqual(fleet.text(fleet.parse(warning(state="recovered", reason=None))), HEALTHY)

    def test_bad_input_is_refused(self):
        bad = [dict(id="ABCDEF0123456789abcdef0123456789"), dict(id=EVENT[:-1]), dict(id=None), dict(id=EVENT + "0"),
               dict(host="-x"), dict(host="a b"), dict(host="a\nb"), dict(host="a/b"), dict(host="é"),
               dict(host="a" * 64), dict(host=""), dict(host=None), dict(state="critical"), dict(state=None),
               dict(reason=None), dict(reason=""), dict(reason="cpu,"), dict(reason="load"), dict(reason="CPU"),
               dict(reason="cpu memory"), dict(reason=["cpu", 3]), dict(reason={"cpu": 1}),
               dict(state="recovered"), dict(state="recovered", reason="cpu")]
        for change in bad:
            with self.assertRaises(MeshError, msg=change):
                fleet.parse({**warning(), **change})
        self.assertEqual(fleet.parse({**warning(), "host": "a" * 63})["machine"], "a" * 63)
        self.assertEqual(fleet.parse({**warning(), "host": "web-1.lan_2"})["machine"], "web-1.lan_2")


class Sending(Case):
    async def fleet(self, caller=Caller(), **extra):
        return await self.directory.command(warning(**extra), caller)

    def mail(self, member=None):
        return [r for r in self.store.inbox((member or self.target)["id"], 50) if r["kind"] == "message"]

    async def test_every_agent_in_general_gets_it_once_from_the_system(self):
        reply = await self.fleet()
        self.assertEqual((reply["message"], reply["recipients"], reply["delivered"], reply["pending"], reply["failed"]),
                         (LOAD, 2, 2, 0, 0))
        for member in (self.source, self.target):
            (row,) = self.mail(member)
            self.assertEqual((row["sender"], row["channel"], row["message"], row["delivery"]),
                             ("fleet@here", "general", LOAD, "pending"))
        # It is in the history of the pane, from a sender that is no agent.
        sent = {r["recipient"]: r for r in self.store.traffic()}
        self.assertEqual({r["sender"] for r in sent.values()}, {"fleet@here"})

    async def test_an_agent_reads_and_acknowledges_it(self):
        await self.fleet()
        (row,) = await self.run_as("worker", "inbox")
        self.assertEqual((row["from"], row["message"], row["channel"]), ("fleet@here", LOAD, "general"))
        self.assertEqual((await self.run_as("worker", "ack"))["unread"], 0)
        (mail,) = self.mail()
        self.assertEqual(mail["ack"], 2)  # The system sender confirmed it. Nobody is left to tell.
        self.assertEqual(self.store.sent(fleet.member("here")["id"], mail["id"])["status"], "acknowledged")
        self.assertEqual({r["recipient"]: r["status"] for r in self.store.traffic()},
                         {self.target["address"]: "acknowledged", self.source["address"]: "received"})
        # The other agent still has it.
        self.assertEqual(len(await self.run_as("lead", "inbox")), 1)

    async def test_a_watch_prints_it(self):
        rows, writer = [], mock.Mock()
        reader = asyncio.StreamReader()
        writer.write = lambda raw: rows.append(json.loads(raw))
        task = asyncio.create_task(self.directory.watch({}, self.callers["worker"], reader, writer))
        await asyncio.sleep(0)
        await self.fleet()
        self.assertEqual([(r["from"], r["message"]) for r in rows], [("fleet@here", LOAD)])
        reader.feed_eof()
        await task
        # A replay prints nothing again.
        await self.fleet()
        self.assertEqual(len(rows), 1)

    async def test_a_retry_is_delivered_once(self):
        first = await self.fleet()
        for _ in range(3):
            again = await self.fleet()
        self.assertEqual((first["queued"], again["queued"], again["recipients"], again["delivered"]), (2, 0, 2, 2))
        self.assertEqual(len(self.mail()), 1)
        # Not after the mailbox forgot it either.
        await self.run_as("worker", "inbox")
        await self.run_as("worker", "ack")
        self.clock.move(2 * 86400)
        self.store.prune()
        print([dict(r) for r in self.mail()])
        self.assertEqual(self.mail(), [])
        await self.fleet()
        self.assertEqual(self.mail(), [])

    async def test_a_newcomer_gets_what_the_others_have(self):
        await self.fleet()
        newcomer = await self.member("late")
        reply = await self.fleet()
        self.assertEqual((reply["queued"], reply["recipients"], reply["delivered"]), (1, 3, 3))
        self.assertEqual([len(self.mail(m)) for m in (self.source, self.target, newcomer)], [1, 1, 1])

    async def test_a_restart_in_the_middle_loses_nothing_and_doubles_nothing(self):
        folder = tempfile.mkdtemp()
        path = Path(folder) / "mail.sqlite3"
        self.store.db.close()
        store = Store(path)
        self.directory.store = self.store = store
        for member in (self.source, self.target):
            store.join(member, self.directory.owner(member) or "fake/1")
        self.directory.members = {m["address"]: m for m in (self.source, self.target)}
        down = self.remote("far", "far")
        self.directory.members[down["address"]] = down

        async def lost(host, doc):
            raise Unreachable("offline")
        with mock.patch.object(self.directory.network, "call", lost), mock.patch("rexbackend.mesh.directory.FLEET_WAIT", 0.01):
            reply = await self.fleet()
        self.assertEqual((reply["recipients"], reply["pending"], reply["delivered"]), (3, 3, 0))
        store.db.close()
        # A new process opens the same file. The command that failed to be sure is run again with the same ID.
        store = Store(path)
        self.addCleanup(store.db.close)
        self.directory.store = self.store = store
        self.assertEqual(store.pending_count(), 3)
        sent = []

        async def route(host, doc):
            sent.append(doc)
            return await self.directory.receive("here", doc) if host == "here" else {"status": "received"}
        with mock.patch.object(self.directory.network, "call", route):
            await self.directory.retry_batch()
            reply = await self.fleet()
        self.assertEqual((reply["queued"], reply["recipients"], reply["delivered"], reply["pending"]), (0, 3, 3, 0))
        self.assertEqual(len(sent), 3)
        self.assertEqual(len(self.mail()), 1)
        self.assertTrue(all(d["op"] == "message" and d["message"] == LOAD for d in sent))

    async def test_the_same_id_cannot_tell_another_event(self):
        await self.fleet()
        for change in (dict(host="other"), dict(state="recovered", reason=None), dict(reason="disk")):
            with self.assertRaisesRegex(MeshError, "already in use"):
                await self.fleet(**change)
        # Another order and a repeated reason is the same event.
        self.assertEqual((await self.fleet(reason="memory,cpu,memory"))["queued"], 0)
        self.assertEqual([r["message"] for r in self.mail()], [LOAD])

    async def test_recovery_has_its_own_id_and_words(self):
        await self.fleet()
        other = "f" * 32
        reply = await self.fleet(id=other, state="recovered", reason=None)
        self.assertEqual((reply["message"], reply["queued"], reply["delivered"]), (HEALTHY, 2, 2))
        self.assertEqual([r["message"] for r in self.mail()], [LOAD, HEALTHY])

    async def test_it_succeeds_without_anybody_to_tell(self):
        for label in ("lead", "worker"):
            await self.run_as(label, "leave")
        reply = await self.fleet()
        self.assertEqual((reply["recipients"], reply["queued"], reply["failed"]), (0, 0, 0))

    async def test_bad_input_changes_nothing(self):
        for change in (dict(host="a b"), dict(id="x"), dict(state="x"), dict(reason="load"), dict(reason="")):
            with self.assertRaises(MeshError):
                await self.fleet(**change)
        self.assertEqual((self.mail(), self.store.pending_count(), self.store.traffic()), ([], 0, []))

    async def test_an_agent_cannot_speak_as_the_fleet(self):
        with self.assertRaisesRegex(MeshError, "service"):
            await self.fleet(self.callers["lead"])
        self.assertEqual(self.mail(), [])
        # A service has no pane and needs no Rex for it.
        self.assertEqual((await self.fleet(Caller()))["delivered"], 2)

    async def test_the_system_sender_is_in_the_roster_but_takes_no_mail_and_is_nobody_to_list(self):
        await self.fleet()
        me = fleet.member("here")
        self.assertIn(me["address"], self.directory.members)
        self.assertEqual({m["agent"].split("-")[0] for m in self.directory.listed({})}, {"lead", "worker"})
        self.assertNotIn("fleet@here", [a for row in self.directory.channels() for a in row["agents"]])
        with self.assertRaisesRegex(MeshError, "no mail"):
            await self.run_as("lead", "send", to="fleet@here", message="hi")
        doc = self.directory.pair(self.source, me, "message", message="hi", id=new_id())
        with self.assertRaisesRegex(MeshError, "no mail"):
            await self.directory.receive("here", doc)
        # An earlier release lists it in general, so its broadcast reaches it. That succeeds and keeps nothing.
        broadcast = {**doc, "channel": "general"}
        self.assertEqual((await self.directory.receive("here", broadcast))["status"], "received")
        self.assertEqual((await self.directory.receive("here", broadcast))["status"], "received")
        self.assertEqual(self.store.inbox(me["id"], 10), [])
        self.assertNotIn(me["id"], self.store.overdue(0, 0))
        for bad in (dict(source=new_id()), dict(channel="work"), dict(message="")):
            with self.assertRaises(MeshError):
                await self.directory.receive("here", {**broadcast, **bad})
        remote = self.remote("far", "peer")
        self.see(remote, hosts=("peer",))
        forged = self.directory.pair(remote, me, "message", message="hi", id=new_id(), channel="general")
        with self.assertRaises(MeshError):
            await self.directory.receive("evil", forged)
        # An agent cannot join or act as it, and its pane is never probed.
        self.assertFalse(self.backend.proves(self.directory.owner(me), self.callers["lead"]))
        self.assertIn(me["address"], self.directory.members)

    async def test_an_unmodified_peer_takes_it_as_a_message_and_acknowledges(self):
        """The wire holds only what an earlier release already reads."""
        remote = self.remote("far", "peer")
        self.see(remote, hosts=("peer",))
        sent = []

        async def route(host, doc):
            sent.append(doc)
            return {"status": "received"}
        with mock.patch.object(self.directory.network, "call", route):
            reply = await self.fleet()
        far = [d for d in sent if d["to"] == remote["address"]]
        self.assertEqual(len(far), 1)
        self.assertEqual((far[0]["op"], far[0]["channel"], far[0]["message"], far[0]["from"]),
                         ("message", "general", LOAD, "fleet@here"))
        self.assertEqual(reply["delivered"], 3)
        # Its acknowledgement comes back as that of any message.
        self.see(remote, hosts=("peer",))
        ack = {"op": "ack", "from": remote["address"], "source": remote["id"], "id": far[0]["id"],
               "to": "fleet@here", "target": fleet.member("here")["id"]}
        self.assertEqual((await self.directory.receive("peer", ack))["status"], "acknowledged")
        other = self.directory.pair(remote, fleet.member("here"), "ack", id=new_id())
        with self.assertRaises(MeshError):
            await self.directory.receive("peer", other)

    async def test_a_failed_send_is_not_reported_as_delivered(self):
        remote = self.remote("far", "peer")
        self.see(remote, hosts=("peer",))

        async def refuse(host, doc):
            if host == "peer":
                raise MeshError("The recipient left or changed.")
            return await self.directory.receive(host, doc)
        with mock.patch.object(self.directory.network, "call", refuse):
            reply = await self.fleet()
        self.assertEqual((reply["recipients"], reply["delivered"], reply["failed"]), (3, 2, 1))

    async def test_an_event_with_nobody_to_tell_is_remembered(self):
        for label in ("lead", "worker"):
            await self.run_as(label, "leave")
        await self.fleet()
        with self.assertRaisesRegex(MeshError, "already in use"):
            await self.fleet(host="other")
        self.clock.move(8 * 86400)
        self.store.prune()
        self.assertEqual((await self.fleet(host="other"))["host"], "other")


class Commands(Cluster):
    """The command and the daemons, as a service without a pane runs it."""

    def service(self, host):
        """A process that is no agent and has no pane, as a systemd unit is."""
        if ("service", host) not in self.panes:
            self.panes["service", host] = Pane(self.root, "service-" + host, app="service")
        return self.panes["service", host]

    def command(self, host, *args, agent=None, env=(), text=None):
        if agent is None and args[:1] == ("fleet",):
            return self.service(host).run([sys.executable, self.nodes[host], *args], self.env(host, **dict(env)), text)
        return super().command(host, *args, agent=agent, env=env, text=text)

    def fleet(self, host, *args, **options):
        return self.run_mesh(host, "fleet", *args, **options)

    def test_a_service_without_rex_reaches_agents_on_two_computers(self):
        for host, peers in (("a", "b"), ("b", "a")):
            self.node(host, peers)
        self.join("a", "worker")
        self.join("b", "reader")
        self.wait_for(lambda: self.roster("a"), lambda rows: "reader@b" in rows)
        self.run_mesh("b", "list")
        # No pane, no REX_BLOCK, and a PATH where rex is only the test double.
        args = ("--host", "build-1", "--state", "warning", "--id", EVENT, "--reason", "cpu")
        reply = self.fleet("a", *args)
        self.assertEqual((reply["recipients"], reply["failed"]), (2, 0))
        again = self.fleet("a", *args)
        self.assertEqual(again["queued"], 0)
        words = "Fleet alert: build-1 is under sustained load (CPU). Serialize work until the load clears."
        for host, agent in (("a", "worker"), ("b", "reader")):
            (mail,) = self.wait_for(lambda: self.inbox(host, agent), lambda rows: len(rows) == 1)
            self.assertEqual((mail["from"], mail["message"], mail["channel"], mail["acknowledged"]),
                             ("fleet@a", words, "general", False))
            self.run_mesh(host, "ack", mail["id"], agent=agent)
        reader = self.wait_for(lambda: self.inbox("b", "reader"), lambda rows: rows[0]["acknowledged"])
        self.assertEqual(len(reader), 1)
        # The other computer can send one as well, and a recovery follows.
        done = self.fleet("b", "--host", "build-1", "--state", "recovered", "--id", "e" * 32)
        self.assertEqual((done["delivered"], done["message"]),
                         (2, "Fleet: build-1 is healthy again. Normal parallel work can resume."))
        self.wait_for(lambda: self.inbox("a", "worker"), lambda rows: len(rows) == 2)

    def test_bad_input_and_agents_are_refused_with_an_error(self):
        self.node("a")
        self.join("a", "worker")
        good = ("--host", "build-1", "--state", "warning", "--id", EVENT, "--reason", "cpu")
        bad = [("--host", "a b"), ("--state", "alert"), ("--id", "nope"), ("--reason", "heat"), ("--reason", "")]
        for change in bad:
            args = dict(zip(good[::2], good[1::2]))
            args.update([change])
            result = self.command("a", "fleet", *(x for pair in args.items() for x in pair))
            self.assertEqual((result.returncode, list(json.loads(result.stdout))), (2, ["error"]), (change, result.stdout))
        result = self.command("a", "fleet", *good[:6])  # A warning without reasons.
        self.assertEqual(result.returncode, 2)
        result = self.command("a", "fleet", "--host", "x", "--state", "recovered", "--id", EVENT, "--reason", "cpu")
        self.assertEqual(result.returncode, 2)
        # An agent cannot use it, and nothing arrived.
        result = self.command("a", "fleet", *good, agent="worker")
        self.assertEqual(result.returncode, 2)
        self.assertIn("service", json.loads(result.stdout)["error"])
        self.assertEqual(self.inbox("a", "worker"), [])
        self.assertEqual(self.fleet("a", *good)["delivered"], 1)


if __name__ == "__main__":
    unittest.main()
