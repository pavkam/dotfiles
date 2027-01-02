"""Interface calls as messages (docs/mesh-interfaces.md, "Calls are messages").

A call and its reply are messages of kind `call` and `reply` on the ordinary message path: they have an ID, are stored
and retried until the next hop has them, cross any number of computers, and show in the Traffic tab. They are sent to
and from the system member `call@HOST`, whose daemon handles them itself. This module is both ends:

  The caller's computer    ask()      a command wants a call made: write it down, send it, wait or not
                           reply_in() the reply arrives: to the command that waits, else to the inbox or the table
                           lost()     a call that a restart cut short is reported by the destination's invoker
  The destination          incoming() a call message arrives: serve() it in the background
                           serve()    run through the invoker, send the reply to the sender of the message

What a computer knows about the calls it sent is the table `asked` of the store. It keeps the replies for
`mesh call --result`. A call ID is the only handle: whoever has it may ask for the call's status or cancel it.
"""
import asyncio
import hashlib
import json
import logging
import time

from . import MeshError, Refused, Unreachable, new_id
from . import content, interfaces, notice
from .invoke import ID

# After its own timeout a method gets this much longer, for the way there and the way back.
SLACK = 30
DEFAULT_TIMEOUT = 60
# How long a command waits for the answer to a question about a call (status, cancel).
ASKING = 60
# The biggest reply: the status of a call with its whole log is cut to this.
LOG_ROOM = 200 * 1024
# A reply waits this long for its caller to be known again: two minutes.
REPLY_TRIES, REPLY_PAUSE = 60, 2.0
# Calls that are run at once. More are told to try again, like any message for a busy computer.
MAX_SERVING = 64
GONE = "No such call."
CLOSED = object()


def claim_of(who):
    """How the message names the caller: an address, or the user."""
    return {"human": True} if interfaces.is_human(who) else {"address": interfaces.caller_key(who)}


def request_digest(request):
    """What tells a repeat of a request from another one with the same ID."""
    return hashlib.sha256(json.dumps(request, sort_keys=True, allow_nan=False).encode()).hexdigest()


def failure(call, code, message, interface="", method="", seconds=0):
    return {"call": call, "interface": interface, "method": method, "ok": False,
            "error": {"code": code, "message": message}, "seconds": seconds}


class Calls:
    def __init__(self, directory):
        self.directory = directory
        # The commands that wait for a reply, by (caller, call): each is a future that gets the reply.
        self.waiters = {}
        # The calls that this computer is serving, so that a message that arrives twice is served once.
        self.serving = set()
        self.tasks = set()

    @property
    def store(self):
        return self.directory.store

    # --- the caller's computer ------------------------------------------------------------------------------

    async def request(self, args, who, member, reader=None):
        """The commands about calls: call, call_status, call_cancel (they wait for the reply) and call_result."""
        op, key = args["op"], interfaces.caller_key(who)
        if op == "call_result":
            return self.result(key, args)
        if op == "call":
            return await self.ask(key, who, member, args, reader)
        row = self.found(key, args.get("id"))
        if not row or row["action"] != "call":
            raise Refused(GONE)
        request = {"action": "status" if op == "call_status" else "cancel", "id": new_id(), "caller": claim_of(who),
                   "target": row["id"]}
        if op == "call_status" and args.get("logs"):
            request["logs"] = True
        return await self.send(key, who, member, row["host"], request, row["interface"], row["method"], "", ASKING,
                               bool(args.get("async")), reader)

    async def ask(self, key, who, member, args, reader):
        """A call: to another computer, or to this one. Returns the reply, or after --async the call that was sent."""
        directory = self.directory
        interface, method = args.get("interface"), args.get("method")
        params = {} if args.get("params") is None else args["params"]
        host = directory.host_key(args["host"])
        user_id = args.get("id")
        if user_id is not None and not (isinstance(user_id, str) and ID.fullmatch(user_id)):
            raise Refused("Invalid call ID. Use up to 63 letters, digits, dots, - or _.")
        request = {"action": "call", "id": new_id(), "caller": claim_of(who), "interface": interface, "method": method,
                   "params": params}
        if args.get("dry_run"):
            request["dry_run"] = True
        timeout = args.get("timeout")
        if timeout is not None and (isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not 0 <= timeout <= 86400):
            raise Refused("--timeout is a number of seconds up to 86400.")
        if timeout is None:
            known = directory.offers.method_timeout(host, interface, method)
            timeout = (known if known is not None else DEFAULT_TIMEOUT) + SLACK
        return await self.send(key, who, member, host, request, interface, method, user_id, timeout,
                               bool(args.get("async")), reader)

    async def send(self, key, who, member, host, request, interface, method, user_id, timeout, unblocked, reader):
        """Write the request down, send it, and wait for the reply unless told not to. The same --id again with the
        same request is the same call: it waits for, or returns, the reply of the first."""
        directory, store = self.directory, self.store
        request = content.validate({"call": request})["call"]
        finger = request_digest({k: v for k, v in request.items() if k not in ("id",)} | {"host": host})
        row = store.asked_key(key, user_id) if user_id else None
        if row and row["finger"] != finger:
            raise Refused("That call ID belongs to another request. Repeat it with the same arguments, or use a new ID.")
        if row:
            ident = row["id"]
        else:
            ident = request["id"]
            if host not in directory.network.table:
                return failure(ident, "unavailable", f"{host} is offline, or not known to this computer. See mesh interfaces.",
                               interface, method)
            target = directory.members.get(f"call@{host}")
            if target is None or target["host"] != host:
                return failure(ident, "unavailable", f"{host} offers no interfaces yet. See mesh interfaces.", interface, method)
            source = member or directory.register_system(notice.member(directory.host))
            message = directory.pair(source, target, "mail", id=notice.request_id(ident, key),
                                     message=notice.request_text(request), content={"call": request})
            store.asked_add(key, ident, (member or {}).get("id", ""), host, request["action"], request.get("target", ""),
                            interface or "", method or "", finger, user_id)
            # A command that waits is registered before the request leaves, so that no reply can pass it by.
            future = None if unblocked else self.watch(key, ident)
            store.queue_once(message)
            directory.flushed(target["id"])
            if unblocked:
                return {"call": ident, "status": "sent"}
            return await self.wait(key, ident, future, timeout, reader)
        if unblocked:
            return {"call": ident, "status": "sent"}
        return await self.wait(key, ident, self.watch(key, ident), timeout, reader)

    def watch(self, key, ident):
        """A future for the reply, registered before the request leaves, so that no reply can pass it by."""
        future = asyncio.get_running_loop().create_future()
        self.waiters.setdefault((key, ident), []).append(future)
        return future

    def outcome(self, key, ident):
        """The reply to a call that this computer sent, as far as it is known: the reply itself, or the failure of its
        message. None while there is neither."""
        row = self.store.asked_get(key, ident)
        if row and row["reply"]:
            return json.loads(row["reply"])
        state = self.store.sent_state(notice.request_id(ident, key)) if row else None
        if state and state[0] == "failed":
            reply = failure(ident, "undeliverable", (state[1] or "The request was not delivered.")[:300],
                            row["interface"], row["method"])
            self.store.asked_reply(key, ident, reply, "failed")
            return reply
        return None

    async def wait(self, key, ident, future, timeout, reader):
        """Until the reply, or until the timeout, or until the command that waits is gone (then nothing is printed and
        the reply will come as mail)."""
        closed = asyncio.ensure_future(reader.read()) if reader is not None else None
        end = time.monotonic() + timeout
        try:
            while True:
                reply = self.outcome(key, ident)
                if reply:
                    return reply
                left = end - time.monotonic()
                if left <= 0:
                    return {"call": ident, "status": "waiting",
                            "message": "Still waiting. The reply will arrive as a message, and mesh call --result shows it."}
                watchers = {future} | ({closed} if closed else set())
                done, _ = await asyncio.wait(watchers, timeout=min(left, 1.0), return_when=asyncio.FIRST_COMPLETED)
                if closed in done:
                    return CLOSED
        finally:
            self.unwatch(key, ident, future)
            if closed:
                closed.cancel()

    def unwatch(self, key, ident, future):
        found = self.waiters.get((key, ident), [])
        if future in found:
            found.remove(future)
        if not found:
            self.waiters.pop((key, ident), None)

    def result(self, key, args):
        """mesh call --result: the reply, when it has come."""
        row = self.found(key, args.get("id"))
        if not row:
            raise Refused(GONE)
        return self.outcome(row["who"], row["id"]) or {"call": row["id"], "status": "waiting"}

    def found(self, key, ident):
        """A call by its ID, or by the --id that this caller made it with."""
        if not isinstance(ident, str):
            return None
        return self.store.asked_find(ident) or self.store.asked_key(key, ident)

    def reply_in(self, origin, source, target, ident, reply):
        """A reply arrives for a call that this computer sent. The command that waits gets it. Otherwise an agent finds
        it in its inbox, as a message from call@HOST, and the user finds it with mesh call --result."""
        directory = self.directory
        if not notice.is_system(source) or source["host"] != origin:
            raise MeshError("Only the system member of a computer answers its calls.")
        human = notice.is_system(target)
        key = interfaces.caller_key({"human": True} if human else {"address": target["address"]})
        row = self.store.asked_get(key, reply["call"])
        if not row or row["host"] != origin:
            raise MeshError(GONE)
        if not self.store.asked_reply(key, reply["call"], reply):
            return {"status": "received"}
        waiting = [f for f in self.waiters.get((key, reply["call"]), ()) if not f.done()]
        for future in waiting:
            future.set_result(reply)
        if not waiting and not human:
            shown = {"reply": reply}
            if content.CALL_ID.fullmatch(reply["call"]):
                shown["reply_to"] = reply["call"]
            directory.put(target, source, notice.reply_text(reply, origin), ident, None, shown)
        return {"status": "received"}

    # --- the destination ------------------------------------------------------------------------------------

    def incoming(self, origin, source, doc, ident, request):
        """A call message arrives. Its sender is the caller, and the reply goes back to it."""
        if notice.is_system(source):
            who = {"human": True, "host": origin}
        else:
            who = {"address": source["address"], "agent": source["agent"], "host": origin}
        key = interfaces.caller_key(who)
        token = (key, request["id"])
        if token not in self.serving:
            if len(self.serving) >= MAX_SERVING:
                raise Unreachable("This computer is busy with calls. Try again in a moment.")
            self.serving.add(token)
            task = asyncio.ensure_future(self.serve(who, key, request, token))
            self.tasks.add(task)
            task.add_done_callback(self.tasks.discard)
        return {"status": "received"}

    async def serve(self, who, key, request, token):
        reply = None
        try:
            reply = await self.decide(who, request)
        except asyncio.CancelledError:
            raise
        except Exception:
            logging.exception("mesh call failed")
            reply = failure(request["id"], "failed", "Internal error. Check the mesh log.", request.get("interface", ""),
                            request.get("method", ""))
        finally:
            self.serving.discard(token)
        # A daemon that stops leaves its calls to the next start, which reports them lost.
        if reply is not None and not self.stopping(reply):
            await self.send_reply(who, key, reply)

    def stopping(self, reply):
        running = self.directory.running
        return bool(running and running.closing and not reply.get("ok") and (reply.get("error") or {}).get("code") == "lost")

    async def decide(self, who, request):
        directory = self.directory
        await directory.offers.ensure()
        invoker = directory.invoker
        action = request["action"]
        try:
            if action == "call":
                return await self.run(invoker, who, request)
            if action == "status":
                found = invoker.status(request["target"], bool(request.get("logs")))
                return self.answer(request, "status", self.fit(found))
            found = await invoker.cancel(request["target"])
            return self.answer(request, "cancel", found)
        except Refused as error:
            return failure(request["id"], "refused", str(error), request.get("interface", ""), request.get("method", ""))

    async def run(self, invoker, who, request):
        ack = invoker.accept(who, request["interface"], request["method"], request.get("params"), request["id"],
                             bool(request.get("dry_run")))
        if ack["status"] in ("refused", "finished"):
            return ack["reply"]
        if ack["status"] == "ready":
            ready = {"status": "ready", "params": ack["params"], "timeout": ack["timeout"]}
            return {"call": request["id"], "interface": ack["interface"], "method": ack["method"], "ok": True, "result": ready,
                    "seconds": 0}
        return await invoker.wait(who, ack["call"])

    @staticmethod
    def answer(request, what, found):
        return {"call": request["id"], "interface": "", "method": what, "ok": True, "result": found, "seconds": 0}

    @staticmethod
    def fit(found):
        """The status of a call, with a log that fits into a reply."""
        if isinstance(found.get("log"), str) and len(found["log"]) > LOG_ROOM:
            found = {**found, "log": found["log"][-LOG_ROOM:], "log_truncated": True}
        return found

    async def send_reply(self, who, key, reply):
        """The reply goes to the caller's computer as a message, stored and retried until it has it."""
        directory = self.directory
        try:
            shown = content.validate({"reply": reply})
        except MeshError:
            reply = failure(reply.get("call", ""), "result_too_large", "The reply is too large to send.")
            shown = content.validate({"reply": reply})
        wanted = f"call@{who['host']}" if who.get("human") else who.get("address")
        # The caller may be out of sight for a moment: a route that flaps, or a daemon that just started.
        for _ in range(REPLY_TRIES):
            target = directory.members.get(wanted)
            if target and target["host"] == who.get("host"):
                break
            await asyncio.sleep(REPLY_PAUSE)
        else:
            logging.warning("The caller of a call is gone: no reply for %s", reply.get("call"))
            return
        source = directory.register_system(notice.member(directory.host))
        message = directory.pair(source, target, "mail", id=notice.reply_id(reply["call"], key),
                                 message=notice.reply_text(reply, directory.host), content=shown)
        if self.store.queue_once(message):
            directory.flushed(target["id"])

    async def lost(self, who, reply):
        """The invoker's report of a call that a restart cut short. The caller is told as for any reply."""
        key = interfaces.caller_key(who)
        target = {"human": True, "host": who.get("host")} if who.get("human") else {"address": who.get("address"),
                                                                                      "host": who.get("host")}
        await self.send_reply(target, key, reply)
