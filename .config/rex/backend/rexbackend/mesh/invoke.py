"""Runs the methods of mesh interfaces (docs/mesh-interfaces.md) and keeps their logs, receipts and audit record.

A method runs as `TOOL --call METHOD` of the interface's command. The call goes to the tool as one JSON object on its
standard input (Method.payload); the environment holds PATH, HOME, LANG, TMPDIR, MESH_CALL, MESH_METHOD and
MESH_INTERFACE and nothing else, and the folder is an empty scratch one. The tool prints one JSON value on standard
output, and the reply follows the design's table (package() below):

  exit 0 and valid JSON            {"ok": true, "result": JSON}
  exit 0 and anything else         {"ok": false, "error": {"code": "invalid_output", "message": ...}}
  another exit and valid JSON      {"ok": false, "error": {"code": "failed", "message": the JSON's own `message` when
                                   it is a string, else "the tool failed with exit code N", "detail": JSON}, "exit": N}
  another exit and no JSON         {"ok": false, "error": {"code": "failed", "message": last line of standard error
                                   (300 characters), or the default text}, "exit": N}

More codes: refused (unknown interface or method, a caller who may not call, bad or too large parameters, a busy
method or computer, a rate limit, a call ID in use: one text, and for an unknown method and a caller who may not call
the same text), timeout, cancelled, lost (the daemon stopped during the call), result_too_large (more than 256 KiB of
output or JSON; the whole output stays in the log) and limit (killed for more than 256 MiB of output). A process
that the system ended has a negative exit and the message "the tool was ended by signal N". Every reply also has call,
interface, method and seconds, and is plain JSON. Standard error is never in a reply: it is in the log.

  Invoker(store, home, host, catalog_getter, on_lost=None)
      store           the Store of the daemon; home is MESH_HOME, where jobs/ID/log lives; host is this computer's name
      catalog_getter  a function that returns the current interfaces.Catalog, reloaded when it is stale
      on_lost         on_lost(caller, reply): called by housekeeping(), once, for a call that a crash or a clean stop
                      left running. The reply is the final one (error code lost). May be a coroutine function. Delivering
                      replies is the wiring's job: nothing is sent from here.

  accept(caller, interface, method, params=None, call_id=None, dry_run=False) -> dict   (synchronous, fast, never raises)
      Checks the rules, the parameters and the limits, writes the audit row and the receipt BEFORE anything starts, and
      starts the process as a task of the running event loop (call it from the loop). It answers at once:
        {"call": ID, "interface", "method", "status": "running", "new": True}     started just now
        {"call": ID, ..., "status": "running", "new": False}                      a repeat of a call that still runs
        {"call": ID, ..., "status": "finished", "new": False, "reply": REPLY}     a repeat of a call that ended
        {"call": ID, ..., "status": "refused", "new": False, "reply": REPLY}      the refusal, as the reply to send
        {"call": ID, ..., "ok": true, "status": "ready", "params": ..., "timeout": N}   only for dry_run: nothing started
      A repeat is the same ID from the same caller with the same interface, method and parameters (for seven days). It
      never starts a second process. The same ID with other arguments is refused. call_id None makes a fresh ID.
  await wait(caller, call_id) -> reply
      The final reply of an accepted call: waits for the end of a running one, or returns the stored reply. The wiring
      does `ack = invoker.accept(...)`, answers its request, then sends `await invoker.wait(caller, ID)` onwards as the
      reply message. A task that is cancelled while it waits does not stop the call.
  await call(caller, interface, method, params=None, call_id=None, dry_run=False) -> reply
      accept() and wait() in one: runs the method and returns the final reply (a refusal is a reply too, with ok false).
  status(caller, call_id, logs=False) -> dict   call, interface, method, status ("running", "done" or the error code),
                                                 exit, started, ended, seconds, host, the last lines of the log as
                                                 tail (or up to 1 MiB as log with logs), log_truncated, and the final
                                                 reply under "reply" once it ended
  result(caller, call_id) -> dict               the stored final reply, or {"call", "interface", "method", "status":
                                                 "running"} while the call runs (for `mesh call --result`)
  await cancel(caller, call_id) -> dict         kills the process group of a running call; its state
  calls(filters=None) -> [row]                  the audit record, oldest first: since, caller, interface, limit
  await housekeeping()                          call at start and every few minutes: retention, lost calls' on_lost
  await shutdown()                              end what runs; call when the daemon stops. Those calls stay recorded as
                                                running, so that the next start reports them lost through on_lost

status, result, cancel and wait raise Refused("No such call.") unless the caller made the call or is the user (a
human; one from another computer only where the interface lets that human call, or when the human made it). The same text
for an unknown ID. Invalid calls never raise: they are replies.

Calls, logs and receipts are kept seven days. A call that was running when the daemon went away is lost.
"""
import asyncio
import contextlib
import hashlib
import inspect
import json
import logging
import os
import re
import shutil
import signal
import time
from pathlib import Path

from . import Refused, new_id
from . import interfaces
from .interfaces import language, search_path  # noqa: F401  (the tools and the daemon share one PATH)

RESULT_MAX = 256 * 1024
PARAMS_MAX = 64 * 1024
LOG = 1024 * 1024
# The log is cut to its newest megabyte whenever it has grown to twice that.
COMPACT = 2 * LOG
MAX_OUTPUT = 256 * 1024 * 1024
REFUSALS_PER_HOUR = 200
MAX_JOBS = 16
KEEP = 7 * 86400
TERM_GRACE = 2.0
SWEEP = 0.5
STDERR = 4096
MESSAGE = 300
TAIL = 20
LINE = 500
ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}")
JOB = re.compile(r"[0-9a-f]{32}")
GONE = "No such interface or method."
NO_CALL = "No such call."


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, allow_nan=False).encode()).hexdigest()


def cut(params):
    """The parameters as the audit record keeps them: values of more than 200 characters are cut."""
    if not isinstance(params, dict):
        return "{}"
    out = {}
    for key, value in list(params.items())[:32]:
        if isinstance(value, str):
            value = value if len(value) <= 200 else value[:200] + "..."
        elif value is not None and not isinstance(value, (int, float, bool)):
            value = json.dumps(value, default=str)[:200]
        out[str(key)[:64]] = value
    return json.dumps(out, default=str)


def signal_group(pid, sig):
    with contextlib.suppress(ProcessLookupError, PermissionError):
        os.killpg(pid, sig)


def sweep_orphan(pid, argv):
    """After a crash, end the process group of a job that the old daemon started, when it is still the same program.
    Where /proc does not tell, it is left alone: a number that a stranger may have reused is never signalled."""
    if not isinstance(pid, int) or pid <= 1:
        return
    try:
        raw = Path(f"/proc/{pid}/cmdline").read_bytes()
        if raw != b"\0".join(os.fsencode(a) for a in argv) + b"\0":
            return
        if os.stat(f"/proc/{pid}").st_uid != os.getuid() or os.getpgid(pid) != pid or os.getsid(pid) != pid:
            return
    except (OSError, TypeError):
        return
    signal_group(pid, signal.SIGKILL)


def started_as(pid, argv):
    """The command line of a process that has just started, as the system shows it (a script runs under its
    interpreter), so that a restart can tell it from a stranger. The planned argv where /proc does not tell."""
    try:
        raw = Path(f"/proc/{pid}/cmdline").read_bytes()
    except OSError:
        return argv
    found = [os.fsdecode(part) for part in raw.split(b"\0")[:-1]] if raw.endswith(b"\0") else []
    return found or argv


def reject_constant(text):
    raise ValueError("The output is not valid JSON.")


class Log:
    """The output of a job on disk: at most a megabyte of the newest lines, and how much was dropped."""

    def __init__(self, path):
        self.path = path
        self.fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        self.size = self.dropped = 0
        self.broken = False

    def write(self, data):
        if self.broken:
            return
        try:
            view = memoryview(data)
            while view:
                view = view[os.write(self.fd, view):]
            self.size += len(data)
            if self.size >= COMPACT:
                self.compact()
        except OSError:
            self.broken = True

    def compact(self):
        with open(self.path, "rb") as handle:
            handle.seek(self.size - LOG)
            keep = handle.read()
        fresh = self.path.with_name("log.new")
        fd = os.open(fresh, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as handle:
            handle.write(keep)
        os.replace(fresh, self.path)
        os.close(self.fd)
        self.fd = os.open(self.path, os.O_WRONLY | os.O_APPEND)
        self.dropped += self.size - len(keep)
        self.size = len(keep)

    def close(self):
        with contextlib.suppress(OSError):
            os.close(self.fd)


class Job:
    def __init__(self, ident, cid, seq, caller, method):
        self.ident, self.cid, self.seq = ident, cid, seq
        self.caller, self.method = caller, method
        self.started = time.time()
        self.stop = asyncio.Event()
        self.reason = ""
        self.task = None
        self.log = None
        # The first RESULT_MAX + 1 bytes of standard output, and how much there was in all.
        self.out = bytearray()
        self.out_total = 0
        self.err = bytearray()
        self.total = 0


async def exit_of(proc):
    """The exit status as soon as the process ends. proc.wait() also waits for the pipes to close, and a child of
    the program that holds them would keep it waiting."""
    waiter = asyncio.ensure_future(proc.wait())
    try:
        while not waiter.done() and proc.returncode is None:
            await asyncio.wait({waiter}, timeout=0.1)
    finally:
        waiter.cancel()
    return proc.returncode


NOTHING = object()


class Outcome:
    """How a call ended, before it is packaged as a reply."""

    def __init__(self):
        self.code = None
        self.error = None
        self.detail = NOTHING
        self.value = NOTHING
        # The daemon stopped the call: the record stays, and the next start reports it lost.
        self.interrupted = False

    def fail(self, code, message):
        self.error = (code, message)


def plain(line):
    return "".join(c if c.isprintable() else "?" for c in line)


def parse(raw):
    """The JSON value that the tool printed. Raises ValueError for anything that is not one."""
    try:
        value = json.loads(raw.decode(), parse_constant=reject_constant)
        json.dumps(value, allow_nan=False, ensure_ascii=False)
    except (ValueError, RecursionError):
        raise ValueError("The output is not valid JSON.") from None
    return value


class Invoker:
    def __init__(self, store, home, host, catalog_getter, on_lost=None):
        self.store, self.host, self.catalog, self.on_lost = store, host, catalog_getter, on_lost
        self.folder = Path(home) / "jobs"
        self.folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.active = {}
        # This daemon did not start what the database says is still running. Tell those callers once housekeeping runs.
        self.lost = []
        for row in store.jobs_lost():
            sweep_orphan(row["pid"], json.loads(row["argv"] or "[]"))
            seconds = round(time.time() - row["created"], 3)
            reply = self.reply(row["cid"], row["interface"], row["method"], seconds,
                               error=("lost", "The daemon stopped during this call."))
            store.call_finish(row["seq"], "lost", None, seconds, json.dumps(reply, allow_nan=False))
            self.lost.append((json.loads(row["who"]), reply))

    @staticmethod
    def reply(call, interface, method, seconds, result=NOTHING, error=None, detail=NOTHING, code=None):
        """A final reply: plain JSON, whatever happened."""
        if error is None:
            out = {"ok": True, "result": None if result is NOTHING else result}
        else:
            out = {"ok": False, "error": {"code": error[0], "message": error[1]}}
            if detail is not NOTHING:
                out["error"]["detail"] = detail
            if code is not None:
                out["exit"] = code
        out.update(call=call, interface=interface, method=method, seconds=seconds)
        return out

    def refusal(self, who, cid, fingerprint, interface, method, raw, reason, shown=None):
        """The reply to a call that is not let through, and its audit row. reason is for the record, shown for the caller."""
        # A caller that keeps being refused cannot fill the audit: past the limit it is still refused, unrecorded.
        if self.store.refused_count(who, time.time() - 3600) < REFUSALS_PER_HOUR:
            self.store.call_add(who, cid, fingerprint, str(interface)[:64], str(method)[:64], cut(raw),
                                "refused: " + reason, status="refused")
        reply = self.reply(cid, str(interface)[:64], str(method)[:64], 0, error=("refused", shown or reason))
        return {"call": cid, "interface": reply["interface"], "method": reply["method"], "status": "refused", "new": False,
                "reply": reply}

    def accept(self, caller, interface, method, params=None, call_id=None, dry_run=False):
        who = interfaces.caller_key(caller)
        raw = {} if params is None else params
        if call_id is not None and not (isinstance(call_id, str) and ID.fullmatch(call_id)):
            return self.refusal(who, "", "", interface, method, raw, "invalid call ID",
                                "Invalid call ID. Use up to 63 letters, digits, dots, - or _.")
        cid = call_id or ("" if dry_run else new_id())
        try:
            fingerprint = digest([interface, method, raw])
        except (TypeError, ValueError):
            return self.refusal(who, cid, "", interface, method, "{}", "not JSON", "Interface, method and parameters must be JSON.")

        def refuse(reason, shown=None):
            return self.refusal(who, cid, fingerprint, interface, method, raw, reason, shown)

        catalog = self.catalog()
        try:
            found = catalog.find(interface, method)
        except interfaces.InterfaceError:
            return refuse("no such interface or method", GONE)
        verdict = catalog.allows(caller, interface, self.host)
        if verdict is not True:
            return refuse("not allowed: " + verdict, GONE)
        iface = found.interface
        if len(json.dumps(raw, default=str).encode()) > PARAMS_MAX:
            return refuse("parameters too large", f"The parameters are larger than {PARAMS_MAX // 1024} KiB.")
        if dry_run:
            try:
                shown = found.shown(found.validate(raw))
            except interfaces.InterfaceError as error:
                return refuse(f"invalid: {error}", str(error))
            self.store.call_add(who, cid, fingerprint, interface, method, cut(raw), "dry-run", status="ready")
            return {"call": cid, "interface": interface, "method": method, "ok": True, "status": "ready", "params": shown,
                    "timeout": found.timeout}
        if cid:
            row = self.store.call_find(who, cid)
            if row:
                if row["digest"] != fingerprint:
                    return refuse("call ID in use", "That call ID belongs to another request. Repeat it with the same "
                                                    "arguments, or use a new ID.")
                self.store.call_add(who, cid, fingerprint, interface, method, cut(raw), "repeat", row["job"], row["status"])
                return self.repeat(row)
        try:
            checked = found.validate(raw)
            payload = found.payload(checked, iface.vars, caller, cid)
        except interfaces.InterfaceError as error:
            return refuse(f"invalid: {error}", str(error))
        if len(self.active) >= MAX_JOBS:
            return refuse("computer busy", f"This computer is running {MAX_JOBS} calls already. Try again later.")
        running = sum(1 for j in self.active.values() if (j.method.interface.name, j.method.name) == (interface, method))
        if running >= found.max_running:
            return refuse("method busy", f"{interface}.{method} is running {running} call{'s' if running != 1 else ''} "
                                         f"already, the most it allows at once. Try again later.")
        if self.store.call_count(interface, time.time() - 3600) >= iface.limit:
            return refuse("rate limit", f"{interface} has taken {iface.limit} calls in the last hour, its limit. "
                                        "Try again later.")
        argv = [*iface.command, "--call", found.name]
        ident = new_id()
        # The record comes first: a crash from here on never lets a repeat start a second process.
        seq = self.store.call_add(who, cid, fingerprint, interface, method, cut(raw), "allowed", ident, "running")
        self.store.job_add(ident, seq, cid, who, interfaces.caller_clean(caller), interface, method, argv, True)
        job = Job(ident, cid, seq, caller, found)
        self.active[ident] = job
        job.task = asyncio.ensure_future(self.run(job, found, argv, payload))
        return {"call": cid, "interface": interface, "method": method, "status": "running", "new": True}

    def repeat(self, row):
        """What a repeated request gets: the recorded state, never a second process."""
        out = {"call": row["id"], "interface": row["interface"], "method": row["method"], "new": False}
        if row["answer"]:
            return {**out, "status": "finished", "reply": json.loads(row["answer"])}
        if row["job"] in self.active:
            return {**out, "status": "running"}
        reply = self.reply(row["id"], row["interface"], row["method"], row["seconds"] or 0,
                           error=("lost", "The daemon stopped during this call."))
        return {**out, "status": "finished", "reply": reply}

    async def call(self, caller, interface, method, params=None, call_id=None, dry_run=False):
        ack = self.accept(caller, interface, method, params, call_id, dry_run)
        if ack["status"] in ("refused", "finished"):
            return ack["reply"]
        if ack["status"] == "ready":
            return ack
        return await self.wait(caller, ack["call"])

    async def wait(self, caller, call_id):
        row, _ = self.readable(caller, call_id)
        job = self.active.get(row["job"])
        if job:
            await asyncio.wait({job.task})
            return job.task.result()
        return self.stored(row)

    def stored(self, row):
        """The final reply of a call that is not running: the recorded one."""
        if row["answer"]:
            return json.loads(row["answer"])
        return self.repeat(row).get("reply")

    async def run(self, job, method, argv, payload):
        out = Outcome()
        try:
            await self.process(job, method, argv, payload, out)
        except asyncio.CancelledError:
            out.fail("lost", "The daemon stopped during this call.")
            out.interrupted = True
        except Exception:
            logging.exception("mesh interface call failed")
            out.fail("failed", "Internal error. Check the mesh log.")
        return self.finish(job, method, out)

    async def process(self, job, method, argv, payload, out):
        folder = self.folder / job.ident
        work, scratch = folder / "work", folder / "tmp"
        for path in (folder, work, scratch):
            path.mkdir(mode=0o700, exist_ok=True)
        job.log = Log(folder / "log")
        try:
            self.conclude(job, method, out, None)
            if job.stop.is_set():
                return
            # The rule counts again right before the process starts.
            verdict = self.catalog().allows(job.caller, method.interface.name, self.host)
            if verdict is not True:
                out.fail("refused", "The caller may not call this method any more.")
                return
            # Nothing of the caller is in the environment. The call itself is on standard input.
            env = {"PATH": search_path(), "HOME": str(Path.home()), "LANG": language(), "TMPDIR": str(scratch),
                   "MESH_CALL": job.cid, "MESH_METHOD": method.name, "MESH_INTERFACE": method.interface.name}
            try:
                proc = await asyncio.create_subprocess_exec(
                    *argv, cwd=str(work), env=env, start_new_session=True, stdin=asyncio.subprocess.PIPE,
                    stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
            except FileNotFoundError:
                out.fail("failed", f"The program {argv[0]} was not found.")
                return
            except OSError as error:
                out.fail("failed", f"The program could not start: {error.strerror or error}.")
                return
            self.store.job_set(job.ident, pid=proc.pid, argv=json.dumps(started_as(proc.pid, argv)))
            await self.watch(job, method, payload, proc, out)
        finally:
            job.log.close()
            shutil.rmtree(work, ignore_errors=True)
            shutil.rmtree(scratch, ignore_errors=True)

    async def watch(self, job, method, payload, proc, out):
        waiter = asyncio.ensure_future(exit_of(proc))
        stopper = asyncio.ensure_future(job.stop.wait())
        pumps = [asyncio.ensure_future(self.pump(proc.stdout, job, True)),
                 asyncio.ensure_future(self.pump(proc.stderr, job, False))]
        # A tool that never reads its input must not hold anything up: the feeder is its own task and ends with the process.
        feeder = asyncio.ensure_future(self.feed(proc, payload))
        reason = None
        try:
            await asyncio.wait({waiter, stopper}, timeout=method.timeout, return_when=asyncio.FIRST_COMPLETED)
            if not waiter.done():
                reason = job.reason or "timeout"
                signal_group(proc.pid, signal.SIGTERM)
                await asyncio.wait({waiter}, timeout=TERM_GRACE)
                signal_group(proc.pid, signal.SIGKILL)
                await asyncio.wait({waiter}, timeout=5)
            # What the program left behind in its group ends with it, and so does a reader that waits for them.
            await asyncio.wait(pumps, timeout=SWEEP)
            signal_group(proc.pid, signal.SIGKILL)
            await asyncio.wait(pumps, timeout=2)
        finally:
            signal_group(proc.pid, signal.SIGKILL)
            for task in (waiter, stopper, feeder, *pumps):
                if task:
                    task.cancel()
        out.code = proc.returncode
        self.conclude(job, method, out, reason)

    def conclude(self, job, method, out, reason):
        """The state that follows from how the process ended (or from a stop before it started)."""
        reason = reason or (job.reason if job.stop.is_set() else None)
        if reason == "cancelled":
            out.fail("cancelled", "Cancelled.")
        elif reason == "timeout":
            out.fail("timeout", f"Killed after {method.timeout} seconds.")
        elif reason == "output":
            out.fail("limit", f"Killed: more than {MAX_OUTPUT // (1024 * 1024)} MiB of output.")
        elif reason == "shutdown":
            out.fail("lost", "The daemon stopped during this call.")
            out.interrupted = True

    def package(self, job, out):
        """The contract of the design: what the tool printed and how it ended, as a result or an error."""
        code, raw = out.code, bytes(job.out)
        big = job.out_total > RESULT_MAX
        value = NOTHING
        if not big and raw.strip():
            try:
                value = parse(raw)
                if len(json.dumps(value, ensure_ascii=False).encode()) > RESULT_MAX:
                    big, value = True, NOTHING
            except ValueError:
                pass
        if code == 0:
            if big:
                out.fail("result_too_large", f"The result is larger than {RESULT_MAX // 1024} KiB. "
                                             "The whole output is in the log.")
            elif value is NOTHING:
                out.fail("invalid_output", "The tool printed nothing." if not raw.strip()
                         else "The tool's output is not valid JSON.")
            else:
                out.value = value
            return
        default = (f"the tool failed with exit code {code}" if code > 0 else f"the tool was ended by signal {-code}")
        if value is not NOTHING:
            out.detail = value
            message = value.get("message") if isinstance(value, dict) else None
            out.fail("failed", message if isinstance(message, str) else default)
            return
        last = next((line for line in reversed(job.err.decode(errors="replace").splitlines()) if line.strip()), "")
        out.fail("failed", plain(last.strip())[:MESSAGE] or default)

    async def pump(self, stream, job, head):
        while True:
            chunk = await stream.read(65536)
            if not chunk:
                return
            job.total += len(chunk)
            job.log.write(chunk)
            if head:
                job.out_total += len(chunk)
                room = max(RESULT_MAX + 1 - len(job.out), 0)
                job.out += chunk[:room]
            else:
                job.err += chunk
                del job.err[:-STDERR]
            if job.total > MAX_OUTPUT and not job.stop.is_set():
                job.reason = "output"
                job.stop.set()

    async def feed(self, proc, data):
        try:
            proc.stdin.write(data)
            await proc.stdin.drain()
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            with contextlib.suppress(Exception):
                proc.stdin.close()

    def finish(self, job, method, out):
        seconds = round(time.time() - job.started, 3)
        if out.error is None:
            if out.code is None:
                out.fail("failed", "The tool did not run.")
            else:
                self.package(job, out)
        name = (job.cid, method.interface.name, method.name)
        if out.error is None:
            reply = self.reply(*name, seconds, result=out.value)
            status = "done"
        else:
            shown = out.code if out.error[0] == "failed" else None
            reply = self.reply(*name, seconds, error=out.error, detail=out.detail, code=shown)
            status = out.error[0]
        if not out.interrupted:
            dropped = job.log.dropped if job.log else 0
            self.store.job_finish(job.ident, status, out.code, dropped)
            self.store.call_finish(job.seq, status, out.code, seconds, json.dumps(reply, allow_nan=False))
        self.active.pop(job.ident, None)
        return reply

    def tail(self, ident, lines):
        path = self.folder / ident / "log"
        try:
            with open(path, "rb") as handle:
                handle.seek(0, os.SEEK_END)
                handle.seek(max(handle.tell() - 65536, 0))
                raw = handle.read()
        except OSError:
            return []
        return [line[:LINE] for line in raw.decode(errors="replace").splitlines()[-lines:]]

    def readable(self, caller, call_id):
        """The call and job rows of a call this caller may read, or Refused. The same text for every other case."""
        who = interfaces.caller_key(caller)
        human = interfaces.is_human(caller)
        row = None
        if isinstance(call_id, str) and ID.fullmatch(call_id):
            row = self.store.call_lookup(call_id) if human else self.store.call_find(who, call_id)
        job = self.store.job_get(row["job"]) if row and row["job"] else None
        if not job:
            raise Refused(NO_CALL)
        # A user on another computer reads what only that user's own calls or this interface's rule lets through.
        if human and row["caller"] != who and caller.get("host") not in (None, self.host) \
                and self.catalog().allows(caller, row["interface"], self.host) is not True:
            raise Refused(NO_CALL)
        return row, job

    def view(self, row, job, logs=False):
        live = self.active.get(job["id"])
        dropped = live.log.dropped if live and live.log else job["dropped"]
        out = {"call": job["cid"], "interface": job["interface"], "method": job["method"], "status": job["status"],
               "exit": job["code"], "started": job["created"], "ended": job["ended"],
               "seconds": round((job["ended"] or time.time()) - job["created"], 3), "host": self.host}
        if job["status"] != "running" and row["answer"]:
            out["reply"] = json.loads(row["answer"])
        if logs:
            try:
                raw = (self.folder / job["id"] / "log").read_bytes()
            except OSError:
                raw = b""
            out["log"] = raw[-LOG:].decode(errors="replace")
            dropped = dropped or len(raw) > LOG
        else:
            out["tail"] = self.tail(job["id"], TAIL)
        out["log_truncated"] = bool(dropped)
        return out

    def status(self, caller, call_id, logs=False):
        row, job = self.readable(caller, call_id)
        return self.view(row, job, logs)

    def result(self, caller, call_id):
        row, job = self.readable(caller, call_id)
        if job["status"] == "running" or not row["answer"]:
            return {"call": job["cid"], "interface": job["interface"], "method": job["method"], "status": "running"}
        return json.loads(row["answer"])

    async def cancel(self, caller, call_id):
        row, job = self.readable(caller, call_id)
        live = self.active.get(job["id"])
        if live:
            live.reason = live.reason or "cancelled"
            live.stop.set()
            await asyncio.wait({live.task}, timeout=TERM_GRACE + 8)
            row, job = self.readable(caller, call_id)
        return self.view(row, job)

    def calls(self, filters=None):
        filters = filters or {}
        return self.store.call_list(since=filters.get("since"), caller=filters.get("caller"),
                                    interface=filters.get("interface"), limit=filters.get("limit", 200))

    async def housekeeping(self):
        lost, self.lost = self.lost, []
        for who, reply in lost:
            await self.tell(who, reply)
        for ident in self.store.calls_prune(time.time() - KEEP):
            shutil.rmtree(self.folder / ident, ignore_errors=True)
        # A folder without a job is what a crash left behind.
        known = self.store.job_ids() | set(self.active)
        for path in self.folder.iterdir():
            if JOB.fullmatch(path.name) and path.name not in known and path.stat().st_mtime < time.time() - 3600:
                shutil.rmtree(path, ignore_errors=True)

    async def tell(self, who, reply):
        if not self.on_lost:
            return
        try:
            result = self.on_lost(who, reply)
            if inspect.isawaitable(result):
                await asyncio.wait_for(result, 10)
        except Exception:
            logging.exception("mesh call notification failed")

    async def shutdown(self):
        tasks = []
        for job in list(self.active.values()):
            job.reason = job.reason or "shutdown"
            job.stop.set()
            tasks.append(job.task)
        if tasks:
            await asyncio.wait(tasks, timeout=TERM_GRACE + 10)
