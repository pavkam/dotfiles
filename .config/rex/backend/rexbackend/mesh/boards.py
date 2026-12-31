"""Task boards between computers. Mesh checks which computer asks and passes the request on. The tasks backend does the rest."""
import asyncio
import hashlib
import json
import sys
import time

from . import COMMAND, MAX_FRAME, UNKNOWN, MeshError, Unreachable, encode, message_text, name, new_id, text, token
from .rex import UUID, matching

# A peer gives up on a reply after 12 seconds, and Rex on the whole action after 16.
ANSWER = 9
PATIENCE = 14
# A change that takes longer than one reply may still finish. Asking again with the same ID gets its result.
RUN = 60
KEEP = 30
# A command waits 35 seconds for a daemon to stop.
DRAIN = 20
MOST = 64
BUSY = "Too many board requests on this computer."
LIMIT = "Too many notices for this agent. They stay on the board."
# The most notices for one agent in this many seconds.
NOTICES, PER = 10, 300


class Boards:
    def __init__(self, directory):
        self.directory = directory
        self.asked = {}
        self.running = 0
        self.closing = False
        self.told = {}

    async def ask(self, host, request, patience=PATIENCE):
        """Send one request to the computer that holds the board. Says whether it can have changed something."""
        network = self.directory.network
        if host not in network.table:
            return {"away": f"No route to {host}. Check mesh routes."}
        doc, deadline = {"op": "board", "id": new_id(), "request": request}, time.monotonic() + patience
        # Once a try got lost, a later one that was refused proves nothing.
        busy = lost = False
        while (left := deadline - time.monotonic()) > 0:
            try:
                return await asyncio.wait_for(network.call(host, doc), left)
            except asyncio.TimeoutError:
                lost = True
                break
            except Unreachable:
                lost = True
                await asyncio.sleep(0.5)
            except MeshError as error:
                if str(error) == BUSY:
                    busy = True
                    await asyncio.sleep(0.5)
                    continue
                if str(error) != UNKNOWN:
                    raise
                return {"away": f"{host} runs an earlier release of Mesh. Update it there and restart its mesh."}
        return {"away": f"{host} has too many board requests now."} if busy and not lost else {"lost": f"{host} did not answer in time."}

    async def answer(self, origin, doc):
        """What another computer gets. A repeated request joins the first, so a lost reply never changes a board twice."""
        key, request = (origin, token(doc["id"])), doc["request"]
        if not isinstance(request, dict):
            raise MeshError("Invalid board request.")
        task = self.asked.get(key)
        if not task:
            if self.closing or self.running >= MOST:
                raise MeshError(BUSY)
            task = self.asked[key] = asyncio.create_task(self.run(origin, request))
            task.add_done_callback(lambda _: asyncio.get_running_loop().call_later(KEEP, self.asked.pop, key, None))
        await asyncio.wait([task], timeout=ANSWER)
        if not task.done():
            raise Unreachable("The board is still busy with this request.")
        return {"reply": task.result()}

    async def drain(self):
        """Finish what runs, so that a restart neither loses an answer nor leaves a change that is then sent again."""
        self.closing = True
        if tasks := [task for task in self.asked.values() if not task.done()]:
            await asyncio.wait(tasks, timeout=DRAIN)
            # Whoever was told that it is still busy asks again within a second.
            await asyncio.sleep(1)

    async def run(self, origin, request):
        self.running += 1
        try:
            process = await asyncio.create_subprocess_exec(
                sys.executable, COMMAND[0], "tasks", "--mesh", origin, stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
            try:
                raw, _ = await asyncio.wait_for(process.communicate(encode(request)), RUN)
            except asyncio.TimeoutError:
                process.kill()
                await process.wait()
                return {"error": "The board took too long. Check it before you repeat a change."}
            # The reply travels inside the frames of every link on its way.
            if len(raw) > MAX_FRAME - 4096:
                return {"error": "The reply is too large for mesh. Ask for less with limit."}
            reply = json.loads(raw)
            return reply if isinstance(reply, dict) else {"error": "Invalid reply from the board."}
        except (MeshError, OSError, ValueError) as error:
            return {"error": f"Could not run the board request: {error}"}
        finally:
            self.running -= 1

    async def tell(self, host, block, message, ident):
        """Put a notice of a board on this computer into an agent's mailbox, on whichever computer it runs. The board
        keeps the ID when it tries again, so the mailbox drops what it already has."""
        doc = {"op": "notice", "id": token(ident), "block": block, "message": message_text(message)}
        try:
            return await self.directory.network.call(host, doc)
        except Unreachable as error:
            return {"status": "away", "error": str(error)}

    def notice(self, origin, doc):
        """A computer speaks only for its own board, and never as an agent."""
        endpoint = "rex:" + text(doc["block"], "block", 128)
        member = next((m for m in self.directory.local() if m["from"] == endpoint), None)
        if not member:
            raise MeshError("No agent in this pane is on the mesh.")
        return self._deliver(origin, member, doc)

    def notice_if(self, doc):
        """Only the local command may pin a notice to a particular registration."""
        if set(doc) != {"op", "host", "block", "target", "role", "workspace", "id", "message"}:
            raise MeshError("Invalid conditional notice.")
        host = self.directory.host
        if doc["host"] != host or not matching("block:" + UUID, doc["block"]):
            raise MeshError("Use a local Rex block for a conditional notice.")
        expected = {"host": host, "from": "rex:" + doc["block"], "id": token(doc["target"]),
                    "role": text(doc["role"], "role", 64), "workspace": text(doc["workspace"], "workspace", 128)}
        # The daemon owns the store. Do not yield or resolve the pane again before inserting.
        matches = [m for m in self.directory.local() if m["id"] == expected["id"] or m["from"] == expected["from"]
                   or (m["role"], m["workspace"]) == (expected["role"], expected["workspace"])]
        if len(matches) != 1 or any(matches[0][k] != v for k, v in expected.items()):
            raise MeshError("The local registration changed or is ambiguous.")
        return self._deliver(host, matches[0], doc, allow_replay=True)

    def _deliver(self, origin, member, doc, *, allow_replay=False):
        now = time.monotonic()
        self.told = {ident: recent for ident, times in self.told.items() if (recent := [t for t in times if t > now - PER])}
        times = self.told.setdefault(member["id"], [])
        if len(times) >= NOTICES:
            if not allow_replay:
                raise MeshError(LIMIT)
            # A lost reply for the last allowed notice can still be recovered.
            # put checks that the existing message and sender agree.
            try:
                self.directory.store.incoming(member["id"], token(doc["id"]))
            except MeshError:
                raise MeshError(LIMIT) from None
        address = f"project@{name(origin, 'host')}"
        source = {"address": address, "id": hashlib.sha256(address.encode()).hexdigest()[:32]}
        if self.directory.put(member, source, message_text(doc["message"]), token(doc["id"])):
            times.append(now)
        return {"status": "received"}
