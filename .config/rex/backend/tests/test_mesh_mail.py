"""Rich mail between real daemons and through the local phone adapter."""
import base64
import json
import unittest
from unittest.mock import AsyncMock, Mock

from mesh_rig import Cluster
from rexbackend.mesh import MeshError, new_id
from rexbackend.mesh.cockpit import Cockpit, Rejected
from rexbackend.mesh.directory import Directory


class Mail(Cluster):
    def test_me_is_always_the_verified_sender(self):
        self.node("a")
        for agent in ("alice", "bob"):
            self.join("a", agent)
            sent = self.run_mesh("a", "send", "me", "Note to self", agent=agent)
            self.assertEqual(sent["to"], agent + "@a")
            self.assertEqual(self.inbox("a", agent)[-1]["id"], sent["id"])
            self.run_mesh("a", "send", "human", "Nobody home", agent=agent, error=True)

    def test_attachment_and_reply_across_relay(self):
        for host, peers in (("a", ""), ("c", ""), ("b", "a c")):
            self.node(host, peers)
        self.join("a", "writer")
        self.join("c", "reader")
        self.join("c", "other")
        self.run_mesh("b", "start")
        self.wait_for(lambda: self.roster("a"), lambda rows: "reader@c" in rows)
        source = self.root / "sample.bin"
        source.write_bytes(bytes(range(256)) * 5000)
        receipt = self.run_mesh("a", "send", "reader", "Which?", "--type", "question", "--choice", "A",
                                "--choice", "B", "--file", str(source), "Look", agent="writer")
        self.assertEqual(receipt["status"], "received")
        mail = self.inbox("c", "reader")[-1]
        self.assertEqual(mail["content"]["choices"], ["A", "B"])
        self.assertNotIn("data", mail["content"]["attachments"][0])
        dest = self.root / "saved"
        args = ("save", mail["id"], "sample", str(dest))
        self.run_mesh("c", *args, agent="other", error=True)
        self.assertFalse(dest.exists())
        self.run_mesh("c", *args, agent="reader")
        self.assertEqual(dest.read_bytes(), source.read_bytes())
        self.run_mesh("c", "ack", mail["id"], agent="reader")
        self.run_mesh("c", "reply", mail["id"], "A", agent="reader")
        answer = self.inbox("a", "writer")[-1]
        self.assertEqual(answer["content"]["reply_to"], mail["id"])
        self.assertEqual(answer["message"], "A")


class Phone(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.d = d = Directory("here", ":memory:", Mock())
        self.addCleanup(d.store.db.close)
        self.phone = d.cockpit = Cockpit(d, "subscriber")
        self.assertEqual(d.resolve("subscriber"), self.phone.member)
        self.writer = d.validate(dict(agent="writer", id=new_id(), role="dev", description="Testing",
                                      workspace="", channels={"team": "Decisions"}, **{"from": "rex:block:one"}), "here")
        d.store.join(self.writer, "test/1")
        d.members = {m["address"]: m for m in d.local()}
        d.network.call = AsyncMock(return_value={"status": "acknowledged"})

    async def test_late_ack_supersedes_timeout_but_not_rejection(self):
        store = self.d.store
        for rejected in (False, True):
            doc = self.d.envelope(self.writer, self.phone.member, "Lost receipt")
            store.queue(doc)
            store.db.execute("UPDATE outbox SET created=created-900")
            store.db.execute("UPDATE messages SET created=created-900")
            store.prune()
            ident, aid = doc["id"], self.writer["id"]
            self.assertEqual(store.receipt(aid, ident)["status"], "failed")
            store.receive_ack(aid, ident, self.phone.ident, rejected)
            store.receive_ack(aid, ident, self.phone.ident)
            final = store.receipt(aid, ident)
            self.assertEqual(final["status"], "failed" if rejected else "acknowledged")
            traffic = store.db.execute("SELECT status,error FROM messages WHERE id=?", (ident,)).fetchone()
            self.assertEqual(tuple(traffic), (final["status"], final.get("error", "")))

    async def test_invalid_notice_fails_receipt_even_after_lost_ack(self):
        d, phone = self.d, self.phone
        doc = d.envelope(self.writer, phone.member, "Invalid chart")
        d.store.queue(doc)
        await d.receive("here", doc)
        phone.api = AsyncMock(side_effect=Rejected())
        await phone.deliver(d.store.incoming(phone.ident, doc["id"]))
        self.assertFalse(d.store.unread(phone.ident))
        ack = d.network.call.call_args.args[1]
        self.assertTrue(ack["rejected"])
        d.network.call = AsyncMock(side_effect=d.receive)
        receipt = await d.receipt(self.writer, doc["id"])
        self.assertEqual(receipt["status"], "failed")
        await d.receive("here", ack)
        self.assertEqual(d.store.receipt(self.writer["id"], doc["id"]), receipt)

    def test_human_preserves_previous_mailbox_identity(self):
        import hashlib
        previous = hashlib.sha256(f"{self.d.store.node()}:cockpit:me".encode()).hexdigest()[:32]
        phone = Cockpit(self.d, "human")
        self.assertEqual(phone.ident, previous)
        self.assertEqual(phone.member["address"], "human@here")

    async def test_round_trip(self):
        d, phone = self.d, self.phone
        ident = new_id()
        file = dict(kind="file", name="test", filename="test.txt", data=base64.b64encode(b"hello").decode())
        doc = d.envelope(self.writer, phone.member, "Proceed?", payload=dict(
            type="question", choices=["Yes", "No"], attachments=[file]))
        doc["id"] = ident
        await d.receive("here", doc)
        row = d.store.incoming(phone.ident, ident)
        async def submit(method, path, body):
            if method == "PUT":
                self.assertEqual(body, b"hello")
                return {"sha256": path.split("/")[-1]}
            self.assertEqual(body["choices"], ["Yes", "No"])
            self.assertNotIn("data", body["attachments"][0])
            self.assertEqual(body["mesh"]["from"], "writer@here")
            return dict(requestId=body["requestId"], duplicate=False, push="accepted")
        phone.api = AsyncMock(side_effect=submit)
        await phone.deliver(row)
        self.assertFalse(d.store.unread(phone.ident))
        key = phone.api.call_args.args[-1]["requestId"]
        answer = dict(id=new_id(), requestId=key, text="Yes", **{"from": "writer@here"})
        with self.assertRaises(MeshError):
            await phone.answer({**answer, "from": "other@here"})
        await phone.answer(answer)
        await phone.answer(answer)
        self.assertEqual(d.store.pending_count(), 1)
        reply = json.loads(d.store.next_pending(self.writer["id"])["document"])
        self.assertEqual((reply["message"], reply["reply_to"], reply["from"]), ("Yes", ident, "subscriber@here"))

    async def test_reply_channel_comes_from_the_delivered_message(self):
        d, phone = self.d, self.phone
        doc = d.envelope(self.writer, phone.member, "Ready?", payload={"reply_channel": "team"})
        await d.receive("here", doc)
        row = d.store.incoming(phone.ident, doc["id"])
        phone.api = AsyncMock(side_effect=lambda method, path, body: {
            "requestId": body["requestId"], "duplicate": False, "push": "accepted"})
        await phone.deliver(row)
        key = phone.api.call_args.args[-1]["requestId"]
        reply = dict(id=new_id(), requestId=key, text="Ready\u00a0now\r👩‍💻", replyChannel="general", **{"from": "writer@here"})
        phone.api = AsyncMock(side_effect=[[{**reply, "id": new_id(), "requestId": "missing"}, reply], {}])
        await phone.collect()
        await phone.forward()
        self.assertEqual(phone.health["pending_replies"], 1)
        mail = json.loads(d.store.next_pending(self.writer["id"])["document"])
        self.assertEqual(mail["channel"], "team")
        self.assertEqual(mail["message"], "Ready now\n👩‍💻")
        self.assertEqual(mail["reply_to"], doc["id"])

    async def test_subscriber_rejects_overflow_before_receipt(self):
        d = self.d
        doc = d.envelope(self.writer, self.phone.member, "x" * 301, payload={"details": "x" * 50000})
        with self.assertRaises(MeshError):
            await d.receive("here", doc)
        self.assertEqual(d.store.unread(self.phone.ident), [])
