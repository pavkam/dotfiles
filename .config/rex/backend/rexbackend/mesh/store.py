"""The local roster and mailboxes. Only the daemon opens this database."""
import json
import sqlite3
import time

from . import MeshError, new_id

RETRY_FOR = 600
KEEP_FOR = 86400
# How long the caller keeps what it knows about a call: the reply, and the proof that it sent the call.
CALL_FOR = 7 * 86400
# One message every 30 seconds from one agent to another, with room for a short burst.
PACE = 30
BURST = 5
# How far a message got. It never goes back, although reports can arrive out of order.
REJECTION = "The recipient rejected this message. Check the content and attachments."
STEPS = "pending received read failed acknowledged"
# The start of a message that a list shows.
EXCERPT = 300
LATE = "No receipt before retry deadline"
# How long a fleet event ID is remembered, also when nobody was there to get the event.
FLEET_FOR = 7 * 86400
# OpenClaw notices can start a model turn. Back off until acknowledgement and across restarts.
WAKE_DELAYS = (300, 1800, 7200, 21600)


class Store:
    def __init__(self, path):
        self.db = sqlite3.connect(path)
        self.db.row_factory = sqlite3.Row
        self.cursor = 0
        self.db.executescript("""
            PRAGMA foreign_keys=ON;
            CREATE TABLE IF NOT EXISTS agents(id TEXT PRIMARY KEY, agent TEXT UNIQUE, public TEXT, owner TEXT);
            CREATE TABLE IF NOT EXISTS inbox(
                agent TEXT REFERENCES agents(id) ON DELETE CASCADE,
                id TEXT, kind TEXT, sender TEXT, source TEXT, message TEXT, created REAL,
                delivery TEXT, ack INTEGER DEFAULT 0, channel TEXT, noticed REAL, content TEXT, PRIMARY KEY(agent,id));
            CREATE TABLE IF NOT EXISTS attachments(
                agent TEXT, id TEXT, name TEXT, data TEXT, PRIMARY KEY(agent,id,name),
                FOREIGN KEY(agent,id) REFERENCES inbox(agent,id) ON DELETE CASCADE);
            CREATE TABLE IF NOT EXISTS outbox(
                id TEXT PRIMARY KEY, agent TEXT REFERENCES agents(id) ON DELETE CASCADE,
                document TEXT, created REAL, status TEXT, error TEXT DEFAULT '');
            CREATE TABLE IF NOT EXISTS channels(id TEXT PRIMARY KEY, idle REAL);
            CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
            -- The last day of messages, for the Mesh pane. It outlives the mailboxes. changed counts up over all rows.
            CREATE TABLE IF NOT EXISTS messages(
                id TEXT PRIMARY KEY, sender TEXT, recipient TEXT, channel TEXT, message TEXT, created REAL, status TEXT,
                error TEXT DEFAULT '', changed INTEGER, acked REAL);
            CREATE INDEX IF NOT EXISTS messages_changed ON messages(changed);
            -- Every call of an interface method that reached this computer: the audit record and, for the calls that
            -- were allowed, the receipt that a repeat with the same ID gets. Written before the process starts.
            CREATE TABLE IF NOT EXISTS calls(
                seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT, caller TEXT, interface TEXT, method TEXT, params TEXT,
                digest TEXT, verdict TEXT, created REAL, job TEXT, status TEXT, code INTEGER, seconds REAL, answer TEXT);
            CREATE UNIQUE INDEX IF NOT EXISTS calls_receipt ON calls(caller,id) WHERE verdict='allowed';
            CREATE INDEX IF NOT EXISTS calls_created ON calls(created);
            -- The interface calls that this computer sent for its callers, and the replies as they come. It is also
            -- what this computer confirms when a destination asks whether a call is genuine. Kept seven days.
            CREATE TABLE IF NOT EXISTS asked(
                who TEXT, id TEXT, member TEXT, host TEXT, action TEXT, target TEXT, interface TEXT, method TEXT,
                digest TEXT, finger TEXT, key TEXT DEFAULT '', created REAL, state TEXT, reply TEXT, replied REAL,
                PRIMARY KEY(who, id));
            CREATE UNIQUE INDEX IF NOT EXISTS asked_key ON asked(who, key) WHERE key!='';
            CREATE INDEX IF NOT EXISTS asked_created ON asked(created);
            CREATE TABLE IF NOT EXISTS jobs(
                id TEXT PRIMARY KEY, seq INTEGER, cid TEXT, caller TEXT, who TEXT, interface TEXT, method TEXT, status TEXT,
                created REAL, ended REAL, code INTEGER, pid INTEGER, argv TEXT, dropped INTEGER DEFAULT 0,
                detached INTEGER DEFAULT 0, notify INTEGER DEFAULT 1);
        """)
        with self.db:
            for key, value in (("node", new_id()), ("changes", "0")):
                self.db.execute("INSERT OR IGNORE INTO meta VALUES(?,?)", (key, value))

    def node(self):
        """Tells two computers with the same name apart."""
        return self.db.execute("SELECT value FROM meta WHERE key='node'").fetchone()[0]

    def roster(self):
        return [json.loads(row[0]) for row in self.db.execute("SELECT public FROM agents ORDER BY agent")]

    def registration(self, ident):
        return self.db.execute("SELECT * FROM agents WHERE id=?", (ident,)).fetchone()

    def join(self, member, owner):
        with self.db:
            self.db.execute("""INSERT INTO agents(id,agent,public,owner) VALUES(?,?,?,?)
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
            self.db.execute("""DELETE FROM inbox WHERE created<? AND agent IN
                               (SELECT id FROM agents WHERE owner LIKE 'openclaw/%')""", (now - FLEET_FOR,))
            # A fleet event stays longer, so that a late retry does not tell anyone twice.
            self.db.execute("""DELETE FROM outbox WHERE created<? AND status!='received'
                               AND json_extract(document,'$.event') IS NULL""", (now - KEEP_FOR,))
            self.db.execute("DELETE FROM meta WHERE key LIKE 'fleet:%' AND json_extract(value,'$.at')<?", (now - FLEET_FOR,))
            self.db.execute("DELETE FROM meta WHERE key LIKE 'launch:%' AND json_extract(value,'$.at')<?", (now - FLEET_FOR,))
            self.db.execute("""UPDATE meta SET value=json_remove(value,'$.brief')
                               WHERE key LIKE 'launch:%' AND json_extract(value,'$.at')<?
                               AND json_extract(value,'$.brief') IS NOT NULL""", (now - KEEP_FOR,))
            self.db.execute("""DELETE FROM outbox WHERE created<? AND json_extract(document,'$.event') IS NOT NULL""",
                            (now - FLEET_FOR,))
            self.db.execute("UPDATE outbox SET status='failed',error=?,"
                            "document=json_remove(document,'$.content') WHERE status='pending' AND created<?",
                            (LATE, now - RETRY_FOR))
            for (ident,) in self.db.execute("SELECT id FROM messages WHERE status='pending' AND created<?",
                                            (now - RETRY_FOR,)).fetchall():
                self.tracked(ident, "failed", LATE)
            self.db.execute("DELETE FROM messages WHERE created<?", (now - KEEP_FOR,))
            self.db.execute("DELETE FROM asked WHERE created<?", (now - CALL_FOR,))

    def save_launch(self, ident, record):
        with self.db:
            self.db.execute("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)", ("launch:" + ident, json.dumps(record)))

    def launch_record(self, ident):
        row = self.db.execute("SELECT value FROM meta WHERE key=?", ("launch:" + ident,)).fetchone()
        return json.loads(row[0]) if row else None

    def launches(self):
        return [json.loads(row[0]) for row in self.db.execute("SELECT value FROM meta WHERE key LIKE 'launch:%'")]

    def change(self):
        """The next number for a changed row, in a transaction. Two rows never share one, so a page can end anywhere."""
        self.db.execute("UPDATE meta SET value=value+1 WHERE key='changes'")
        return int(self.db.execute("SELECT value FROM meta WHERE key='changes'").fetchone()[0])

    def track(self, ident, sender, recipient, channel, message, status):
        """Call this in a transaction, as with tracked. Both ends of a local message report it."""
        self.db.execute("""INSERT OR IGNORE INTO messages(id,sender,recipient,channel,message,created,status,changed)
                           VALUES(?,?,?,?,?,?,?,?)""",
                        (ident, sender, recipient, channel, message, time.time(), status, self.change()))

    def tracked(self, ident, status, error=""):
        self.db.execute("UPDATE messages SET status=?,error=?,changed=?,acked=? WHERE id=? AND instr(?,status)<instr(?,?)",
                        (status, error, self.change(), time.time() if status == "acknowledged" else None, ident,
                         STEPS, STEPS, status))

    def traffic(self, after=0, limit=-1):
        """The messages of the last day here that changed after this number, with the start of their text."""
        return [dict(row) for row in self.db.execute("""
            SELECT id,sender,recipient,channel,substr(message,1,?) AS message,length(message) AS size,created,status,error,changed,
                   acked
            FROM messages WHERE changed>? ORDER BY changed LIMIT ?""", (EXCERPT, after, limit))]

    def body(self, ident):
        row = self.db.execute("SELECT message FROM messages WHERE id=?", (ident,)).fetchone()
        return row[0] if row else None

    def accept(self, member, sender, message, kind="message", ident=None, channel=None, content=None):
        """Commit before replying. Returns whether this is new, because a replay is not told twice."""
        aid, ident = member["id"], ident or new_id()
        files = {}
        if content and content.get("attachments"):
            content = {**content, "attachments": [dict(item) for item in content["attachments"]]}
            for item in content["attachments"]:
                if item["kind"] == "file":
                    files[item["name"]] = item.pop("data")
        metadata = json.dumps(content, sort_keys=True) if content else None
        delivery = "pending" if kind == "message" else "inbox"
        with self.db:
            inserted = self.db.execute("""
                INSERT OR IGNORE INTO inbox(agent,id,kind,sender,source,message,created,delivery,channel,content)
                VALUES(?,?,?,?,?,?,?,?,?,?)""", (aid, ident, kind, sender["address"], sender["id"], message,
                                               time.time(), delivery, channel, metadata)).rowcount
            if not inserted:
                old = self.incoming(aid, ident)
                if old["content"] != metadata or old["channel"] != channel:
                    raise MeshError("This message ID is already in use.")
                if old["source"] != sender["id"] or old["message"] != message or old["kind"] != kind:
                    raise MeshError("This message ID is already in use.")
            elif kind == "message":
                self.db.executemany("INSERT INTO attachments VALUES(?,?,?,?)",
                                    ((aid, ident, name, data) for name, data in files.items()))
                self.track(ident, sender["address"], member["address"], channel, message, "received")
                self.tracked(ident, "received")
        return bool(inserted)

    def attachment(self, aid, ident, name):
        row = self.db.execute("SELECT data FROM attachments WHERE agent=? AND id=? AND name=?",
                              (aid, ident, name)).fetchone()
        if not row:
            raise MeshError("No such attachment in this agent’s inbox.")
        return row[0]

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

    def wakes_due(self):
        """A new message rings promptly. The last wake sets the deadline for older unacknowledged mail."""
        due = {}
        for aid, seen, raw in self.db.execute("""
                SELECT i.agent, MIN(COALESCE(i.noticed,0)), m.value FROM inbox i
                JOIN agents a ON a.id=i.agent LEFT JOIN meta m ON m.key='wake:'||i.agent
                WHERE i.kind='message' AND i.ack=0 AND a.owner LIKE 'openclaw/%' GROUP BY i.agent"""):
            last = json.loads(raw) if raw else {}
            if not seen or time.time() >= last.get("next", 0):
                due[aid] = (last.get("turn"), last.get("step", 0) if seen else 0)
        return due

    def waking(self, aid, turn, step):
        now = time.time()
        wake = {"next": now + WAKE_DELAYS[step], "step": min(step + 1, len(WAKE_DELAYS) - 1), "turn": turn}
        with self.db:
            self.db.execute("UPDATE inbox SET noticed=? WHERE agent=? AND kind='message' AND ack=0", (now, aid))
            self.db.execute("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)", ("wake:" + aid, json.dumps(wake)))

    def overdue(self, after, again):
        """The agents with mail that is this many seconds old and unacknowledged, and when they were told about it
        already, that many seconds after."""
        now = time.time()
        return [row[0] for row in self.db.execute("""SELECT DISTINCT agent FROM inbox WHERE kind='message' AND ack=0
                                                     AND agent NOT IN (SELECT id FROM agents WHERE owner LIKE 'openclaw/%')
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

    def queue_once(self, document):
        """Queue a message for a recipient, unless an event with this ID is queued for it already. Returns whether
        it queued."""
        with self.db:
            return self.enqueue(document)

    def enqueue(self, document):
        """Use inside a transaction, including one that records the entire fan-out of an answer."""
        inserted = self.db.execute("INSERT OR IGNORE INTO outbox(id,agent,document,created,status) VALUES(?,?,?,?,'pending')",
                                   (document["id"], document["source"], json.dumps(document), time.time())).rowcount
        if inserted:
            self.track(document["id"], document["from"], document["to"], document.get("channel"),
                       document["message"], "pending")
        return bool(inserted)

    def fleet_known(self, event, digest):
        """Remember what a fleet event ID stands for. False when it stood for something else. This does not depend
        on anybody having received the event, so a retry later, or with nobody to tell, is checked as well."""
        with self.db:
            self.db.execute("INSERT OR IGNORE INTO meta VALUES(?,?)",
                            ("fleet:" + event, json.dumps({"digest": digest, "at": time.time()})))
            row = self.db.execute("SELECT value FROM meta WHERE key=?", ("fleet:" + event,)).fetchone()
        return json.loads(row[0])["digest"] == digest

    def fleet(self, event):
        """How many recipients an event has in each state."""
        counts = {}
        for row in self.db.execute("SELECT status FROM outbox WHERE json_extract(document,'$.event')=?", (event,)):
            counts[row[0]] = counts.get(row[0], 0) + 1
        return counts

    def sent(self, aid, ident):
        row = self.db.execute("SELECT * FROM outbox WHERE agent=? AND id=?", (aid, ident)).fetchone()
        if not row:
            raise MeshError("No such message sent by this agent.")
        return row

    def receipt(self, aid, ident):
        row = self.sent(aid, ident)
        return {"id": ident, "to": json.loads(row["document"])["to"], "status": row["status"],
                **({"error": row["error"]} if row["error"] else {})}

    def sent_state(self, ident):
        """How a message of the outbox stands: its status and the reason when it failed. None when there is none."""
        row = self.db.execute("SELECT status,error FROM outbox WHERE id=?", (ident,)).fetchone()
        return (row["status"], row["error"]) if row else None

    def result(self, ident, status, error=""):
        with self.db:
            self.db.execute("UPDATE outbox SET status=?,error=?,"
                            "document=json_remove(document,'$.content') WHERE id=? AND status='pending'",
                            (status, error, ident))
            self.tracked(ident, status, error)

    def postpone(self, target, error):
        """Every message waiting for this agent has the same reason to wait."""
        with self.db:
            self.db.execute("""UPDATE outbox SET error=?
                               WHERE status='pending' AND json_extract(document,'$.target')=?""", (error, target))
            for (ident,) in self.db.execute("""SELECT m.id FROM messages m JOIN outbox o ON o.id=m.id
                                               WHERE m.status='pending' AND m.error!=?
                                               AND json_extract(o.document,'$.target')=?""", (error, target)).fetchall():
                self.db.execute("UPDATE messages SET error=?,changed=? WHERE id=?", (error, self.change(), ident))

    def acknowledge(self, row, rejected=False):
        if row["kind"] != "message":
            raise MeshError("Presence notices need no acknowledgement.")
        with self.db:
            self.db.execute("UPDATE inbox SET ack=1,delivery=? WHERE agent=? AND id=? AND ack=0",
                            ("failed" if rejected else row["delivery"], row["agent"], row["id"]))
            self.tracked(row["id"], "failed" if rejected else "acknowledged", REJECTION if rejected else "")

    def confirmed(self, row, state=2):
        with self.db:
            self.db.execute("UPDATE inbox SET ack=? WHERE agent=? AND id=?", (state, row["agent"], row["id"]))

    def receive_ack(self, aid, ident, source, rejected=False):
        row = self.sent(aid, ident)
        if json.loads(row["document"])["target"] != source:
            raise MeshError("Receipt for a different agent.")
        if row["status"] == "acknowledged" or row["error"] == REJECTION:
            return
        status, error = ("failed", REJECTION) if rejected else ("acknowledged", "")
        with self.db:
            self.db.execute("UPDATE outbox SET status=?,error=?,document=json_remove(document,'$.content') "
                            "WHERE id=?", (status, error, ident))
            if rejected:
                self.db.execute("UPDATE messages SET error=?,changed=? WHERE id=? AND status='failed'",
                                (error, self.change(), ident))
            self.tracked(ident, status, error)

    def call_add(self, caller, ident, digest, interface, method, params, verdict, job=None, status=None):
        """Record a call, before anything runs. The audit row of an allowed call is also its receipt."""
        with self.db:
            return self.db.execute("""INSERT INTO calls(id,caller,interface,method,params,digest,verdict,created,job,status)
                                      VALUES(?,?,?,?,?,?,?,?,?,?)""",
                                   (ident, caller, interface, method, params, digest, verdict, time.time(), job, status)).lastrowid

    def call_find(self, caller, ident):
        return self.db.execute("SELECT * FROM calls WHERE caller=? AND id=? AND verdict='allowed'", (caller, ident)).fetchone()

    def call_lookup(self, ident):
        """The newest call that was let through under this ID, whoever made it. For the user, who may read any."""
        return self.db.execute("SELECT * FROM calls WHERE id=? AND verdict='allowed' ORDER BY seq DESC LIMIT 1",
                               (ident,)).fetchone()

    def call_finish(self, seq, status, code, seconds, answer):
        with self.db:
            self.db.execute("UPDATE calls SET status=?,code=?,seconds=?,answer=? WHERE seq=?",
                            (status, code, seconds, answer, seq))

    def call_answer(self, seq):
        row = self.db.execute("SELECT answer FROM calls WHERE seq=?", (seq,)).fetchone()
        return row[0] if row else None

    def call_count(self, interface, since):
        """Calls of this interface that were let through since then."""
        return self.db.execute("SELECT count(*) FROM calls WHERE interface=? AND verdict='allowed' AND created>=?",
                               (interface, since)).fetchone()[0]

    def refused_count(self, caller, since):
        """Refusals recorded for this caller since then."""
        return self.db.execute("SELECT count(*) FROM calls WHERE caller=? AND status='refused' AND created>=?",
                               (caller, since)).fetchone()[0]

    def call_list(self, since=None, caller=None, interface=None, limit=200):
        """The latest calls, oldest first, without the digest and the answer."""
        query, args = "SELECT * FROM calls WHERE 1=1", []
        for column, value in (("created>=?", since), ("caller=?", caller), ("interface=?", interface)):
            if value is not None:
                query += f" AND {column}"
                args.append(value)
        rows = self.db.execute(query + " ORDER BY seq DESC LIMIT ?", (*args, max(1, min(int(limit), 200)))).fetchall()
        return [{"seq": r["seq"], "id": r["id"], "time": r["created"], "caller": r["caller"], "interface": r["interface"],
                 "method": r["method"], "params": json.loads(r["params"] or "{}"), "verdict": r["verdict"],
                 "status": r["status"], "exit": r["code"], "seconds": r["seconds"], "job": r["job"]} for r in rows[::-1]]

    def job_add(self, ident, seq, cid, caller, who, interface, method, argv, notify):
        with self.db:
            self.db.execute("""INSERT INTO jobs(id,seq,cid,caller,who,interface,method,status,created,argv,notify)
                               VALUES(?,?,?,?,?,?,?,'running',?,?,?)""",
                            (ident, seq, cid, caller, json.dumps(who), interface, method, time.time(), json.dumps(argv),
                             int(notify)))

    def job_get(self, ident):
        return self.db.execute("SELECT * FROM jobs WHERE id=?", (ident,)).fetchone()

    def job_set(self, ident, **fields):
        if not set(fields) <= {"pid", "detached", "argv"}:
            raise ValueError("Unknown job field.")
        with self.db:
            for column, value in fields.items():
                self.db.execute(f"UPDATE jobs SET {column}=? WHERE id=?", (value, ident))

    def job_finish(self, ident, status, code, dropped):
        with self.db:
            self.db.execute("UPDATE jobs SET status=?,code=?,dropped=?,ended=? WHERE id=?",
                            (status, code, dropped, time.time(), ident))

    def jobs_lost(self):
        """A job that was running when the daemon went away did not survive it. Returns those jobs as they were."""
        with self.db:
            rows = self.db.execute("SELECT * FROM jobs WHERE status='running'").fetchall()
            now = time.time()
            for row in rows:
                self.db.execute("UPDATE jobs SET status='lost',ended=? WHERE id=?", (now, row["id"]))
                self.db.execute("UPDATE calls SET status='lost',seconds=? WHERE seq=?", (now - row["created"], row["seq"]))
        return rows

    def calls_prune(self, before):
        """Forget calls and jobs from before this time. Returns the IDs of the jobs, whose folders can go."""
        with self.db:
            gone = [r[0] for r in self.db.execute("SELECT id FROM jobs WHERE created<? AND status!='running'", (before,))]
            self.db.execute("DELETE FROM jobs WHERE created<? AND status!='running'", (before,))
            self.db.execute("DELETE FROM calls WHERE created<? AND (job IS NULL OR job NOT IN (SELECT id FROM jobs))",
                            (before,))
        return gone

    def job_ids(self):
        return {row[0] for row in self.db.execute("SELECT id FROM jobs")}

    def asked_add(self, who, ident, member, host, action, target, interface, method, digest, finger, key):
        with self.db:
            self.db.execute("""INSERT INTO asked(who,id,member,host,action,target,interface,method,digest,finger,key,created,state)
                               VALUES(?,?,?,?,?,?,?,?,?,?,?,?,'sent')""",
                            (who, ident, member, host, action, target, interface, method, digest, finger, key or "", time.time()))

    def asked_get(self, who, ident):
        return self.db.execute("SELECT * FROM asked WHERE who=? AND id=?", (who, ident)).fetchone()

    def asked_key(self, who, key):
        return self.db.execute("SELECT * FROM asked WHERE who=? AND key=?", (who, key)).fetchone()

    def asked_reply(self, who, ident, reply, state="replied"):
        """Keep the reply of a call. Returns whether it is the first: a reply that comes again changes nothing."""
        with self.db:
            return bool(self.db.execute("UPDATE asked SET reply=?,state=?,replied=? WHERE who=? AND id=? AND reply IS NULL",
                                        (json.dumps(reply), state, time.time(), who, ident)).rowcount)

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
