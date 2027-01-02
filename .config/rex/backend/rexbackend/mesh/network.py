"""One duplex stream per neighbour, with path-vector advertisements and routed RPCs.

Only the dialler asks the backend for a stream. Both ends can originate requests. Replies travel
back on the request's streams, even during a route change. A neighbour sends
its *whole* current table when it changes, so omission withdraws a route.
"""
import asyncio
import contextlib
import logging
import time

from . import MAX_FRAME, MAX_HOPS, MeshError, Unreachable, destinations, encode, name, new_id, read_frame, token
from .offers import announcement

HEARTBEAT = 15
RPC_TIMEOUT = 12
DISCOVER = 60
# The interfaces that computers announce travel in the table. A frame carries at most this much of them: a computer
# beyond the budget is left out of that frame, and its neighbours keep what they know.
OFFER_BUDGET = 8 * 1024 * 1024


def path_of(value):
    if not isinstance(value, list) or not 1 <= len(value) <= MAX_HOPS + 1:
        raise MeshError("Invalid route length.")
    path = tuple(name(h, "host") for h in value)
    if len(set(path)) != len(path):
        raise MeshError("Route contains a loop.")
    return path


class Link:
    def __init__(self, network, reader, writer, dial=""):
        self.network = network
        self.reader = reader
        self.writer = writer
        self.dial = dial
        self.peer = ""
        self.frame_limit = 1024 * 1024  # Until the handshake says what the peer reads.
        self.node = ""
        self.table = {}
        # What this neighbour announced last, by computer: its registry of interfaces, as far as it knows it.
        self.offered = {}
        self.pending = {}
        self.requests = set()
        self.announced = self.confirmed = self.applied = 0
        self.last_progress = time.monotonic()

    def advertise(self, retry=False):
        # Split horizon, including the rest of the path, prevents stale routes
        # from circulating after a partition. Sequence numbers are per stream.
        if self.announced == self.confirmed:
            self.last_progress = time.monotonic()
        if not retry:
            self.announced += 1
        routes, budget = [], OFFER_BUDGET
        for p, members in self.network.table.values():
            if self.peer in p:
                continue
            route = {"path": p, "members": members}
            found = self.network.offers.get(p[-1])
            if found and found["size"] <= budget:
                budget -= found["size"]
                route["interfaces"] = {"revision": found["revision"], "interfaces": found["interfaces"]}
            routes.append(route)
        try:
            self.send({"type": "table", "revision": self.announced, "routes": routes})
        except (MeshError, OSError):
            self.close()

    def heartbeat(self):
        if self.announced == self.confirmed:
            self.send({"type": "ping"})
        elif time.monotonic() - self.last_progress >= 3 * HEARTBEAT:
            self.close()
        else:
            self.advertise(retry=True)

    def send(self, data):
        if self.writer.is_closing() or self.writer.transport.get_write_buffer_size() > MAX_FRAME * 2:
            self.close()
            raise Unreachable(f"Lost connection to {self.peer or self.dial}.")
        raw = encode(data)
        if len(raw) > self.frame_limit:
            raise MeshError("This link cannot carry the attachment.")
        self.writer.write(raw)

    def close(self):
        self.writer.close()
        for future in self.pending.values():
            if not future.done():
                future.set_exception(Unreachable(f"Connection to {self.peer} closed."))

    async def request(self, path, body):
        ident = new_id()
        future = self.pending[ident] = asyncio.get_running_loop().create_future()
        try:
            self.send({"type": "request", "id": ident, "path": path, "body": body})
            return await asyncio.wait_for(future, RPC_TIMEOUT)
        except (OSError, asyncio.TimeoutError):
            raise Unreachable(f"No receipt from {path[-1]}.") from None
        finally:
            del self.pending[ident]

    async def answer(self, ident, path, body):
        reply = {"type": "reply", "id": ident}
        try:
            reply["result"] = await self.network.forward(path, body)
        except Unreachable as error:
            reply.update(error=str(error), retry=True)
        except MeshError as error:
            reply["error"] = str(error)
        except Exception:
            logging.exception("Request failed")
            reply["error"] = "Could not handle this mesh request."
        with contextlib.suppress(MeshError, OSError):
            self.send(reply)

    def receive(self, data):
        kind = data.get("type")
        if kind == "ping":
            return
        if kind in ("table", "table_ack"):
            revision = data["revision"]
            if type(revision) is not int or revision < 1:
                raise MeshError("Invalid roster revision.")
            if kind == "table_ack":
                if revision > self.announced:
                    raise MeshError("Unknown roster revision.")
                if revision > self.confirmed:
                    self.confirmed = revision
                    self.last_progress = time.monotonic()
                return
            if revision == self.applied + 1:
                self.table = self.network.read_table(self.peer, data["routes"])
                self.offered = self.network.read_offers(data["routes"])
                self.network.refresh()
                self.applied = revision
            elif revision != self.applied:
                raise MeshError("Out-of-order roster revision.")
            # Acknowledge only after the local roster and presence mailboxes
            # have changed. Replays confirm the same snapshot without notifying twice.
            self.send({"type": "table_ack", "revision": revision})
            return
        ident = token(data["id"])
        if kind == "reply":
            future = self.pending.get(ident)
            if future and not future.done():
                if "error" in data:
                    error = Unreachable if data.get("retry") else MeshError
                    message = "".join(c for c in str(data["error"])[:512] if c.isprintable())
                    future.set_exception(error(message or "The peer rejected the request."))
                elif not isinstance(data.get("result"), dict):
                    future.set_exception(Unreachable("Invalid reply from the peer."))
                else:
                    future.set_result(data["result"])
            return
        if kind != "request" or not isinstance(data["body"], dict):
            raise MeshError("Invalid mesh request.")
        if len(self.requests) >= 128:
            self.send({"type": "reply", "id": ident, "retry": True, "error": "Mesh route busy."})
            return
        path = path_of(data["path"])
        if self.network.host not in path or path.index(self.network.host) != path.index(self.peer) + 1:
            raise MeshError("Unexpected previous hop.")
        # Keep reading both directions while a downstream host or Rex is busy.
        task = asyncio.create_task(self.answer(ident, path, data["body"]))
        self.requests.add(task)
        task.add_done_callback(self.requests.discard)

    async def run(self):
        net = self.network
        nonce = new_id() if self.dial else ""
        try:
            self.send({"mesh": 1, "max_frame": MAX_FRAME, "host": net.host, "nonce": nonce, "node": net.directory.store.node()})
            hello = await asyncio.wait_for(read_frame(self.reader), 10)
            if hello.get("mesh") != 1 or bool(hello["nonce"]) == bool(nonce) or type(hello.get("max_frame")) is not int:
                raise MeshError("Incompatible mesh handshake.")
            self.frame_limit = min(MAX_FRAME, hello["max_frame"])
            self.peer = name(hello["host"], "peer")
            if self.peer == net.host:
                raise MeshError(f"Both endpoints are called {net.host}. Set mesh.host in config.yaml on one of them.")
            if self.dial:
                net.learned[self.dial] = self.peer
                net.errors.pop(self.dial, None)
            # Both hosts rank the *same* initiator and nonce. A losing reader
            # must never remove the winner in its finally block.
            self.rank = (net.host, nonce) if nonce else (self.peer, token(hello["nonce"]))
            self.node = str(hello.get("node", ""))
            old = net.links.get(self.peer)
            if old and old.node and self.node and old.node != self.node:
                net.errors[self.peer] = (f"Another computer is also called {self.peer}. Set mesh.host "
                                         "in config.yaml on one of them.")
                raise MeshError(net.errors[self.peer])
            if old:
                if old.rank <= self.rank:
                    return
                self.table, self.offered = old.table, old.offered
                old.close()
            net.links[self.peer] = self
            self.advertise()
            while net.links.get(self.peer) is self:
                data = await asyncio.wait_for(read_frame(self.reader), 3 * HEARTBEAT)
                if net.links.get(self.peer) is self:
                    self.receive(data)
        finally:
            self.close()
            if net.links.get(self.peer) is self:
                del net.links[self.peer]
                net.refresh()


class Network:
    def __init__(self, host, directory):
        self.host = host
        self.directory = directory
        self.links = {}
        self.table = {}
        self.learned = {}
        self.errors = {}
        self.diallers = {}
        # The registry of interfaces, by computer: the newest announcement known, also of a computer that went away.
        # Each is {"revision", "interfaces", "size"}. Whether the computer is online is whether it is in the table.
        self.offers = {}
        self.refresh()

    def read_table(self, peer, entries):
        result = {}
        for entry in entries:
            path = path_of(entry["path"])
            if path[0] != peer or path[-1] in result:
                raise MeshError("Inconsistent route advertisement.")
            if self.host in path or len(path) > MAX_HOPS:
                continue
            members = [self.directory.validate(member, path[-1]) for member in entry["members"]]
            result[path[-1]] = ((self.host,) + path, members)
        if peer not in result:
            raise MeshError("Peer did not advertise itself.")
        return result

    def read_offers(self, entries):
        """The announcements of interfaces in a table, each for the computer at the end of its route and for no other.
        One that is not valid is dropped: raising would close the link and hide every agent behind it."""
        found = {}
        for entry in entries:
            path = path_of(entry["path"])
            if self.host in path or "interfaces" not in entry:
                continue
            with contextlib.suppress(MeshError, KeyError, TypeError, ValueError, RecursionError):
                found[path[-1]] = announcement(entry["interfaces"])
        return found

    def merge_offers(self):
        """Take the newest announcement of each computer from the neighbours. Returns whether the registry changed."""
        changed = False
        for link in self.links.values():
            for host, found in link.offered.items():
                known = self.offers.get(host)
                if host != self.host and (not known or found["revision"] > known["revision"]):
                    self.offers[host] = found
                    changed = True
        return changed

    def announce(self, revision, interfaces):
        """This computer's own interfaces, as others may see them. Every computer learns of them within seconds."""
        self.offers[self.host] = announcement({"revision": revision, "interfaces": interfaces})
        self.advertise()

    def accept_offer(self, host, found):
        """What a computer itself said when asked. It repairs the registry, also where its revision went back."""
        if host != self.host:
            self.offers[host] = found
            self.advertise()

    def advertise(self):
        for link in self.links.values():
            link.advertise()

    def refresh(self):
        table = {self.host: ((self.host,), self.directory.local())}
        for link in self.links.values():
            for dest, (path, members) in link.table.items():
                current = table.get(dest)
                if not current or (len(path), path) < (len(current[0]), current[0]):
                    table[dest] = (path, members)
        moved = self.merge_offers()
        if table != self.table or moved:
            if table != self.table:
                self.table = table
                self.directory.update([m for _, rows in table.values() for m in rows], table)
            self.advertise()

    async def forward(self, path, body):
        if self.host == path[-1]:
            return await self.directory.receive(path[0], body, len(path))
        link = self.links.get(path[path.index(self.host) + 1])
        if not link:
            raise Unreachable(f"Route to {path[-1]} changed.")
        return await link.request(path, body)

    async def call(self, host, body):
        if host not in self.table:
            raise Unreachable(f"No route to {host}.")
        return await self.forward(self.table[host][0], body)

    async def direct(self, host, body):
        """A request that only the link to this very computer carries, never a relay."""
        link = self.links.get(host)
        if not link:
            raise Unreachable(f"No direct link to {host}.")
        return await link.request((self.host, host), body)

    def status(self):
        return {"host": self.host, "links": {h: "outbound" if link.dial else "inbound"
                                              for h, link in self.links.items()},
                "roster_acks": {h: link.confirmed == link.announced for h, link in self.links.items()},
                "routes": {h: path for h, (path, _) in self.table.items()}, "errors": dict(self.errors)}

    async def heartbeat(self):
        while True:
            await asyncio.sleep(HEARTBEAT)
            for link in self.links.values():
                with contextlib.suppress(MeshError, OSError):
                    link.heartbeat()

    async def dial(self, peer, target):
        # Give an incoming link time to introduce itself, especially when it
        # just started this daemon. Stagger reciprocal starts by host order.
        # The handshake still arbitrates races on slow or asymmetric networks.
        await asyncio.sleep(0.25 if self.host < peer else 1)
        delay, woken, backend = 0.5, False, self.directory.backend
        while True:
            if self.learned.get(peer, peer) in self.links:
                self.errors.pop(peer, None)
                await asyncio.sleep(1)
                delay, woken = 0.5, False
                continue
            link = None
            started = time.monotonic()
            try:
                async with backend.reach(target) as (reader, writer):
                    writer.write(encode({"peer": 1}))
                    link = Link(self, reader, writer, peer)
                    await link.run()
            except (EOFError, OSError, asyncio.TimeoutError, MeshError, KeyError, TypeError, ValueError) as error:
                silent = link and not link.peer and (isinstance(error, Unreachable) or not isinstance(error, MeshError))
                if self.learned.get(peer, peer) not in self.links:
                    self.errors[peer] = (f"Mesh does not answer on {target}. Run mesh start there." if silent else
                                         str(error) if isinstance(error, MeshError) else
                                         f"Lost the link to {target}.")
                if silent and not woken:
                    with contextlib.suppress(MeshError):
                        await backend.wake(target)
                        # Once is enough. Someone may have stopped it on purpose.
                        woken = True
            if time.monotonic() - started > HEARTBEAT:
                delay = 0.5
            await asyncio.sleep(delay)
            delay = min(delay * 2, 30)

    def connect(self, wanted):
        """One dialler for each wanted host. A removed or changed host loses its link."""
        for peer, (target, task) in list(self.diallers.items()):
            if wanted.get(peer) != target:
                task.cancel()
                del self.diallers[peer]
                self.errors.pop(peer, None)
        for peer, target in wanted.items():
            if peer != self.host and peer not in self.diallers:
                self.diallers[peer] = (target, asyncio.create_task(self.dial(peer, target)))

    async def discover(self):
        # The Rex host list changes while the daemon runs, and may not answer yet.
        while True:
            try:
                wanted, problem = await asyncio.get_running_loop().run_in_executor(
                    None, destinations, self.directory.backend)
            except MeshError as error:
                # Keep the current links. A corrected setting is read on the next pass.
                wanted, problem = None, str(error)
            self.errors.pop("mesh.hosts", None)
            if problem:
                self.errors["mesh.hosts"] = problem
            if wanted is not None:
                self.connect(wanted)
            await asyncio.sleep(DISCOVER)

    def start(self):
        self.timer = asyncio.create_task(self.heartbeat())
        self.discovery = asyncio.create_task(self.discover())

    async def stop(self):
        for link in self.links.values():
            link.close()
        tasks = [self.timer, self.discovery, *(task for _, task in self.diallers.values())]
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
