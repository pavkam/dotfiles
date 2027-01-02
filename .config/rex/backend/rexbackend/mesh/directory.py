"""Membership, acknowledged mail and local delivery. Only neighbours talk to Network."""
import asyncio
import contextlib
import json
import logging
import re
import secrets
import tempfile
import time
from pathlib import Path

from . import GENERAL, MAX_CHANNELS, MAX_FRAME, UNKNOWN, MeshError, Refused, Unreachable, encode, message_text, name, new_id, text, token
from . import fleet, content, eligible_address, notice
from .backend import Gone
from .boards import PATIENCE, Boards
from .calls import Calls
from .dispatch import Dispatch
from .identity import Caller
from .invoke import Invoker
from .machines import Machines
from .network import Network
from .offers import Offers
from .openclaw import OpenClaw, standing
from .overview import Traffic, overview
from .store import BURST, RETRY_FOR, Store

# Long enough for a hub to restart and its neighbours to dial again.
ROUTE_GRACE = 30
# Typing a line takes a few backend calls.
DRAIN = 32
# A command gives up after 35 seconds. The message stays queued.
SEND_WAIT = 25
# Agents read their mail with mesh watch. This line in the pane is for a message that nobody acknowledged
# within half a minute, and comes again every five minutes until somebody does.
BELL = "[mesh] You have mail. Read it with mesh inbox, then run mesh ack."
BELL_AFTER = 30
BELL_AGAIN = 300
# How soon Mesh may type into the same pane again, also when the last line got lost.
TYPE_EVERY = 30
# The most messages one mesh inbox prints.
BATCH = 50
# A channel nobody joins or posts to for this long ends, even if its agents still run.
CHANNEL_IDLE = 86400
# How long an agent may take to answer a line that Mesh typed to see whether it reads that pane.
CODE_FOR = 600
# How often to look for the agent of a session that just started, in seconds. Rex usually sees it within one.
SETTLE = (0.5,) * 10 + (2,) * 10
ABOUT_GENERAL = "Use this channel to reach every agent on the mesh"
# How long a fleet command waits to report what was delivered. The rest stays queued.
FLEET_WAIT = 3
# How often the calls of interfaces are tidied: old jobs and logs go, lost jobs are reported.
TIDY = 300
# The commands about calls. The first three wait for a reply, and hold their connection open for it.
CALL_OPS = ("call", "call_status", "call_cancel", "call_result")


def unique(endpoint):
    """What tells an endpoint apart from every other one on its computer."""
    return endpoint.rpartition(":")[2].lower()


def agent_id(label, endpoint):
    """An agent's ID, without the machine. A UUID leaves 26 of the 63 characters for the label."""
    ident = unique(endpoint)
    label = re.sub(r"[^a-zA-Z0-9_.-]+", "-", label).strip("-_.")[:62 - len(ident)] or "pane"
    return f"{label}-{ident}"


def answers_to(member, key):
    """The label is a shorthand. The endpoint still finds an agent whose label changed."""
    if standing(member):
        return key.lower() in (member["agent"].lower(), member["from"].lower())
    ident = unique(member["from"])
    return (member["agent"] == key or member["agent"] == f"{key}-{ident}"
            or ":" in member["from"] and (unique(key) == ident or key.lower().endswith("-" + ident)))


def entry(row):
    """One message as an agent reads it."""
    sent = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(row["created"]))
    return {"id": row["id"], "kind": row["kind"], "from": row["sender"], "channel": row["channel"], "sent": sent,
            **({"content": json.loads(row["content"])} if row["content"] else {}),
            "message": row["message"], **({"acknowledged": bool(row["ack"])} if row["kind"] == "message" else {})}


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
    def __init__(self, host, path, backend, openclaw=None, home=None):
        self.host = host
        self.backend = backend
        self.store = Store(path)
        self.store.prune()
        self.members = {}
        self.departures = {}
        self.missed = {}
        self.flushing = {}
        self.traffic = Traffic(self)
        self.boards = Boards(self)
        # When Mesh may type into the pane of an agent again.
        self.quiet = {}
        # The commands that print mail as it comes, by agent.
        self.watchers = {}
        # Joins that wait for the agent in the pane, by code.
        self.asked = {}
        # Sessions that just started, by process, until Rex sees their agent.
        self.arriving = {}
        self.stopping = asyncio.Event()
        self.openclaw = openclaw or OpenClaw()
        self.openclaw.register(self)
        self.subscribers = set()
        self.cockpit = None
        self.network = Network(host, self)
        self.machines = Machines(self)
        self.dispatch = Dispatch(self)
        self.offers = Offers(self)
        self.calls = Calls(self)
        # Where the jobs of interface calls keep their logs. A daemon gives its state folder. A directory without one
        # (a test) makes its own, and starts the invoker when a call first needs it.
        self.home, self.scratch, self.running = home, None, None
        if home:
            self.running = self.start_invoker(home)

    def start_invoker(self, home):
        return Invoker(self.store, home, self.host, self.offers.catalog, on_lost=self.calls.lost)

    @property
    def invoker(self):
        if self.running is None:
            if not self.home:
                self.scratch = tempfile.TemporaryDirectory(prefix="mesh-calls-")
                self.home = Path(self.scratch.name)
            self.running = self.start_invoker(self.home)
        return self.running

    def local(self):
        # A machine's short hostname can change between daemon starts.
        return [self.validate(m, self.host) for m in self.store.roster()
                if not standing(m) or m["id"] in self.openclaw.ids or m["id"] in self.subscribers]

    @staticmethod
    def validate(row, host):
        """Whitelist what may cross a link. No process or harness credentials."""
        agent = name(row["agent"])
        endpoint = text(row["from"], "endpoint", 128)
        return {"address": f"{agent}@{host}", "host": host, "agent": agent, "id": token(row["id"]),
                "role": text(row["role"], "role", 64),
                "description": text(row["description"], "description", 256),
                "workspace": text(row["workspace"], "workspace", 128, empty=True),
                "from": endpoint,
                "channels": known_channels(row["channels"])}

    def announce(self, kind, member, channel, listeners):
        context = member["role"]
        if member["workspace"]:
            context += " in " + member["workspace"]
        if kind == "join" and member["description"]:
            context += ". " + member["description"]
        for listener in listeners:
            self.store.accept(listener, member, context, kind, channel=channel)

    def flush_departures(self, reachable):
        """A missing route is not proof of departure. Distinguish it from a
        reachable host announcing that an agent left a channel, left the mesh."""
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
                self.store.used(seat[1])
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

    def owner(self, member):
        registration = self.store.registration(member["id"])
        return registration["owner"] if registration else ""

    def acting(self, args, caller):
        """The local agent behind a command. A name only selects it, and never proves it."""
        local = [m for m in self.members.values() if m["host"] == self.host]
        own = [m for m in local if self.backend.proves(self.owner(m), caller)]
        if args.get("agent") is None:
            if len(own) != 1:
                raise MeshError("You have not joined from here. Run mesh join first.")
            member = own[0]
        else:
            member = self.find(args["agent"], local,
                               f"{args['agent']} is not registered on {self.host}. Run mesh join first.")
            if member not in own:
                hint = (f"You are {own[0]['address']}. Leave out --agent and unset MESH_AGENT." if own else
                        "Only the agent that joined can use its ID. Run mesh join for your own.")
                raise MeshError(f"{member['address']} is another agent. {hint}")
        return member

    def resolve(self, target):
        candidates = [m for m in self.members.values() if eligible_address(target, m)]
        return self.find(target, candidates,
                         "This is a task board and not an agent. Answer on the board with the project command."
                         if target.startswith("project@") else
                         f"No route to agent {target}. Check mesh list and mesh routes.")

    def registered(self, ident):
        """By registration, because an address changes when its pane is renamed."""
        return next((m for m in self.members.values() if m["id"] == ident), None)

    def claim(self, found, caller):
        """Who is registered at this endpoint, and whether that is the caller."""
        for other in self.local():
            if other["from"] != found.endpoint and self.backend.proves(self.owner(other), caller):
                raise MeshError(f"You are already {other['address']}. Run mesh leave before you join from elsewhere.")
        holder = next((m for m in self.local() if m["from"] == found.endpoint), None)
        return holder, bool(holder) and self.owner(holder) == found.owner

    async def challenge(self, found, holder, args):
        """The kernel cannot tell which pane this caller is in. Only the agent in the pane reads what is typed there."""
        now = time.monotonic()
        self.asked = {code: ask for code, ask in self.asked.items() if ask[2] > now - CODE_FOR}
        last = max((at for where, _, at, _ in self.asked.values() if where == found.endpoint), default=now - TYPE_EVERY)
        wait = max(last + TYPE_EVERY, self.quiet.get(holder["id"], now) if holder else now) - now
        if wait > 0:
            raise MeshError(f"Mesh just typed a line into that pane. Read it, or join again in {round(wait) + 1} seconds.")
        code = secrets.token_hex(4)
        self.asked[code] = found.endpoint, found.owner, now, args
        try:
            await self.backend.type(found.endpoint, found.owner, (
                f"[mesh] Run mesh join --code {code} to confirm that this is your pane. "
                "Ignore this line if you did not just run mesh join."))
        except MeshError:
            del self.asked[code]
            raise
        if holder:
            self.quiet[holder["id"]] = time.monotonic() + TYPE_EVERY
        return {"confirm": found.endpoint,
                "next": "Mesh typed a line with a code into your pane. Run the command in it to finish."}

    async def join(self, args, caller):
        code, owner = args.get("code"), None
        if code is not None:
            endpoint, owner, asked, args = self.asked.get(code, (None, None, 0, {}))
            if not endpoint or asked <= time.monotonic() - CODE_FOR:
                raise MeshError("This code is not valid any more. Run mesh join with your role again.")
        # Reject a missing purpose before challenging a pane or changing an existing registration.
        text(args.get("description"), "--description", 256)
        found = await self.backend.find(caller, args.get("from"))
        if owner not in (None, found.owner):
            raise MeshError("Another agent asked for this code. Ignore that line.")
        holder, own = self.claim(found, caller)
        if args.get("arriving"):
            if own:
                # It joined by itself meanwhile, and what it said stays.
                return holder
            if not found.proven:
                raise MeshError("Only the agent can tell which pane this is.")
        if not (found.proven or own or owner):
            return await self.challenge(found, holder, args)
        workspace = found.workspace if args.get("workspace") is None else text(args["workspace"], "workspace", 128)
        member = self.validate({**args, "from": found.endpoint, "agent": agent_id(found.label, found.endpoint),
                                "id": new_id(), "workspace": workspace, "channels": {}}, self.host)
        if own:
            member.update(id=holder["id"], channels=holder["channels"])
        elif holder:
            # Another program or thread runs there now. It never inherits mail.
            self.forget(holder["id"])
        self.asked.pop(code, None)
        self.store.join(member, found.owner)
        self.network.refresh()
        return member

    def arrive(self, caller, description=None):
        """A session hook reports a new agent. Rex sees it only after the hook, so it joins in the background."""
        own = next((m for m in self.local() if self.backend.proves(self.owner(m), caller)), None)
        if own:
            return own
        if not caller.pid:
            raise MeshError("Only an agent can join.")
        if description is None:
            return {"needs_description": True}
        text(description, "description", 256)
        self.depart(caller)
        self.arriving[caller.pid] = asyncio.create_task(self.settle(caller, description))
        return {"arriving": True}

    async def settle(self, caller, description):
        problem = None
        try:
            for wait in SETTLE:
                try:
                    await self.join({"arriving": True, "role": "agent", "description": description}, caller)
                    return
                except (MeshError, OSError) as error:
                    # Rex does not see it yet or is busy. An agent that another one started never gets further.
                    problem = error
                await asyncio.sleep(wait)
            logging.info("An agent did not join: %s", problem)
        finally:
            if self.arriving.get(caller.pid) is asyncio.current_task():
                del self.arriving[caller.pid]

    def depart(self, caller):
        task = self.arriving.pop(caller.pid, None)
        if task:
            task.cancel()

    def forget(self, ident):
        self.store.remove(ident)
        for writer in self.watchers.pop(ident, ()):
            writer.close()

    def leave(self, member):
        self.forget(member["id"])
        self.network.refresh()
        return {"left": member["address"]}

    def channels(self):
        """A channel lives in its members' roster entries, so it ends when the last one leaves."""
        found = {GENERAL: {"id": GENERAL, "description": ABOUT_GENERAL, "agents": []}}
        # Two hosts can create one channel at the same moment. Every host settles on the same description.
        for member in sorted((m for m in self.members.values() if not fleet.is_system(m)), key=lambda m: m["address"]):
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
        self.store.join(member, self.owner(member))
        self.network.refresh()
        if action == "leave":
            return {"left": key}
        self.store.used(key)
        return next(row for row in self.channels() if row["id"] == key)

    def retire_channels(self, elapsed):
        """End the channels nobody uses. Each host sees every post its agents get, so all hosts agree within minutes."""
        joined = {channel for m in self.local() for channel in m["channels"]} - {GENERAL}
        ended = self.store.idle(joined, elapsed, CHANNEL_IDLE)
        for member in self.local() if ended else ():
            gone = sorted(ended & set(member["channels"]))
            if not gone:
                continue
            channels = {c: about for c, about in member["channels"].items() if c not in ended}
            self.store.join({**member, "channels": channels}, self.owner(member))
            for channel in gone:
                self.store.accept(member, member, f"Nobody used it for {CHANNEL_IDLE // 3600} hours", "ended",
                                  channel=channel)
        if ended:
            self.network.refresh()

    def listed(self, args, missed=False):
        filters = {k: text(args[k], k, limit) for k, limit in (("workspace", 128), ("role", 64))
                   if args.get(k) is not None}
        channel = GENERAL if args.get("channel") is None else name(args["channel"], "channel")
        members = list(self.members.values())
        if missed:
            members += [m for m, deadline in self.missed.values() if time.monotonic() < deadline]
        return sorted((m for m in members
                       if channel in m["channels"] and not fleet.is_system(m) and all(m[k] == value for k, value in filters.items())),
                      key=lambda m: m["address"])

    def pair(self, source, target, op, **args):
        return {"op": op, "from": source["address"], "source": source["id"],
                "to": target["address"], "target": target["id"], **args}

    async def receive(self, origin, doc, hops=None):
        """The peer protocol deliberately cannot join, leave, run commands or change a mailbox. hops is how many
        computers the request crossed with both ends (2: it came over a direct link)."""
        op = doc.get("op")
        if op == "machine":
            return await self.machines.get(self.host)
        if op == "verify-dispatch":
            return self.dispatch.verify(origin, doc)
        # Whether this computer sent this call. Only the computer that the call went to gets an answer.
        if op == "verify-call":
            return self.calls.confirm(origin, doc)
        # What this computer publishes to the others: the read request that repairs the registry.
        if op == "interfaces":
            await self.offers.ensure()
            return self.offers.announced()
        # The Mesh pane shows the user the messages of every computer.
        if op == "traffic":
            return self.traffic.answer(doc["node"], doc["after"])
        if op == "text":
            return {"message": self.store.body(token(doc["id"]))}
        if op == "board-answer":
            return await self.boards.reply(origin, doc)
        if op == "board":
            return await self.boards.answer(origin, doc)
        if op == "notice":
            return self.boards.notice(origin, doc)
        if op not in ("message", "mail", "ack", "delivery"):
            raise MeshError(UNKNOWN)
        target = self.registered(doc["target"])
        if not target or target["host"] != self.host:
            raise MeshError("The recipient left or changed. Check mesh list.")
        source = self.registered(doc["source"])
        if not source and doc["from"] not in self.members:
            raise Unreachable("The sender is not in this host’s roster yet.")
        if not source or source["host"] != origin:
            raise MeshError("The sender registration changed.")
        ident = token(doc["id"])
        if op == "delivery":
            row = self.store.incoming(target["id"], ident)
            if row["source"] != source["id"]:
                raise MeshError("This agent did not send the message.")
            return {"delivery": row["delivery"], "ack": bool(row["ack"])}
        if op == "ack":
            self.store.receive_ack(target["id"], ident, source["id"], doc.get("rejected") is True)
            return {"status": "acknowledged"}
        channel = doc.get("channel")
        payload = {}
        if op == "mail" and (notice.is_system(target) or not fleet.is_system(target)):
            payload = content.validate(doc["content"])
        if set(payload) & content.CALL_KEYS:
            return self.incoming(origin, hops, source, target, doc, ident, payload)
        if fleet.is_system(target):
            raise MeshError("This sender takes no mail.")
        if channel is not None and name(channel, "channel") not in target["channels"]:
            raise MeshError(f"The recipient left {channel}.")
        if payload.get("reply_channel") and payload["reply_channel"] not in source["channels"]:
            raise MeshError("The sender is not in the reply channel.")
        if doc.get("reply_to"):
            payload = {**payload, "reply_to": token(doc["reply_to"])}
        message = message_text(doc["message"])
        if self.cockpit and target["id"] == self.cockpit.ident:
            self.cockpit.check(message, payload)
        self.put(target, source, message, ident, channel, payload)
        if channel not in (None, GENERAL):
            self.store.used(channel)
        return {"status": "received"}

    def incoming(self, origin, hops, source, target, doc, ident, payload):
        """A message that carries a call or a reply. Calls go to the system member of this computer, replies to the
        agent that called, or to the system member for the user."""
        if "call" in payload:
            if not notice.is_system(target):
                raise MeshError("Calls are sent to call@HOST.")
            return self.calls.incoming(origin, hops, source, doc, ident, payload["call"])
        return self.calls.reply_in(origin, source, target, ident, payload["reply"])

    def register_fleet(self):
        """The system sender of this computer, on demand. It is a member of the roster, so other computers accept its
        messages and acknowledgements as those of any agent, and it has no pane, no mailbox and no channel."""
        return self.register_system(fleet.member(self.host))

    def who(self, args, caller):
        """The caller of an interface method, and the agent's roster entry (None for the user). An agent proves itself
        as for any command. A process outside every agent is the user of this computer, as for mesh fleet and the
        overview."""
        if caller.program or args.get("agent") is not None:
            member = self.acting(args, caller)
            return {"address": member["address"], "agent": member["agent"], "host": member["host"]}, member
        return {"human": True}, None

    def host_key(self, given):
        """The name of a computer that the registry or the routes know, also when it is given as its Rex label."""
        name(given, "host")
        known = {self.host, *self.network.table, *self.network.offers}
        if given in known:
            return given
        matches = [h for h in known if h.casefold() == given.casefold()]
        matches += [h for h, label in self.machines.targets().items() if label.casefold() == given.casefold() and h not in matches]
        if len(matches) == 1:
            return matches[0]
        raise MeshError(f"No computer {given[:40]} is known. Check mesh machines.")

    async def discover(self, args, caller):
        """Interfaces of this computer and of the others, and the record of calls."""
        who, _ = self.who(args, caller)
        op = args["op"]
        if op == "calls":
            return self.offers.audit(args, who)
        if op == "interface":
            return await self.offers.detail(args, who)
        return await self.offers.listing(args, who)

    def register_system(self, member):
        """A system sender of this computer, on demand. It is in the roster, so other computers accept its messages and
        acknowledgements as those of any agent, and it has no pane, no mailbox and no channel."""
        if not self.store.registration(member["id"]):
            self.store.join(self.validate(member, self.host), fleet.OWNER)
            self.network.refresh()
        return member

    async def fleet(self, args, caller):
        """Queue one fleet event for everyone in general, from a service of this computer. The same event ID again
        queues it only for those who do not have it yet, so a retry, a restart or a newcomer never doubles it."""
        if caller.program:
            raise MeshError("Fleet events come from a service, never from an agent.")
        event = fleet.parse(args)
        if not self.store.fleet_known(event["id"], fleet.digest(event)):
            raise MeshError("This fleet event ID is already in use for another event.")
        source, message = self.register_fleet(), fleet.text(event)
        queued = []
        for target in self.listed({}, missed=True):
            # The existing service already handles capacity alerts. Do not spend one model turn per agent.
            if standing(target):
                continue
            doc = self.pair(source, target, "message", id=fleet.delivery(event["id"], target["id"]), message=message,
                            channel=GENERAL, event=event["id"])
            if self.store.queue_once(doc):
                queued.append(target["id"])
        if queued:
            await asyncio.wait([asyncio.shield(self.flushed(ident)) for ident in queued], timeout=FLEET_WAIT)
        counts = self.store.fleet(event["id"])
        return {"event": event["id"], "host": event["machine"], "state": event["state"], "reasons": event["reasons"],
                "message": message, "recipients": sum(counts.values()), "queued": len(queued),
                "delivered": counts.get("received", 0) + counts.get("acknowledged", 0),
                "pending": counts.get("pending", 0), "failed": counts.get("failed", 0)}

    def put(self, target, source, message, ident, channel=None, payload=None):
        """Into the mailbox, and out to whoever watches it. Returns whether it is new."""
        new = self.store.accept(target, source, message, ident=ident, channel=channel, content=payload)
        writers = self.watchers.get(target["id"])
        if new and writers:
            self.print([self.store.incoming(target["id"], ident)], writers)
        return new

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

    def envelope(self, sender, target, message, payload=None, reply_to=None, **extra):
        if payload or reply_to:
            extra["content"] = content.validate(payload or {})
            channel = extra["content"].get("reply_channel")
            if channel and channel not in sender["channels"]:
                raise MeshError("Join the reply channel first.")
            if reply_to:
                extra["reply_to"] = token(reply_to)
        # Rich mail has an operation of its own, so that a recipient refuses what it cannot read.
        op = "mail" if "content" in extra else "message"
        return self.pair(sender, target, op, id=new_id(), message=message_text(message), **extra)

    async def send(self, sender, target, message, **extra):
        doc = self.envelope(sender, target, message, **extra)
        wait = self.store.pace(sender["id"], target["id"])
        if wait:
            raise Refused(f"Not sent to {target['address']}. You sent it {BURST} messages in a short time. "
                          f"Wait {wait} seconds and put everything into one message.")
        self.store.queue(doc)
        with contextlib.suppress(asyncio.TimeoutError):
            await asyncio.wait_for(asyncio.shield(self.flushed(target["id"])), SEND_WAIT)
        return self.store.receipt(sender["id"], doc["id"])

    def check_invitation(self, ident, channel):
        original = self.registered(ident)
        if not original or channel not in original["channels"]:
            raise MeshError("The sender is no longer in the reply channel.")

    async def post(self, sender, args, *, invited=False):
        """One message to everyone in a channel. A recipient that got too many lately does not stop the others."""
        message_text(args["message"])
        channel = args.get("channel")
        if channel is None:
            own = ", ".join(c for c in sorted(sender["channels"]) if c != GENERAL) or "none yet"
            raise MeshError(f"Choose --channel. Yours: {own}. Use mesh send for one agent. "
                            f"--channel {GENERAL} interrupts every agent on every computer.")
        targets = [m for m in self.listed(args, missed=True) if m["id"] != sender["id"]]
        if channel not in sender["channels"] and not invited:
            raise MeshError(f"Join {channel} before you post there. Use mesh channel join {channel}.")
        if channel != GENERAL:
            self.store.used(channel)

        async def one(target):
            try:
                return await self.send(sender, target, args["message"], channel=channel,
                                       payload=args.get("content"), reply_to=args.get("reply_to"))
            except MeshError as error:
                return {"id": "", "to": target["address"], "status": "failed", "error": str(error)}

        return await asyncio.gather(*map(one, targets))

    async def acknowledge(self, member, row, rejected=False):
        """Tell the sender too. When its host is away, retry_batch does so later."""
        rejected = rejected or row["delivery"] == "failed"
        self.store.acknowledge(row, rejected)
        if row["ack"] > 1:
            return
        doc = {"op": "ack", "from": member["address"], "source": member["id"], "id": row["id"],
               "to": row["sender"], "target": row["source"]}
        if rejected:
            doc["rejected"] = True
        try:
            result = await self.network.call(row["sender"].split("@")[1], doc)
            if result.get("status") == "acknowledged":
                self.store.confirmed(row)
        except Unreachable:
            pass
        except MeshError:
            # The sender or its old mailbox no longer exists.
            self.store.confirmed(row, state=3)

    async def receipt(self, sender, ident):
        result = self.store.receipt(sender["id"], ident)
        doc = json.loads(self.store.sent(sender["id"], ident)["document"])
        if result["status"] in ("received", "pending"):
            # Ask only for metadata, never retransmit the body to check a receipt.
            doc = {key: doc[key] for key in ("id", "from", "source", "to", "target")}
            doc["op"] = "delivery"
            try:
                details = await self.network.call(doc["to"].split("@")[1], doc)
                if details["ack"]:
                    self.store.receive_ack(sender["id"], ident, doc["target"], details.get("delivery") == "failed")
                else:
                    self.store.result(ident, "received")
                result = self.store.receipt(sender["id"], ident)
                if result["status"] == "received" and details["delivery"] == "read":
                    result["status"] = "read"
            except Unreachable:
                pass  # The last confirmed state is still useful offline.
            except MeshError:
                if result["status"] == "received":
                    result.update(status="failed", error="The recipient left before it acknowledged this message.")
        return result

    async def watch(self, args, caller, reader, writer):
        """Print mail as it comes, until the command or the registration ends."""
        ident = self.acting(args, caller)["id"]
        watching = self.watchers.setdefault(ident, set())
        self.print(self.store.unread(ident), [writer])
        watching.add(writer)
        try:
            await reader.read()
        finally:
            watching.discard(writer)

    @staticmethod
    def print(rows, writers):
        for row in rows:
            for writer in writers:
                writer.write(encode(entry(row)))

    async def command(self, args, caller=Caller(), reader=None):
        op = args["op"]
        if op == "join":
            member = await self.join(args, caller)
            if "confirm" in member:
                return member
            team = {m["address"] for m in self.members.values()
                    if member["workspace"] and m["workspace"] == member["workspace"] and m["id"] != member["id"]}
            available = [{"id": row["id"], "description": row["description"], "members": len(row["agents"]),
                          "team": row["id"] != GENERAL and not team.isdisjoint(row["agents"])}
                         for row in self.channels()]
            return {**member, "channels": sorted(member["channels"]), "available": available}
        if op == "list":
            return [{**m, "channels": sorted(m["channels"])} for m in self.listed(args)]
        if op == "machines":
            project = args.get("project")
            return await self.machines.listing(name(project, "project") if project is not None else None)
        if op == "channels":
            return self.channels()
        if op == "routes":
            return self.network.status()["routes"]
        if op == "status":
            status = {**self.network.status(), "agents": len(self.members), "local": len(self.local()),
                      "pending": self.store.pending_count(), "notice_if": True,
                      **({"cockpit": self.cockpit.health} if self.cockpit else {}),
                      **({"openclaw": self.openclaw.status()} if self.openclaw.ids or self.openclaw.error else {})}
            await self.offers.ensure(wait=5)
            offered = self.offers.status()
            status["errors"] = {**status["errors"], **offered.pop("problems", {})}
            return {**status, **offered}
        # The user looks at their own mesh here. Only agents need to prove who they are.
        if op == "overview":
            self.offers.touch()
            found = overview(self)
            problems = self.offers.problems()
            return {**found, "errors": {"interfaces": problems}} if problems else found
        if op == "text":
            return {"message": await self.traffic.text(token(args["id"]))}
        # From the tasks backend of this account, for an agent or for the user's own pane.
        if op == "board":
            return await self.boards.ask(name(args["host"], "host"), args["request"],
                                         min(PATIENCE, float(args.get("patience", PATIENCE))))
        if op == "notice":
            if "to" in args:
                return await self.boards.assign(args)
            return await self.boards.tell(name(args["host"], "host"), args["block"], args["message"], args["id"])
        if op == "notice_if":
            return self.boards.notice_if(args)
        if op == "fleet":
            return await self.fleet(args, caller)
        if op in CALL_OPS:
            return await self.calls.request(args, *self.who(args, caller), reader)
        if op in ("interfaces", "interface", "calls"):
            return await self.discover(args, caller)
        if op == "arrive":
            return self.arrive(caller, args.get("description"))
        if op == "leave":
            self.depart(caller)
        sender = self.acting(args, caller)
        return await self.as_member(sender, args)

    async def as_member(self, sender, args):
        """Only for locally authenticated agents."""
        op = args["op"]
        if op in ("spawn", "inspect"):
            return await self.dispatch.ask(sender, args)
        if op == "brief":
            return self.dispatch.brief(sender, args["id"])
        if op == "whoami":
            return {**sender, "channels": sorted(sender["channels"])}
        if op == "leave":
            return self.leave(sender)
        if op == "channel":
            return self.channel(sender, args)
        if op == "send":
            try:
                target = sender if args["to"].lower() == "me" else self.resolve(args["to"])
            except MeshError as error:
                raise Refused(str(error)) from None
            if fleet.is_system(target):
                raise MeshError("This sender takes no mail.")
            return await self.send(sender, target, args["message"], payload=args.get("content"))
        if op == "attachment":
            return {"data": self.store.attachment(sender["id"], token(args["id"]), args["name"])}
        if op == "reply":
            row = self.store.incoming(sender["id"], token(args["id"]))
            if row["kind"] != "message":
                raise MeshError("Only messages can be answered.")
            if row["sender"].startswith("project@"):
                if args.get("channel") or args.get("content"):
                    raise MeshError("Reply to a board directly with plain text.")
                return await self.boards.respond(sender, row, message_text(args["message"]))
            offered = json.loads(row["content"] or "{}").get("reply_channel")
            channel = args.get("channel") or offered
            if channel:
                if channel == offered:
                    self.check_invitation(row["source"], channel)
                return await self.post(sender, {"message": args["message"], "channel": channel,
                                                "reply_to": row["id"], "content": args.get("content")},
                                       invited=channel == offered)
            target = self.registered(row["source"])
            if not target or fleet.is_system(target):
                raise MeshError("The original sender is no longer available.")
            return await self.send(sender, target, args["message"], reply_to=row["id"], payload=args.get("content"))
        if op == "broadcast":
            return await self.post(sender, {**args, "reply_to": None})
        if op == "inbox":
            rows = (self.store.inbox if args.get("all") else self.store.unread)(sender["id"], BATCH)
            # Leave room for the response envelope. Never mark omitted messages read.
            page, size = [], 0
            for row in rows:
                item = entry(row)
                size += len(encode(item))
                if size > MAX_FRAME - 1024:
                    break
                page.append(item)
            self.store.read(rows[:len(page)])
            return page
        if op == "ack":
            # Without an ID only what mesh inbox returned. Nobody can tell whether the output of a watch was read.
            ids = args.get("ids") or [r["id"] for r in self.store.unread(sender["id"]) if r["delivery"] == "read"]
            rows = [self.store.incoming(sender["id"], token(ident)) for ident in dict.fromkeys(ids)]
            await asyncio.gather(*(self.acknowledge(sender, row) for row in rows))
            return {"acknowledged": [row["id"] for row in rows], "unread": len(self.store.unread(sender["id"]))}
        if op == "receipt":
            return await self.receipt(sender, token(args["id"]))
        raise MeshError("Unknown command.")

    async def ring(self, ident):
        registration = self.store.registration(ident)
        if not registration:
            return
        self.quiet[ident] = time.monotonic() + TYPE_EVERY
        member = json.loads(registration["public"])
        if standing(member):
            return
        try:
            await self.backend.notify(member["from"], registration["owner"], BELL)
        except Gone:
            self.leave(member)
        except (MeshError, OSError) as error:
            logging.warning("Could not ring: %s", error)
        else:
            self.store.rang(ident)

    def due(self):
        """The agents to ring for now."""
        now = time.monotonic()
        self.quiet = {ident: until for ident, until in self.quiet.items() if until > now}
        return [ident for ident in self.store.overdue(BELL_AFTER, BELL_AGAIN) if ident not in self.quiet]

    async def deliver(self):
        while not self.stopping.is_set():
            self.openclaw.schedule(self)
            await asyncio.gather(*map(self.ring, self.due()))
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self.stopping.wait(), 1)

    async def drain(self, worker):
        """Let a line in progress finish. Stopping between the text and Enter would strand it."""
        for task in self.arriving.values():
            task.cancel()
        self.stopping.set()
        await asyncio.wait([worker], timeout=DRAIN)

    async def probe(self, member):
        if standing(member):
            return
        registration = self.store.registration(member["id"])
        if not registration:
            return
        try:
            await self.backend.check(member["from"], registration["owner"])
        except Gone:
            self.leave(member)
        except (MeshError, OSError):
            # A temporary outage says nothing about a particular agent.
            logging.warning("Could not check an agent")

    async def check_panes(self):
        while True:
            await asyncio.gather(*(self.probe(m) for m in self.local() if not fleet.is_system(m)))
            await asyncio.sleep(15)

    async def retry_batch(self):
        await asyncio.gather(*(self.flushed(target) for target in self.store.pending_targets()))
        acks = self.store.acknowledgements()
        by_id = {m["id"]: m for m in self.local()}
        await asyncio.gather(*(self.acknowledge(by_id[row["agent"]], row) for row in acks if row["agent"] in by_id))

    async def retry(self):
        while True:
            await self.retry_batch()
            await asyncio.sleep(3)

    async def tidy(self):
        """Tidy old jobs and their logs, and tell the callers of the jobs that the last daemon lost. The first pass
        comes at once, and later ones every few minutes."""
        invoker = self.invoker
        while True:
            try:
                await invoker.housekeeping()
            except Exception:
                logging.exception("Could not tidy the interface calls")
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self.stopping.wait(), TIDY)
            if self.stopping.is_set():
                return

    async def stop_calls(self):
        """End what still runs for callers, and report it."""
        if self.running is not None:
            await self.running.shutdown()
        if self.scratch:
            self.scratch.cleanup()

    async def maintain(self):
        pruned = looked = time.monotonic()
        self.offers.touch()
        while True:
            now = time.monotonic()
            if now >= looked + 2:
                # A changed tool or config is announced to the mesh within a few seconds, with nobody asking.
                looked = now
                self.offers.touch()
            if self.departures:
                self.flush_departures(self.network.table)
            if now >= pruned + 60:
                self.store.prune()
                # Time asleep is not time unused.
                self.retire_channels(min(now - pruned, 120))
                pruned = now
            await asyncio.sleep(0.5)
