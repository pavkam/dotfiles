"""Rex as the backend: who runs in its panes, typing into them, and the way to other computers."""
import asyncio
import contextlib
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
from pathlib import Path

from . import MAX_FRAME, MeshError, Refused, encode, hostname, new_id, read_frame, slug, text
from .backend import Backend, Found, Gone

UUID = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
MISSING = "Mesh needs Rex. Install it and check that rex is on PATH."
# An agent takes an Enter that comes with the text for part of a paste.
ENTER_AFTER = 1
# On another computer, where only the Rex server knows the home directory.
SOCKET = "~/.local/state/mesh/mesh.sock"
# Rex keeps the block of a command that it could not find.
WAKE = '"$HOME/.local/bin/mesh" wake; exit 0'
# Runs a command until its input closes, which also happens when the daemon is killed. One that hangs gets two seconds.
TIED = """exec 3<&0
"$@" 3<&- &
run=$!
{ cat <&3 >/dev/null; kill $run; sleep 2; kill -9 $run; } 2>/dev/null &
wait $run
kill $! 2>/dev/null"""


def matching(pattern, value):
    return value.lower() if isinstance(value, str) and re.fullmatch(pattern, value) else ""


def at(block):
    """The full block also identifies its current session, even after a move."""
    return "-s", block, "-b", block


class Rex(Backend):
    name = "rex"
    # The daemon's private folder.
    folder = Path()

    def require(self):
        if not shutil.which("rex"):
            raise MeshError(MISSING)

    def claims(self):
        return {key: os.environ[key] for key in ("REX_BLOCK", "CODEX_THREAD_ID") if key in os.environ}

    def hosts(self):
        """The labels of the hosts Rex knows, by host name. None when Rex cannot be asked."""
        try:
            run = subprocess.run(["rex", "--autostart=false", "--timeout", "5s", "hosts", "list", "--json"],
                                 stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=8, check=True)
            labels = [str(e["host"]["label"]) for e in json.loads(run.stdout)["hosts"]]
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
            return None
        result, here = {}, hostname()
        for label in labels:
            key = slug(label)
            if not key or key == here:
                continue
            spare, number = key, 2
            while spare in result:
                spare, number = f"{key}-{number}", number + 1
            result[spare] = label
        return result

    async def session(self, host):
        """Rex keeps a forward or a program in a session, and asks for one when there are several."""
        found = await self.run("-S", host, "ls", "--json", problem=f"Rex on {host} does not answer. Check rex -S {host} ls.")
        if not found.get("sessions"):
            raise MeshError(f"Rex on {host} has no session to hold the link.")
        return found["sessions"][0]["session_id"]

    @contextlib.asynccontextmanager
    async def reach(self, host, *, transient=False):
        session, proc = await self.session(host), None
        # Always the same path for a host. When it slept and could not end a forward, the next one takes that over.
        local = self.folder / (new_id()[:8] if transient else hashlib.sha256(host.encode()).hexdigest()[:8])
        try:
            proc = await asyncio.create_subprocess_exec(
                "sh", "-c", TIED, "sh",
                "rex", "--autostart=false", "-S", host, "forward", "new", "-s", session, "-L", f"{local}:{SOCKET}",
                stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL,
                start_new_session=True)
            for _ in range(200):
                with contextlib.suppress(FileNotFoundError, ConnectionRefusedError):
                    reader, writer = await asyncio.open_unix_connection(local, limit=MAX_FRAME)
                    break
                if proc.returncode is not None:
                    raise MeshError(f"Rex could not open a link to {host}. Check rex -S {host} forward ls.")
                await asyncio.sleep(0.05)
            else:
                raise MeshError(f"Rex took too long to open a link to {host}.")
            try:
                yield reader, writer
            finally:
                writer.close()
        finally:
            if proc is not None:
                proc.stdin.close()
                try:
                    with contextlib.suppress(asyncio.TimeoutError):
                        await asyncio.wait_for(proc.wait(), 4)
                finally:
                    with contextlib.suppress(ProcessLookupError):
                        os.killpg(proc.pid, signal.SIGKILL)
            local.unlink(missing_ok=True)

    async def direct(self, host, request):
        """A separate Rex forward, never through an intermediary or the mail protocol."""
        try:
            async with self.reach(host, transient=True) as (reader, writer):
                writer.write(encode(request))
                answer = await asyncio.wait_for(read_frame(reader), 23)
        except (OSError, EOFError, ValueError, asyncio.TimeoutError):
            raise MeshError("No Rex response. Inspect the destination before retrying with the same request ID.") from None
        if "error" in answer:
            error = Refused if answer.get("refused") is True else MeshError
            raise error(text(answer["error"], "Rex error", 512))
        if not isinstance(answer.get("result"), dict):
            raise MeshError("Invalid Rex response. Check the destination before retrying.")
        return answer["result"]

    async def wake(self, host):
        # A block outside every window. It closes when the command ends, and the daemon stays.
        await self.run("-S", host, "api", "call", "-s", await self.session(host), "session.new_block", json.dumps({
            "flavor": "com.superlogical.terminal.shell", "label": "mesh",
            "options": {"shell": "none", "command": ["sh", "-c", WAKE]}}), problem=f"Could not start mesh on {host}.")

    async def run(self, *args, parse=True, problem="Mesh needs a running Rex server. Check rex whoami."):
        try:
            proc = await asyncio.create_subprocess_exec(
                "rex", "--autostart=false", "--timeout", "8s", *args, stdin=asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        except OSError:
            raise MeshError(MISSING) from None
        try:
            out, err = await asyncio.wait_for(proc.communicate(), 10)
        except asyncio.TimeoutError:
            raise MeshError("Rex timed out.") from None
        finally:
            if proc.returncode is None:
                with contextlib.suppress(ProcessLookupError):
                    proc.kill()
                await proc.wait()
        if proc.returncode:
            if b"no open block has ID" in err or b"no such block" in err.lower():
                raise Gone("Rex pane closed.")
            raise MeshError(problem)
        if not parse:
            return None
        try:
            result = json.loads(out)
        except ValueError:
            raise MeshError("Rex returned an invalid response.") from None
        if not isinstance(result, dict):
            raise MeshError("Rex did not return a block response.")
        return result

    async def identity(self, block):
        """The agent in a pane, and whether it waits for an answer from the user."""
        report = await self.run("block", "call", *at(block), "program_status")
        # A pane can keep an OSC agent record after it returns to a shell.
        # Do not let a stale record authorize input.
        process = await self.run("block", "call", *at(block), "process")
        if process.get("last_exit") is not None:
            raise Gone("The program in this Rex pane exited.")
        foreground = process.get("foreground") or {}
        if not foreground.get("pid") or not foreground.get("name"):
            raise MeshError("Could not verify the foreground program in this pane.")
        for record in report.get("records") or []:
            app = record.get("effective_app") or record.get("app")
            pid = (record.get("owner") or {}).get("pid")
            if app in ("codex", "claude-code", "opencode") and pid:
                if pid == foreground.get("pid") and foreground.get("name") == record["owner"].get("name"):
                    return f"{app}/{pid}", any(r.get("state") == "blocked" for r in report["records"])
                if any(p.get("pid") == pid for p in process.get("ancestors") or []):
                    raise MeshError("The agent is running another program in this pane. Try again when it returns.")
        raise Gone("No active coding agent in this pane.")

    @staticmethod
    def thread(caller):
        """All Codex threads can share one server process, which then says nothing about the pane. Its shells
        carry their own thread. So does another agent started from one, which must not pass for it."""
        return matching(UUID, caller.claims.get("CODEX_THREAD_ID")) if caller.program == "codex" else ""

    def proves(self, owner, caller):
        if owner.startswith(("openclaw/", "cockpit/")):
            return False
        pid, thread = re.fullmatch(r"[\w-]+/(\d+):?(.*)", owner).groups()
        return self.thread(caller) == thread if thread else int(pid) == caller.pid

    async def find(self, caller, endpoint=None):
        block = matching("block:" + UUID, caller.claims.get("REX_BLOCK"))
        if endpoint:
            block = matching("rex:block:" + UUID, endpoint)[4:]
            if not block:
                raise MeshError("Use --from rex:block:<full UUID> for your own Rex pane.")
        if not block:
            raise MeshError("Mesh needs Rex. Run this from an agent in a Rex pane, where REX_BLOCK is set.")
        own = self.thread(caller)
        owner, _ = await self.identity(block)
        proven = self.proves(owner, caller)
        # A shared Codex server runs the commands of every pane and may have inherited the REX_BLOCK
        # of another one. Then only the agent can tell its pane.
        if not proven and not (own and endpoint and owner.startswith("codex/")):
            raise MeshError("This command does not run in that pane. " + (
                "Codex can inherit another pane’s REX_BLOCK. Verify yours and pass --from rex:block:<full UUID>."
                if own else "Join from the agent’s own shell and leave out --from."))
        if own:
            # Keep thread IDs in the local registration only. A thread switch
            # is a new registration even if the TUI process did not change.
            owner += ":" + own
        session = await self.run("session", "inspect", block, "--json")
        pane = await self.run("block", "inspect", block, "-s", block, "--json")
        return Found("rex:" + block, owner, str((pane.get("block") or {}).get("label") or ""),
                     text(session.get("label") or session["session_id"], "workspace", 128), proven)

    async def check(self, endpoint, owner):
        """Raise Gone unless the agent that joined still runs in its pane. Returns whether it waits for the user."""
        if not matching("rex:block:" + UUID, endpoint):
            raise Gone("This agent joined without Rex.")
        running, asking = await self.identity(endpoint[4:])
        if running != owner.partition(":")[0]:
            raise Gone("The agent in this Rex pane changed.")
        return asking

    async def notify(self, endpoint, owner, line):
        thread = owner.partition(":")[2]
        if not thread:
            return await self.type(endpoint, owner, line)
        await self.check(endpoint, owner)
        await queue_codex(thread, line)

    async def type(self, endpoint, owner, line):
        block = at(endpoint[4:])
        for keys in (("send", *block, line), ("send-key", *block, "enter")):
            # Never type into the shell an agent left behind. Enter would answer a question it asks the user.
            if await self.check(endpoint, owner):
                raise MeshError("The agent waits for an answer from the user.")
            await self.run(*keys, parse=False)
            if keys[0] == "send":
                await asyncio.sleep(ENTER_AFTER)


async def queue_codex(thread, message):
    """Run the native queue from the daemon's user environment, outside the Rex server."""
    try:
        proc = await asyncio.create_subprocess_exec(
            "codex", "queue", "--thread", thread, "--message=" + message,
            stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.DEVNULL,
            stderr=asyncio.subprocess.DEVNULL)
        try:
            if await asyncio.wait_for(proc.wait(), 10) == 0:
                return
        finally:
            if proc.returncode is None:
                with contextlib.suppress(ProcessLookupError):
                    proc.kill()
                await proc.wait()
    except (OSError, asyncio.TimeoutError):
        pass
    raise MeshError("Codex did not queue the notice. Check that codex runs and is on PATH.")
