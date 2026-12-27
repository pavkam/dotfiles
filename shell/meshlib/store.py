"""The local roster and mailboxes. Only the daemon opens this database."""
import json
import sqlite3
import time

from . import MeshError, new_id

RETRY_FOR = 600
KEEP_FOR = 86400


def header(sender, channel=None):
    """Who a pane notice is from, and its channel. Saved with the message, so it outlives the sender."""
    return f"[{sender['address']} {sender['role']}]" + (f" #{channel}" if channel else "")


class Store:
    def __init__(self, path):
        self.db = sqlite3.connect(path)
        self.db.row_factory = sqlite3.Row
        self.cursor = 0
        self.db.executescript("""
            PRAGMA foreign_keys=ON;
            CREATE TABLE IF NOT EXISTS agents(
                id TEXT PRIMARY KEY, agent TEXT UNIQUE, public TEXT, owner TEXT, ttl INTEGER, waiting REAL);
            CREATE TABLE IF NOT EXISTS inbox(
                agent TEXT REFERENCES agents(id) ON DELETE CASCADE,
                id TEXT, kind TEXT, sender TEXT, source TEXT, message TEXT, created REAL,
                delivery TEXT, ack INTEGER DEFAULT 0, header TEXT, channel TEXT, PRIMARY KEY(agent,id));
            CREATE TABLE IF NOT EXISTS outbox(
                id TEXT PRIMARY KEY, agent TEXT REFERENCES agents(id) ON DELETE CASCADE,
                document TEXT, created REAL, status TEXT, error TEXT DEFAULT '');
            UPDATE inbox SET delivery='unconfirmed' WHERE delivery='submitting';
        """)
        columns = [row["name"] for row in self.db.execute("PRAGMA table_info(inbox)")]
        for column in ("header", "channel"):
            if column not in columns:
                self.db.execute(f"ALTER TABLE inbox ADD COLUMN {column} TEXT")

    def roster(self):
        return [json.loads(row[0]) for row in self.db.execute("SELECT public FROM agents ORDER BY agent")]

    def registration(self, ident):
        return self.db.execute("SELECT * FROM agents WHERE id=?", (ident,)).fetchone()

    def join(self, member, owner, ttl):
        with self.db:
            self.db.execute("""INSERT INTO agents(id,agent,public,owner,ttl) VALUES(?,?,?,?,?)
                               ON CONFLICT(id) DO UPDATE SET
                                   agent=excluded.agent,public=excluded.public,ttl=excluded.ttl""",
                            (member["id"], member["agent"], json.dumps(member), owner, ttl))

    def remove(self, ident):
        with self.db:
            self.db.execute("DELETE FROM agents WHERE id=?", (ident,))

    def expire(self):
        with self.db:
            return self.db.execute("DELETE FROM agents WHERE waiting + ttl <= ?", (time.time(),)).rowcount

    def prune(self):
        now = time.time()
        with self.db:
            self.db.execute("DELETE FROM inbox WHERE created<?", (now - KEEP_FOR,))
            self.db.execute("DELETE FROM outbox WHERE created<?", (now - KEEP_FOR,))
            self.db.execute("""UPDATE outbox SET status='failed',error='No receipt before retry deadline'
                               WHERE status='pending' AND created<?""", (now - RETRY_FOR,))

    def accept(self, member, sender, message, kind="message", ident=None, channel=None):
        """Commit before replying. Replays neither notify twice nor reset the TTL."""
        aid = member["id"]
        delivery = "inbox" if member["from"] == "inbox" else "pending"
        now = time.time()
        with self.db:
            inserted = self.db.execute("""
                INSERT OR IGNORE INTO inbox(agent,id,kind,sender,source,message,created,delivery,header,channel)
                VALUES(?,?,?,?,?,?,?,?,?,?)""",
                (aid, ident or new_id(), kind, sender["address"], sender["id"], message, now, delivery,
                 header(sender, channel), channel)).rowcount
            # Only a direct message expects an answer. A quiet agent keeps its channels.
            if inserted and kind == "message" and channel is None:
                self.db.execute("UPDATE agents SET waiting=coalesce(waiting,?) WHERE id=?", (now, aid))
            if not inserted:
                old = self.incoming(aid, ident)
                if old["source"] != sender["id"] or old["message"] != message or old["kind"] != kind:
                    raise MeshError("This message ID is already in use.")

    def incoming(self, aid, ident):
        row = self.db.execute("SELECT * FROM inbox WHERE agent=? AND id=?", (aid, ident)).fetchone()
        if not row:
            raise MeshError("No such message in this agent’s inbox.")
        return row

    def inbox(self, aid, limit, unread=False):
        rows = self.db.execute("""SELECT id,kind,sender AS 'from',channel,message,created,delivery,ack FROM inbox
                                  WHERE agent=? AND (?=0 OR (kind='message' AND ack=0))
                                  ORDER BY rowid DESC LIMIT ?""", (aid, unread, limit)).fetchall()
        return [dict(row, ack=bool(row["ack"])) for row in reversed(rows)]

    def unread(self, aid):
        return self.db.execute("""SELECT * FROM inbox WHERE agent=? AND kind='message' AND ack=0
                                  ORDER BY rowid""", (aid,)).fetchall()

    def begin_delivery(self, row):
        with self.db:
            return self.db.execute("""UPDATE inbox SET delivery='submitting'
                                      WHERE agent=? AND id=? AND ack=0 AND delivery IN ('pending','held')""",
                                   (row["agent"], row["id"])).rowcount

    def set_delivery(self, row, state):
        with self.db:
            self.db.execute("""UPDATE inbox SET delivery=CASE WHEN ack!=0 AND ?='held' THEN 'inbox' ELSE ? END
                               WHERE agent=? AND id=?""", (state, state, row["agent"], row["id"]))

    def queue(self, document):
        with self.db:
            self.db.execute("INSERT INTO outbox(id,agent,document,created,status) VALUES(?,?,?,?,'pending')",
                            (document["id"], document["source"], json.dumps(document), time.time()))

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

    def postpone(self, target, error):
        """Every message waiting for this agent has the same reason to wait."""
        with self.db:
            self.db.execute("""UPDATE outbox SET error=?
                               WHERE status='pending' AND json_extract(document,'$.target')=?""", (error, target))

    def participate(self, aid):
        with self.db:
            self.db.execute("UPDATE agents SET waiting=NULL WHERE id=?", (aid,))

    def acknowledge(self, row):
        if row["kind"] != "message":
            raise MeshError("Presence notices need no acknowledgement.")
        with self.db:
            if not row["ack"]:
                self.db.execute("""UPDATE inbox SET ack=1,
                                   delivery=CASE WHEN delivery IN ('pending','held') THEN 'inbox' ELSE delivery END
                                   WHERE agent=? AND id=? AND ack=0""", (row["agent"], row["id"]))
                self.db.execute("UPDATE agents SET waiting=NULL WHERE id=?", (row["agent"],))

    def confirmed(self, row, state=2):
        with self.db:
            self.db.execute("UPDATE inbox SET ack=? WHERE agent=? AND id=?", (state, row["agent"], row["id"]))

    def receive_ack(self, aid, ident, source):
        row = self.sent(aid, ident)
        if json.loads(row["document"])["target"] != source:
            raise MeshError("Receipt for a different agent.")
        with self.db:
            self.db.execute("UPDATE outbox SET status='acknowledged',error='' WHERE id=?", (ident,))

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

    def notices(self):
        return self.db.execute("""SELECT * FROM inbox WHERE ack=0 AND delivery IN ('pending','held')
                                  ORDER BY rowid""").fetchall()
