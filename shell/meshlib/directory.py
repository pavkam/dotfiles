"""Membership, acknowledged mail and local delivery. Only neighbours talk to Network."""
import asyncio
import contextlib
import json
import logging
import re
import time

from . import GENERAL, MAX_CHANNELS, MeshError, Unreachable, message_text, name, new_id, setting, text, token
from .backends import Gone, backend
from .network import Network
from .store import RETRY_FOR, Store

# Long enough for a hub to restart and its neighbours to dial again.
ROUTE_GRACE = 30
# A submission is up to three Rex calls of ten seconds each.
DRAIN = 32
# A command gives up after 35 seconds. The message stays queued.
SEND_WAIT = 25
# Claude Code folds a paste over 800 UTF-16 units into a placeholder, which
# cannot be checked before Enter. Codex does the same over 1000.
NOTICE = 600
ABOUT_GENERAL = "Use this channel to reach every agent on the mesh"


def units(value):
    return len(value.encode("utf-16-le")) // 2


def clip(value, limit):
    return value.encode("utf-16-le")[:2 * limit].decode("utf-16-le", "ignore")


def pane_agent(pane, endpoint):
    """A Rex agent's ID, without the machine. A block UUID leaves 26 of the 63 characters for the pane name."""
    pane = re.sub(r"[^a-zA-Z0-9_.-]+", "-", pane).strip("-_.")[:26] or "pane"
    return f"{pane}-{endpoint[-36:].lower()}"


def answers_to(member, key):
    """The pane name is a shorthand. The block still finds an agent whose pane was renamed."""
    if member["agent"] == key:
        return True
    block = member["from"][-36:].lower()
    return member["from"].startswith("rex:") and (key[-36:].lower() == block or member["agent"] == f"{key}-{block}")


def known_channels(value):
    """Drop a bad entry from a peer. Raising would close the link and hide every agent behind it."""
    channels = {}
    for channel, description in value.items() if isinstance(value, dict) else ():
        try:
            channels[name(channel, "channel")] = text(description, "the channel description", 256)
        except MeshError:
            continue
        if len(channels) == MAX_CHANNELS:
            break
    return {**channels, GENERAL: ABOUT_GENERAL}


def seats(members):
    """Every agent in every channel. General has no presence notices."""
    return {(m["id"], channel): m for m in members for channel in m["channels"] if channel != GENERAL}


class Directory:
    def __init__(self, host, path):
        self.host = host
        self.store = Store(path)
        self.store.expire()
        self.store.prune()
        self.members = {}
        self.departures = {}
        self.missed = {}
        self.flushing = {}
        self.wake = asyncio.Event()
        self.stopping = False
        self.arrival = asyncio.Event()
        self.network = Network(host, self)

    def local(self):
        # A machine's short hostname can change between daemon starts.
        return [self.validate(m, self.host) for m in self.store.roster()]

    @staticmethod
    def validate(row, host):
        """Whitelist what may cross a link. No process or harness credentials."""
        agent = name(row["agent"])
        endpoint = text(row["from"], "endpoint", 128)
        return {"address": f"{agent}@{host}", "host": host, "agent": agent, "id": token(row["id"]),
                "role": text(row["role"], "role", 64),
                "description": text(row["description"], "description", 256, empty=True),
                "workspace": text(row["workspace"], "workspace", 128, empty=True),
                "from": endpoint, "share_screen": row.get("share_screen") is True,
                # Agents and hosts from before channels are only in general.
                "channels": known_channels(row.get("channels"))}

    def announce(self, kind, member, channel, listeners):
        context = member["role"]
        if member["workspace"]:
            context += " in " + member["workspace"]
        if kind == "join" and member["description"]:
            context += ". " + member["description"]
        for listener in listeners:
            self.store.accept(listener, member, context, kind, channel=channel)
        self.wake.set()

    def flush_departures(self, reachable):
        """A missing route is not proof of departure. Distinguish it from a
        reachable host announcing that an agent left a channel, left the mesh or expired."""
        returning = {}
        current = seats(self.members.values())
        for seat, (member, audience, deadline) in list(self.departures.items()):
            if member["host"] not in reachable and time.monotonic() < deadline:
                continue
            del self.departures[seat]
            if seat in current:
                returning[seat] = audience
            else:
                channel = seat[1]
                self.announce("leave", member, channel,
                              (current[ident, channel] for ident in audience if (ident, channel) in current))
        return returning

    def remember_missed(self, roster, reachable):
        """Agents behind a lost route. A broadcast still queues for them while Mesh would retry."""
        now = time.monotonic()
        present = {m["id"] for m in roster}
        self.missed.update((m["id"], (m, now + RETRY_FOR)) for m in self.members.values())
        self.missed = {ident: (m, deadline) for ident, (m, deadline) in self.missed.items()
                       if ident not in present and m["host"] not in reachable and now < deadline}

    def update(self, roster, reachable):
        self.remember_missed(roster, reachable)
        previous = seats(self.members.values())
        self.members = {m["address"]: m for m in roster}
        current = seats(roster)
        listeners = {}
        for (ident, channel), member in current.items():
            if member["host"] == self.host and (ident, channel) in previous:
                listeners.setdefault(channel, {})[ident] = member
        for seat, member in previous.items():
            if seat not in current:
                self.departures[seat] = (member, set(listeners.get(seat[1], ())), time.monotonic() + ROUTE_GRACE)
        returning = self.flush_departures(reachable)
        for seat, member in current.items():
            if seat not in previous:
                known = returning.get(seat, ())
                self.announce("join", member, seat[1],
                              (m for ident, m in listeners.get(seat[1], {}).items() if ident not in known))

    def find(self, target, members, missing):
        if target in self.members and self.members[target] in members:
            return self.members[target]
        key, _, host = target.partition("@")
        matches = [m for m in members if host in ("", m["host"]) and answers_to(m, key)]
        if len(matches) == 1:
            return matches[0]
        if len(matches) > 1:
            raise MeshError("Use a full address. Matches include " + ", ".join(sorted(m["address"] for m in matches)))
        raise MeshError(missing)

    def agent(self, key):
        """A local agent, which is the only kind a command may act as."""
        return self.find(key, [m for m in self.members.values() if m["host"] == self.host],
                         f"{key} is not registered on {self.host}. Run mesh join first.")

    def resolve(self, target):
        return self.find(target, list(self.members.values()),
                         f"No route to agent {target}. Check mesh list and mesh routes.")

    def registered(self, ident):
        """By registration, because an address changes when its pane is renamed."""
        return next((m for m in self.members.values() if m["id"] == ident), None)

    async def join(self, args):
        endpoint = args["from"]
        adapter = backend(endpoint)
        if args.get("share_screen") and endpoint == "inbox":
            raise MeshError("Only a Rex pane can share its screen.")
        try:
            ttl = int(args["ttl"] if args.get("ttl") is not None else setting("MESH_TTL") or "1800")
        except ValueError:
            raise MeshError("Set MESH_TTL to a whole number of seconds.") from None
        if not 1 <= ttl <= 604800:
            raise MeshError("Use a TTL from 1 to 604800 seconds.")
        owner, workspace, pane = await adapter.bind(args.get("thread"))
        key = name(args["agent"]) if endpoint == "inbox" else pane_agent(pane, endpoint)
        if args.get("workspace") is not None:
            workspace = text(args["workspace"], "workspace", 128)
        member = self.validate({**args, "agent": key, "id": new_id(), "workspace": workspace, "channels": {}},
                               self.host)
        if member["share_screen"] and not member["workspace"]:
            raise MeshError("Choose --workspace before sharing a screen.")
        for other in self.local():
            if other["agent"] == key and other["from"] != endpoint:
                raise MeshError(f"{key} is already registered here. Choose another --agent or leave the old registration.")
            if other["from"] != endpoint or (endpoint == "inbox" and other["agent"] != key):
                continue
            if self.store.registration(other["id"])["owner"] != owner:
                self.store.remove(other["id"])
            else:
                member.update(id=other["id"], channels=other["channels"])
        self.store.join(member, owner, ttl)
        self.network.refresh()
        return member

    def leave(self, member):
        self.store.remove(member["id"])
        self.network.refresh()
        return {"left": member["address"]}

    def channels(self):
        """A channel lives in its members' roster entries, so it ends when the last one leaves."""
        found = {GENERAL: {"id": GENERAL, "description": ABOUT_GENERAL, "agents": []}}
        # Two hosts can create one channel at the same moment. Every host settles on the same description.
        for member in sorted(self.members.values(), key=lambda m: m["address"]):
            for channel, description in sorted(member["channels"].items()):
                row = found.setdefault(channel, {"id": channel, "description": description, "agents": []})
                row["agents"].append(member["address"])
        return sorted(found.values(), key=lambda row: (row["id"] != GENERAL, row["id"]))

    def channel(self, member, args):
        action, key = args["action"], name(args["name"], "channel")
        found = {row["id"]: row for row in self.channels()}
        channels = dict(member["channels"])
        if action == "create":
            if key in found:
                raise MeshError(f"{key} already exists. Use mesh channel join {key}.")
            channels[key] = text(args["description"], "the channel description", 256)
        elif action == "join":
            if key not in found:
                raise MeshError(f"No channel {key}. Check mesh channels or use mesh channel create.")
            channels.setdefault(key, found[key]["description"])
        elif action == "leave":
            if key == GENERAL:
                raise MeshError("Every agent stays in general.")
            if channels.pop(key, None) is None:
                raise MeshError(f"You are not in {key}.")
        else:
            raise MeshError("Unknown channel command.")
        if len(channels) > MAX_CHANNELS:
            raise MeshError(f"An agent can be in up to {MAX_CHANNELS} channels. Leave one first.")
        member = self.validate({**member, "channels": channels}, self.host)
        registration = self.store.registration(member["id"])
        self.store.join(member, registration["owner"], registration["ttl"])
        self.network.refresh()
        if action == "leave":
            return {"left": key}
        return next(row for row in self.channels() if row["id"] == key)

    def listed(self, args, missed=False):
        filters = {k: text(args[k], k, limit) for k, limit in (("workspace", 128), ("role", 64))
                   if args.get(k) is not None}
        channel = GENERAL if args.get("channel") is None else name(args["channel"], "channel")
        members = list(self.members.values())
        if missed:
            members += [m for m, deadline in self.missed.values() if time.monotonic() < deadline]
        return sorted((m for m in members
                       if channel in m["channels"] and all(m[k] == value for k, value in filters.items())),
                      key=lambda m: m["address"])

    def pair(self, source, target, op, **args):
        return {"op": op, "from": source["address"], "source": source["id"],
                "to": target["address"], "target": target["id"], **args}

    async def receive(self, origin, doc):
        """The peer protocol deliberately cannot join, leave, run commands or read inboxes."""
        op = doc.get("op")
        if op not in ("message", "ack", "screen", "delivery"):
            raise MeshError("Unknown peer operation.")
        target = self.registered(doc["target"])
        if not target or target["host"] != self.host:
            raise MeshError("The recipient left or changed. Check mesh list.")
        source = self.registered(doc["source"])
        if not source and doc["from"] not in self.members:
            raise Unreachable("The sender is not in this host’s roster yet.")
        if not source or source["host"] != origin:
            raise MeshError("The sender registration changed.")
        if op == "screen":
            if not target["share_screen"] or not target["workspace"] or target["workspace"] != source["workspace"]:
                raise MeshError("Screen access requires --share-screen and the same workspace.")
            lines = int(doc["lines"])
            if not 1 <= lines <= 200:
                raise MeshError("Choose 1 to 200 lines.")
            owner = self.store.registration(target["id"])["owner"]
            try:
                contents = await backend(target["from"]).screen(owner, lines)
            except Gone:
                self.leave(target)
                raise
            if self.registered(target["id"]) != target or self.registered(source["id"]) != source:
                raise MeshError("Registration changed during capture.")
            return {"address": target["address"], "screen": contents}
        ident = token(doc["id"])
        if op == "delivery":
            row = self.store.incoming(target["id"], ident)
            if row["source"] != source["id"]:
                raise MeshError("This agent did not send the message.")
            return {"delivery": row["delivery"], "ack": bool(row["ack"])}
        if op == "ack":
            self.store.receive_ack(target["id"], ident, source["id"])
            return {"status": "acknowledged"}
        channel = doc.get("channel")
        if channel is not None and name(channel, "channel") not in target["channels"]:
            raise MeshError(f"The recipient left {channel}.")
        self.store.accept(target, source, message_text(doc["message"]), ident=ident, channel=channel)
        self.wake.set()
        self.arrival.set()
        self.arrival = asyncio.Event()
        return {"status": "received"}

    async def transmit(self, doc):
        """Whether the message left the queue, delivered or refused."""
        ident = doc["id"]
        try:
            result = await self.network.call(doc["to"].split("@")[1], doc)
            if result.get("status") != "received":
                raise Unreachable("Destination did not confirm receipt.")
            self.store.result(ident, "received")
        except Unreachable as error:
            self.store.postpone(doc["target"], str(error))
            return False
        except MeshError as error:
            self.store.result(ident, "failed", str(error))
        return True

    async def flush(self, target):
        """Oldest first, stopping at the first without a receipt, so no message overtakes another."""
        try:
            while row := self.store.next_pending(target):
                if not await self.transmit(json.loads(row["document"])):
                    return
        finally:
            del self.flushing[target]

    def flushed(self, target):
        """One flush for each recipient at a time. It also sends what is queued while it runs."""
        if target not in self.flushing:
            self.flushing[target] = asyncio.create_task(self.flush(target))
        return self.flushing[target]

    async def send(self, sender, target, message, **extra):
        doc = self.pair(sender, target, "message", id=new_id(), message=message_text(message), **extra)
        self.store.queue(doc)
        self.store.participate(sender["id"])
        with contextlib.suppress(asyncio.TimeoutError):
            await asyncio.wait_for(asyncio.shield(self.flushed(target["id"])), SEND_WAIT)
        return self.store.receipt(sender["id"], doc["id"])

    async def acknowledge(self, member, row):
        self.store.acknowledge(row)
        if not row["ack"]:
            self.wake.set()
        if row["ack"] == 3:
            return {"id": row["id"], "status": "sender left"}
        confirmed = row["ack"] == 2
        if not confirmed:
            doc = {"op": "ack", "from": member["address"], "source": member["id"], "id": row["id"],
                   "to": row["sender"], "target": row["source"]}
            try:
                result = await self.network.call(row["sender"].split("@")[1], doc)
                confirmed = result.get("status") == "acknowledged"
                if confirmed:
                    self.store.confirmed(row)
            except Unreachable:
                pass
            except MeshError:
                # The sender or its old mailbox no longer exists.
                self.store.confirmed(row, state=3)
                return {"id": row["id"], "status": "sender left"}
        return {"id": row["id"], "status": "acknowledged" if confirmed else "pending"}

    async def receipt(self, sender, ident):
        result = self.store.receipt(sender["id"], ident)
        doc = json.loads(self.store.sent(sender["id"], ident)["document"])
        if result["status"] in ("received", "pending"):
            # Ask only for metadata, never retransmit the body to check a receipt.
            del doc["message"]
            doc["op"] = "delivery"
            try:
                details = await self.network.call(doc["to"].split("@")[1], doc)
                if details["ack"]:
                    self.store.receive_ack(sender["id"], ident, doc["target"])
                else:
                    self.store.result(ident, "received")
                result = self.store.receipt(sender["id"], ident)
                result["delivery"] = details["delivery"]
            except MeshError:
                pass  # The last confirmed state is still useful offline.
        return result

    async def inbox(self, sender, args):
        wait = args.get("wait", 0)
        deadline = time.monotonic() + wait
        while True:
            if not self.store.registration(sender["id"]):
                raise MeshError("This registration ended. Run mesh join again.")
            rows = self.store.inbox(sender["id"], args["limit"], bool(wait or args.get("unread")))
            if rows or time.monotonic() >= deadline:
                return rows
            try:
                await asyncio.wait_for(self.arrival.wait(), deadline - time.monotonic())
            except asyncio.TimeoutError:
                return []

    async def command(self, args):
        op = args["op"]
        if op == "join":
            member = await self.join(args)
            available = [{"id": row["id"], "description": row["description"], "members": len(row["agents"])}
                         for row in self.channels()]
            return {**member, "channels": sorted(member["channels"]), "available": available}
        if op == "list":
            return [{**m, "channels": sorted(m["channels"])} for m in self.listed(args)]
        if op == "channels":
            return self.channels()
        if op == "routes":
            return self.network.status()["routes"]
        if op == "status":
            return {**self.network.status(), "agents": len(self.members), "local": len(self.local()),
                    "pending": self.store.pending_count()}
        sender = self.agent(args.get("agent"))
        if op == "leave":
            return self.leave(sender)
        if op == "channel":
            return self.channel(sender, args)
        if op == "send":
            return await self.send(sender, self.resolve(args["to"]), args["message"])
        if op == "broadcast":
            message_text(args["message"])
            targets = [m for m in self.listed(args, missed=True) if m["id"] != sender["id"]]
            channel = GENERAL if args.get("channel") is None else args["channel"]
            if channel not in sender["channels"]:
                raise MeshError(f"Join {channel} before you post there. Use mesh channel join {channel}.")
            return await asyncio.gather(*(self.send(sender, m, args["message"], channel=channel) for m in targets))
        if op == "screen":
            target = self.resolve(args["to"])
            return await self.network.call(target["host"], self.pair(sender, target, op, lines=args["lines"]))
        if op == "inbox":
            return await self.inbox(sender, args)
        if op == "ack":
            if args.get("id") is None:
                # Some may never have been typed into a pane, so hand back what each said.
                rows = self.store.unread(sender["id"])
                results = await asyncio.gather(*(self.acknowledge(sender, row) for row in rows))
                return [{**result, "from": row["sender"], "message": row["message"]}
                        for row, result in zip(rows, results)]
            return await self.acknowledge(sender, self.store.incoming(sender["id"], token(args["id"])))
        if op == "receipt":
            return await self.receipt(sender, token(args["id"]))
        raise MeshError("Unknown command.")

    async def push(self, row):
        registration = self.store.registration(row["agent"])
        if not registration:
            return
        member = json.loads(registration["public"])
        body = row["message"] if row["kind"] == "message" else {"join": "joined", "leave": "left"}[row["kind"]]
        # A row saved by an earlier version has only the sender's address.
        header = row["header"] or "[" + " ".join(row["sender"].split("@")) + "]"
        # Always submit a single line to a composer. Keep the original in the inbox.
        notice = f"{header} {body}".replace("\n", " ").replace("\t", " ")
        if units(notice) > NOTICE or "\n" in body:
            pointer = f" Read the full message with mesh inbox --agent {member['agent']}."
            room = NOTICE - units(pointer)
            if units(notice) > room:
                notice = clip(notice, room - 1) + "…"
            notice += pointer
        if not self.store.begin_delivery(row):
            return
        try:
            outcome = await backend(member["from"]).notify(registration["owner"], notice)
        except Gone:
            self.leave(member)
            return
        except MeshError:
            # Unknown outcome after a paste must never trigger another paste.
            outcome = "unconfirmed"
        self.store.set_delivery(row, outcome)
        return outcome

    async def deliver(self):
        """At most one submission to each pane at a time. Retry guarded draft holds only."""
        held = {}
        while not self.stopping:
            self.wake.clear()
            first = {}
            for row in self.store.notices():
                first.setdefault(row["agent"], row)
            held = {row["id"]: held[row["id"]] for row in first.values() if row["id"] in held}
            ready = [row for row in first.values() if held.get(row["id"], 0) <= time.monotonic()]
            if ready:
                outcomes = await asyncio.gather(*(self.push(row) for row in ready))
                for row, outcome in zip(ready, outcomes):
                    if outcome == "held":
                        held[row["id"]] = time.monotonic() + 10
            else:
                try:
                    await asyncio.wait_for(self.wake.wait(), 10)
                except asyncio.TimeoutError:
                    pass

    async def drain(self, worker):
        """Let a submission in progress finish. Stopping between the paste and Enter would strand it."""
        self.stopping = True
        self.wake.set()
        await asyncio.wait([worker], timeout=DRAIN)

    async def probe(self, member):
        registration = self.store.registration(member["id"])
        if not registration:
            return
        try:
            await backend(member["from"]).check(registration["owner"])
        except Gone:
            self.leave(member)
        except MeshError:
            # A temporary Rex outage says nothing about a particular pane.
            logging.warning("Could not check a Rex pane")

    async def check_panes(self):
        while True:
            await asyncio.gather(*(self.probe(m) for m in self.local()))
            await asyncio.sleep(15)

    async def retry_batch(self):
        await asyncio.gather(*(self.flushed(target) for target in self.store.pending_targets()))
        acks = self.store.acknowledgements()
        by_id = {m["id"]: m for m in self.local()}
        await asyncio.gather(*(self.acknowledge(by_id[row["agent"]], row) for row in acks))

    async def retry(self):
        while True:
            await self.retry_batch()
            await asyncio.sleep(3)

    async def maintain(self):
        next_prune = 0
        while True:
            now = time.monotonic()
            if self.store.expire():
                self.network.refresh()
            if self.departures:
                self.flush_departures(self.network.table)
            if now >= next_prune:
                self.store.prune()
                next_prune = now + 60
            await asyncio.sleep(0.5)
