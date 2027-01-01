"""Direct Rex handoffs. The routed peer protocol can confirm a request but never start a program."""
import asyncio
import hashlib
import json
import time

from . import MeshError, new_id, token
from . import workers
from .rex import at


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, allow_nan=False).encode()).hexdigest()


class Dispatch:
    def __init__(self, directory):
        self.directory = directory
        self.tickets = {}
        self.lock = asyncio.Lock()

    async def ask(self, sender, args):
        task = workers.request(args)
        here, targets = self.directory.host, self.directory.machines.targets()
        host = task["host"]
        if host not in self.directory.network.table:
            matches = [h for h, label in targets.items() if label.casefold() == host.casefold()]
            if len(matches) == 1:
                host = task["host"] = matches[0]
        if host == here:
            return await self.perform(sender, task)
        if host not in targets or host not in self.directory.network.table:
            raise MeshError("This operation needs a linked computer with direct Rex access. Check mesh machines.")
        # Hand the brief directly to the intended Rex host. Relays see only a one-use proof of its digest.
        ticket = new_id()
        self.tickets[ticket] = (host, sender["id"], digest(task))
        try:
            return await self.directory.backend.direct(targets[host], {
                "op": "dispatch", "source": sender["id"], "ticket": ticket, "request": task})
        finally:
            self.tickets.pop(ticket, None)

    def verify(self, origin, doc):
        ticket = token(doc.get("ticket"))
        if self.tickets.get(ticket) != (origin, doc.get("source"), doc.get("digest")):
            return {"verified": False}
        del self.tickets[ticket]
        return {"verified": True}

    async def accept(self, doc, pid):
        """Only the Rex server can open a direct forwarded socket. Never accept this as a peer operation."""
        directory = self.directory
        status = await directory.backend.run("api", "call", "server.status")
        if not pid or pid != status.get("pid"):
            raise MeshError("Remote dispatch needs a direct Rex forward.")
        sender = directory.registered(token(doc.get("source")))
        task = workers.request(doc["request"])
        if not sender or sender["host"] == directory.host or task["host"] != directory.host:
            raise MeshError("The destination or caller registration changed. Check mesh machines and mesh list.")
        reply = await directory.network.call(sender["host"], {
            "op": "verify-dispatch", "ticket": token(doc.get("ticket")), "source": sender["id"], "digest": digest(task)})
        if reply.get("verified") is not True:
            raise MeshError("This request could not be verified with the sender.")
        return await self.perform(sender, task)

    async def perform(self, sender, task):
        if task["op"] == "inspect":
            try:
                return await asyncio.wait_for(workers.inspect(self.directory), 12)
            except asyncio.TimeoutError:
                raise MeshError("Rex inspection timed out. Check mesh list and mesh status.") from None
        async with self.lock:
            return await self.spawn(sender, task)

    def result(self, record):
        response = dict(record["result"])
        block = response.get("block_id")
        if block:
            worker = next((m for m in self.directory.local() if m["from"] == "rex:" + block), None)
            if worker:
                response.update(status="joined", address=worker["address"])
        return response

    async def spawn(self, sender, task):
        directory, store = self.directory, self.directory.store
        fingerprint = digest({**task, "dry_run": False})
        ident = digest([sender["id"], task["id"] or fingerprint])[:32]
        prior = store.launch_record(ident)
        if prior:
            if prior["digest"] != fingerprint:
                raise MeshError("That ID belongs to another request. Use the original brief or choose a new ID.")
            return self.result(prior)
        folder, project, program = workers.prepare(task, local=sender["host"] == directory.host)
        label, _ = workers.names(task)
        for member in directory.members.values():
            if (member["workspace"] == task["workspace"] and member["role"].lower() == task["role"]
                    and member["from"].startswith("rex:")):
                raise MeshError(f"{member['address']} already has that role. Send the handoff through Mesh.")
        # Cover the interval between a launch and its registration, also across a daemon restart.
        if any(r["result"]["label"] == label and r["at"] > time.time() - 120 for r in store.launches()):
            raise MeshError("A launch for this role is already pending. Inspect the host before starting another.")
        session = await workers.destination(directory.backend, task)
        base = {"host": directory.host, "workspace": task["workspace"], "harness": task["harness"],
                "label": label, "id": ident, "project": project}
        if task["dry_run"]:
            return {**base, "status": "ready"}
        # Commit before the first mutating Rex request. A lost reply can never authorize a second launch.
        record = {"at": time.time(), "digest": fingerprint, "brief": task["brief"], "from": sender["address"],
                  "result": {**base, "status": "uncertain"}}
        store.save_launch(ident, record)
        try:
            created = await workers.launch(directory.backend, session, task, folder, program, ident)
        except (MeshError, OSError, KeyError, TypeError, IndexError):
            return self.result(record)
        record["result"].update(**created, status="created")
        store.save_launch(ident, record)
        try:
            block = created["block_id"]
            await directory.backend.run("block", "rename", "-s", created["session_id"], block, label, parse=False)
            state = await directory.backend.run("block", "call", *at(block), "process")
            if state.get("last_exit") is not None:
                record["result"].update(status="exited", error="Worker exited during startup. Inspect its Rex tab.")
        except (MeshError, OSError):
            record["result"]["warning"] = "Could not verify the new pane. Inspect it before retrying."
        store.save_launch(ident, record)
        return self.result(record)

    def brief(self, member, ident):
        store = self.directory.store
        record = store.launch_record(token(ident))
        if not record or record["at"] < time.time() - 86400:
            raise MeshError("The brief is missing or expired.")
        if (member["from"] != "rex:" + record["result"].get("block_id", "") or
                record.get("recipient", member["id"]) != member["id"]):
            raise MeshError("This brief belongs to another agent.")
        record["recipient"] = member["id"]
        store.save_launch(ident, record)
        return {"from": record["from"], "brief": record["brief"], "workspace": record["result"]["workspace"]}
