"""The local roster and mailboxes. Only the daemon opens this database."""
import hashlib
import json
import sqlite3
import time

from . import MeshError, new_id

RETRY_FOR = 600
KEEP_FOR = 86400
# One message every 30 seconds from one agent to another, with room for a short burst.
PACE = 30
BURST = 5
# How far a message got. It never goes back, although reports can arrive out of order.
STEPS = "pending received read failed acknowledged"


class Store:
    def __init__(self, path):
        self.db = sqlite3.connect(path)
        self.db.row_factory = sqlite3.Row
        self.cursor = 0
        self.db.executescript("""
            PRAGMA foreign_keys=ON;
            -- An earlier version reads ttl and waiting after a rollback.
            CREATE TABLE IF NOT EXISTS agents(
                id TEXT PRIMARY KEY, agent TEXT UNIQUE, public TEXT, owner TEXT, ttl INTEGER, waiting REAL);
            CREATE TABLE IF NOT EXISTS inbox(
                agent TEXT REFERENCES agents(id) ON DELETE CASCADE,
                id TEXT, kind TEXT, sender TEXT, source TEXT, message TEXT, created REAL,
                delivery TEXT, ack INTEGER DEFAULT 0, channel TEXT, noticed REAL, PRIMARY KEY(agent,id));
            CREATE TABLE IF NOT EXISTS outbox(
                id TEXT PRIMARY KEY, agent TEXT REFERENCES agents(id) ON DELETE CASCADE,
                document TEXT, created REAL, status TEXT, error TEXT DEFAULT '');
            CREATE TABLE IF NOT EXISTS channels(id TEXT PRIMARY KEY, idle REAL);
            CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
            -- Who wrote to whom, for the Mesh pane. It outlives the mailboxes and never holds what was written.
            CREATE TABLE IF NOT EXISTS traffic(
                id TEXT PRIMARY KEY, sender TEXT, recipient TEXT, channel TEXT, digest TEXT, created REAL, status TEXT);
            CREATE INDEX IF NOT EXISTS inbox_id ON inbox(id);
        """)
        columns = [row["name"] for row in self.db.execute("PRAGMA table_info(inbox)")]
        for column in ("channel TEXT", "noticed REAL"):
            if column.split()[0] not in columns:
                self.db.execute(f"ALTER TABLE inbox ADD COLUMN {column}")
        with self.db:
            for key in ("node", "salt"):
                self.db.execute("INSERT OR IGNORE INTO meta VALUES(?,?)", (key, new_id()))
        self.salt = self.db.execute("SELECT value FROM meta WHERE key='salt'").fetchone()[0].encode()

    def node(self):
        """Tells two computers with the same name apart."""
        return self.db.execute("SELECT value FROM meta WHERE key='node'").fetchone()[0]

    def roster(self):
        return [json.loads(row[0]) for row in self.db.execute("SELECT public FROM agents ORDER BY agent")]

    def registration(self, ident):
        return self.db.execute("SELECT * FROM agents WHERE id=?", (ident,)).fetchone()

    def join(self, member, owner):
        with self.db:
            self.db.execute("""INSERT INTO agents(id,agent,public,owner,ttl) VALUES(?,?,?,?,1800)
                               ON CONFLICT(id) DO UPDATE SET agent=excluded.agent,public=excluded.public""",
                            (member["id"], member["agent"], json.dumps(member), owner))

    def remove(self, ident):
        with self.db:
            self.db.execute("DELETE FROM agents WHERE id=?", (ident,))

    def prune(self):
        now = time.time()
        with self.db:
            # What an agent has not read yet stays for as long as it runs, and so does the receipt.
            self.db.execute("DELETE FROM inbox WHERE created<? AND (kind!='message' OR ack!=0)", (now - KEEP_FOR,))
            self.db.execute("DELETE FROM outbox WHERE created<? AND status!='received'", (now - KEEP_FOR,))
            self.db.execute("""UPDATE outbox SET status='failed',error='No receipt before retry deadline'
                               WHERE status='pending' AND created<?""", (now - RETRY_FOR,))
            self.db.execute("UPDATE traffic SET status='failed' WHERE status='pending' AND created<?", (now - RETRY_FOR,))
            self.db.execute("DELETE FROM traffic WHERE created<?", (now - KEEP_FOR,))

    def track(self, ident, sender, recipient, channel, message, status):
        """Call this in a transaction, as with tracked. Both ends of a local message report it."""
        # Tells the posts of one channel apart. The salt never leaves this computer, so nobody can guess the text from it.
        digest = hashlib.blake2b(message.encode(), key=self.salt, digest_size=8).hexdigest() if channel else ""
        self.db.execute("INSERT OR IGNORE INTO traffic VALUES(?,?,?,?,?,?,?)",
                        (ident, sender, recipient, channel, digest, time.time(), status))

    def tracked(self, ident, status):
        self.db.execute("UPDATE traffic SET status=? WHERE id=? AND instr(?,status)<instr(?,?)",
                        (status, ident, STEPS, STEPS, status))

    def relayed(self, ident, sender, recipient, channel, message):
        with self.db:
            self.track(ident, sender, recipient, channel, message, "received")

    def relayed_ack(self, ident, sender, recipient):
        with self.db:
            if self.db.execute("SELECT 1 FROM traffic WHERE id=? AND sender=? AND recipient=?",
                               (ident, sender, recipient)).fetchone():
                self.tracked(ident, "acknowledged")

    def traffic(self):
        """Every message of the last day that passed here, newest first."""
        return self.db.execute("SELECT * FROM traffic ORDER BY created DESC, rowid DESC").fetchall()

    def body(self, ident):
        """The text of a message while a mailbox has it."""
        row = self.db.execute("""SELECT json_extract(document,'$.message') FROM outbox WHERE id=?
                                 UNION SELECT message FROM inbox WHERE id=?""", (ident, ident)).fetchone()
        return row[0] if row else None

    def reason(self, ident):
        """Why a message waits or failed."""
        row = self.db.execute("SELECT error FROM outbox WHERE id=?", (ident,)).fetchone()
        return row[0] if row else ""

    def accept(self, member, sender, message, kind="message", ident=None, channel=None):
        """Commit before replying. Returns whether this is new, because a replay is not told twice."""
        aid, ident = member["id"], ident or new_id()
        # An earlier version, after a rollback, types a line for everything that is pending.
        delivery = "pending" if kind == "message" else "inbox"
        with self.db:
            inserted = self.db.execute("""
                INSERT OR IGNORE INTO inbox(agent,id,kind,sender,source,message,created,delivery,channel)
                VALUES(?,?,?,?,?,?,?,?,?)""", (aid, ident, kind, sender["address"], sender["id"], message,
                                               time.time(), delivery, channel)).rowcount
            if not inserted:
                old = self.incoming(aid, ident)
                if old["source"] != sender["id"] or old["message"] != message or old["kind"] != kind:
                    raise MeshError("This message ID is already in use.")
            elif kind == "message":
                self.track(ident, sender["address"], member["address"], channel, message, "received")
                self.tracked(ident, "received")
        return bool(inserted)

    def incoming(self, aid, ident):
        row = self.db.execute("SELECT * FROM inbox WHERE agent=? AND id=?", (aid, ident)).fetchone()
        if not row:
            raise MeshError("No such message in this agent’s inbox.")
        return row

    def inbox(self, aid, limit):
        """The latest mail, also what was acknowledged and who came and went."""
        return self.db.execute("SELECT * FROM inbox WHERE agent=? ORDER BY rowid DESC LIMIT ?", (aid, limit)).fetchall()[::-1]

    def unread(self, aid, limit=-1):
        """Mail without an acknowledgement, oldest first."""
        return self.db.execute("""SELECT * FROM inbox WHERE agent=? AND kind='message' AND ack=0
                                  ORDER BY rowid LIMIT ?""", (aid, limit)).fetchall()

    def read(self, rows):
        """The agent asked for these and got them."""
        with self.db:
            self.db.executemany("UPDATE inbox SET delivery='read' WHERE agent=? AND id=?",
                                [(row["agent"], row["id"]) for row in rows])
            for row in rows:
                self.tracked(row["id"], "read")

    def overdue(self, after, again):
        """The agents with mail that is this many seconds old and unacknowledged, and when they were told about it
        already, that many seconds after."""
        now = time.time()
        return [row[0] for row in self.db.execute("""SELECT DISTINCT agent FROM inbox WHERE kind='message' AND ack=0
                                                     AND created<=? AND (noticed IS NULL OR noticed<=?)""",
                                                  (now - after, now - again))]

    def rang(self, aid):
        """One ring is for everything that waits."""
        with self.db:
            self.db.execute("UPDATE inbox SET noticed=? WHERE agent=? AND kind='message' AND ack=0", (time.time(), aid))

    def pace(self, aid, target):
        """Seconds until this agent may send to that one again."""
        now = time.time()
        rows = self.db.execute("""SELECT created FROM outbox WHERE agent=? AND status!='failed' AND created>?
                                  AND json_extract(document,'$.target')=? ORDER BY created DESC LIMIT ?""",
                               (aid, now - PACE * BURST, target, BURST)).fetchall()
        return max(1, round(rows[-1][0] + PACE * BURST - now)) if len(rows) == BURST else 0

    def used(self, channel):
        with self.db:
            self.db.execute("""INSERT INTO channels VALUES(?,0) ON CONFLICT(id) DO UPDATE SET idle=0""", (channel,))

    def idle(self, channels, elapsed, limit):
        """Age the channels in use here, and return those that nobody used for too long."""
        with self.db:
            for channel in channels:
                self.db.execute("INSERT OR IGNORE INTO channels VALUES(?,0)", (channel,))
            self.db.execute("UPDATE channels SET idle=idle+?", (elapsed,))
            ended = {row[0] for row in self.db.execute("SELECT id FROM channels WHERE idle>=?", (limit,))}
            for (channel,) in self.db.execute("SELECT id FROM channels").fetchall():
                if channel in ended or channel not in channels:
                    self.db.execute("DELETE FROM channels WHERE id=?", (channel,))
        return ended & set(channels)

    def queue(self, document):
        with self.db:
            self.db.execute("INSERT INTO outbox(id,agent,document,created,status) VALUES(?,?,?,?,'pending')",
                            (document["id"], document["source"], json.dumps(document), time.time()))
            self.track(document["id"], document["from"], document["to"], document.get("channel"),
                       document["message"], "pending")

    def sent(self, aid, ident):
        row = self.db.execute("SELECT * FROM outbox WHERE agent=? AND id=?", (aid, ident)).fetchone()
        if not row:
            raise MeshError("No such message sent by this agent.")
        return row

    def receipt(self, aid, ident):
        row = self.sent(aid, ident)
        return {"id": ident, "to": json.loads(row["document"])["to"], "status": row["status"],
                **({"error": row["error"]} if row["error"] else {})}

    def result(self, ident, status, error=""):
        with self.db:
            self.db.execute("UPDATE outbox SET status=?,error=? WHERE id=? AND status='pending'",
                            (status, error, ident))
            self.tracked(ident, status)

    def postpone(self, target, error):
        """Every message waiting for this agent has the same reason to wait."""
        with self.db:
            self.db.execute("""UPDATE outbox SET error=?
                               WHERE status='pending' AND json_extract(document,'$.target')=?""", (error, target))

    def acknowledge(self, row):
        if row["kind"] != "message":
            raise MeshError("Presence notices need no acknowledgement.")
        with self.db:
            self.db.execute("UPDATE inbox SET ack=1 WHERE agent=? AND id=? AND ack=0", (row["agent"], row["id"]))
            self.tracked(row["id"], "acknowledged")

    def confirmed(self, row, state=2):
        with self.db:
            self.db.execute("UPDATE inbox SET ack=? WHERE agent=? AND id=?", (state, row["agent"], row["id"]))

    def receive_ack(self, aid, ident, source):
        row = self.sent(aid, ident)
        if json.loads(row["document"])["target"] != source:
            raise MeshError("Receipt for a different agent.")
        with self.db:
            self.db.execute("UPDATE outbox SET status='acknowledged',error='' WHERE id=?", (ident,))
            self.tracked(ident, "acknowledged")

    def pending_count(self):
        return self.db.execute("SELECT count(*) FROM outbox WHERE status='pending'").fetchone()[0]

    def pending_targets(self):
        return [row[0] for row in self.db.execute("""SELECT DISTINCT json_extract(document,'$.target') FROM outbox
                                                     WHERE status='pending'""")]

    def next_pending(self, target):
        return self.db.execute("""SELECT * FROM outbox WHERE status='pending' AND json_extract(document,'$.target')=?
                                  ORDER BY rowid LIMIT 1""", (target,)).fetchone()

    def acknowledgements(self):
        # A prolonged outage on one route must not starve other routes.
        query = "SELECT rowid AS seq,* FROM inbox WHERE ack=1 AND rowid>? ORDER BY rowid LIMIT 100"
        rows = self.db.execute(query, (self.cursor,)).fetchall()
        if not rows and self.cursor:
            rows = self.db.execute(query, (0,)).fetchall()
        self.cursor = rows[-1]["seq"] if len(rows) == 100 else 0
        return rows
