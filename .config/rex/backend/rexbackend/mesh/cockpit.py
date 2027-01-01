"""A standing Mesh mailbox whose local client is Cockpit. Only the daemon talks to it."""
import asyncio
import base64
import hashlib
import http.client
import json
import logging
from pathlib import Path
import time
import uuid
from contextlib import closing

from . import MeshError, message_text, name
from .content import SIGNALS

ROOT = "/internal/notifications"


class Rejected(MeshError):
    """Invalid content will not improve with retries."""


class Conflict(MeshError):
    """The file may already belong to a submitted notice."""


def request(method, path, body=None):
    # No proxy, redirects, hostname from a message or configurable remote destination.
    binary = isinstance(body, bytes)
    payload = body if binary or body is None else json.dumps(body, ensure_ascii=False).encode()
    media = "application/octet-stream" if binary else "application/json"
    with closing(http.client.HTTPConnection("127.0.0.1", 18791, timeout=35)) as client:
        key = (Path.home() / ".local/state/mesh/cockpit.key").read_text().strip()
        client.request(method, ROOT + path, payload, {"Content-Type": media, "Authorization": "Bearer " + key})
        response = client.getresponse()
        if response.status in (400, 413, 422):
            raise Rejected("Invalid notice or attachment.")
        if response.status == 409:
            raise Conflict("Cockpit HTTP 409")
        if not 200 <= response.status < 300:
            raise MeshError(f"Cockpit HTTP {response.status}")
        return json.load(response)["data"]


def identifier(*parts):
    return uuid.uuid5(uuid.NAMESPACE_URL, "mesh:" + ":".join(parts))


class Cockpit:
    def __init__(self, directory, agent):
        self.directory = directory
        self.store = store = directory.store
        agent = name(agent)
        # Keep the existing identity and its outstanding reply routes across the mailbox rename.
        if agent.lower() == "me":
            agent = "human"
        namespace = "me" if agent == "human" else agent
        ident = hashlib.sha256(f"{store.node()}:cockpit:{namespace}".encode()).hexdigest()[:32]
        if any(m["agent"] == agent and m["id"] != ident for m in store.roster()):
            raise MeshError("Cockpit mailbox name already in use.")
        self.member = directory.validate({"agent": agent, "id": ident, "from": "cockpit:" + agent,
                                          "role": "subscriber", "description": "Messages and replies in Cockpit",
                                          "workspace": "", "channels": {}}, directory.host)
        store.join(self.member, "cockpit/0:" + agent)
        directory.subscribers.add(ident)
        directory.network.refresh()
        self.ident = ident
        self.health = {}
        store.db.execute("""CREATE TABLE IF NOT EXISTS app_answers(
            id TEXT PRIMARY KEY, agent TEXT, content TEXT, retry REAL DEFAULT 0, created REAL)""")
        # Keep the original route beyond the one-day mailbox lifetime. No file or message copies.
        store.db.execute("""CREATE TABLE IF NOT EXISTS notice_routes(
            request TEXT PRIMARY KEY, agent TEXT, id TEXT, sender TEXT, source TEXT,
            channel TEXT, created REAL, answered INTEGER DEFAULT 0)""")

    @staticmethod
    def check(message, fields):
        details = fields.get("details", "")
        if len(message.encode("utf-16-le")) > 600:
            details = message + "\n\n" + details
        if len(details.encode("utf-16-le")) > 100000:
            raise MeshError("Shorten details or attach them as a file.")

    async def api(self, *args):
        return await asyncio.to_thread(request, *args)

    async def deliver(self, row):
        try:
            await self.submit(row)
        except Rejected:
            await self.directory.acknowledge(self.member, row, rejected=True)

    async def submit(self, row):
        fields = json.loads(row["content"] or "{}")
        fields.pop("reply_to", None)
        channel = fields.pop("reply_channel", None)
        sender, host = row["sender"].split("@")
        kind = fields.pop("type", "info")
        source = {"name": sender, "host": host, "type": kind, "emoji": fields.pop("emoji", "💬")}
        if "project" in fields:
            source["project"] = fields.pop("project")
        key = str(identifier(self.ident, row["source"], row["id"]))
        if kind not in SIGNALS:
            fields["mesh"] = {"from": row["sender"]}
            if channel:
                fields["mesh"]["replyChannel"] = channel
            body = row["message"]
            if len(body.encode("utf-16-le")) > 600:
                summary = body.encode("utf-16-le")[:596].decode("utf-16-le", "ignore")
                fields["details"] = (body + "\n\n" + fields.get("details", "")).rstrip()
                body = summary.rstrip() + "…"
            fields["body"] = body
            with self.store.db as db:
                db.execute("INSERT OR IGNORE INTO notice_routes VALUES(?,?,?,?,?,?,?,0)",
                           (key, self.ident, row["id"], row["sender"], row["source"], channel, time.time()))
        for item in fields.get("attachments", []):
            if item["kind"] == "file":
                data = self.store.attachment(self.ident, row["id"], item["name"])
                digest = item["sha256"]
                try:
                    receipt = await self.api("PUT", f"/files/{key}/{digest}", base64.b64decode(data, validate=True))
                except Conflict:
                    # An earlier POST may have succeeded before we lost its receipt.
                    break
                if receipt["sha256"] != digest:
                    raise MeshError("Cockpit did not confirm the upload.")
        result = await self.api("POST", "", {"requestId": key, "source": source, **fields})
        if result["requestId"] != key or not isinstance(result["duplicate"], bool):
            raise MeshError("No matching Cockpit receipt.")
        self.health["push"] = result["push"]
        await self.directory.acknowledge(self.member, row)

    async def answer(self, answer):
        # Resolve exclusively from our delivery record. A name can be reused after a pane exits.
        db = self.store.db
        route = db.execute("SELECT * FROM notice_routes WHERE request=? AND agent=?",
                           (answer["requestId"], self.ident)).fetchone()
        if not route or route["sender"] != answer["from"]:
            raise MeshError("No matching notice route.")
        if route["answered"]:
            return
        raw = answer["text"].replace("\r\n", "\n").replace("\r", "\n")
        message = message_text("".join(" " if c.isspace() and c not in "\n\t" else c for c in raw))
        directory = self.directory
        documents = []
        if route["sender"].startswith("project@"):
            result = await directory.boards.respond(self.member, route, message)
            if result["status"] == "failed":
                # A stale task cannot accept a decision. A transient board failure raises instead.
                self.health["board_rejections"] = self.health.get("board_rejections", 0) + 1
                logging.warning("Board declined reply to %s", route["id"])
        else:
            channel = route["channel"]
            original = directory.registered(route["source"])
            if channel:
                # The sender explicitly offered this destination and the app displayed it.
                directory.check_invitation(route["source"], channel)
                targets = directory.listed({"channel": channel}, missed=True)
                targets = [m for m in targets if m["id"] != self.ident]
            else:
                targets = [original] if original else []
            if not targets:
                raise MeshError("Reply destination unavailable.")
            for target in targets:
                doc = directory.envelope(self.member, target, message, reply_to=route["id"], channel=channel)
                doc["id"] = identifier(self.ident, answer["id"], target["id"]).hex
                documents.append(doc)
        with db:
            for doc in documents:
                self.store.enqueue(doc)
            db.execute("UPDATE notice_routes SET answered=1 WHERE request=?", (route["request"],))

    async def collect(self):
        # Commit before acknowledging the app. A departed recipient cannot stall later answers.
        rows = await self.api("GET", "/answers?wait=20")
        if rows:
            with self.store.db as db:
                db.executemany("INSERT OR IGNORE INTO app_answers(id,agent,content,created) VALUES(?,?,?,?)",
                               ((r["id"], self.ident, json.dumps(r), time.time()) for r in rows))
            await self.api("POST", "/answers/ack", {"ids": [r["id"] for r in rows]})

    async def forward(self):
        now = time.time()
        db = self.store.db
        rows = db.execute("""SELECT id,content FROM app_answers WHERE agent=? AND retry<=?
                             ORDER BY retry,created LIMIT 50""", (self.ident, now)).fetchall()
        for row in rows:
            try:
                await self.answer(json.loads(row["content"]))
            except (MeshError, KeyError, TypeError, ValueError, OSError):
                with db:
                    db.execute("UPDATE app_answers SET retry=? WHERE id=?", (now + 60, row["id"]))
            else:
                with db:
                    db.execute("DELETE FROM app_answers WHERE id=?", (row["id"],))
        self.health["pending_replies"] = db.execute(
            "SELECT count(*) FROM app_answers WHERE agent=?", (self.ident,)).fetchone()[0]

    async def run(self, answers=False):
        task = "answers" if answers else "delivery"
        retry = {}
        while True:
            try:
                if answers:
                    await self.collect()
                else:
                    await self.forward()
                    for row in self.store.unread(self.ident):
                        if retry.get(row["id"], 0) > time.monotonic():
                            continue
                        try:
                            await self.deliver(row)
                            retry.pop(row["id"], None)
                        except (OSError, http.client.HTTPException, MeshError, ValueError, KeyError, TypeError) as error:
                            retry[row["id"]] = time.monotonic() + 60
                            logging.warning("Cockpit delivery deferred: %s", type(error).__name__)
                            if isinstance(error, (OSError, http.client.HTTPException)):
                                break
                    await asyncio.sleep(1)
                self.health[task] = f"{len(retry)} deferred" if retry else "ready"
            except (OSError, http.client.HTTPException, MeshError, ValueError, KeyError, TypeError) as error:
                self.health[task] = type(error).__name__
                await asyncio.sleep(5)
