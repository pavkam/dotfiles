"""Rich mail between real daemons and through the local phone adapter."""
import base64
import json
import unittest
from unittest.mock import AsyncMock, Mock

from mesh_rig import Cluster
from rexbackend.mesh import MeshError, new_id
from rexbackend.mesh.cockpit import Cockpit
from rexbackend.mesh.directory import Directory


class Mail(Cluster):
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
