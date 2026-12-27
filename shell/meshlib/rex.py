"""Rex panes as the backend: who runs in them, typing into them and reading them."""
import asyncio
import contextlib
import json
import os
import re
import shutil
import subprocess

from . import TARGET, MeshError, hostname, text
from .backend import Backend, Found, Gone, Unconfirmed

UUID = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
MISSING = "Mesh needs Rex. Install it and check that rex is on PATH."


def matching(pattern, value):
    return value.lower() if isinstance(value, str) and re.fullmatch(pattern, value) else ""


def at(block):
    """The full block also identifies its current session, even after a move."""
    return "-s", block, "-b", block


class NoAction(MeshError):
    """The Tasks plugin, which types into panes, is not loaded."""


class Rex(Backend):
    name = "rex"

    def require(self):
        if not shutil.which("rex"):
            raise MeshError(MISSING)

    def claims(self):
        return {key: os.environ[key] for key in ("REX_BLOCK", "CODEX_THREAD_ID") if key in os.environ}

    def hosts(self):
        """The SSH hosts Rex knows, by label. None when Rex cannot be asked."""
        try:
            run = subprocess.run(["rex", "--autostart=false", "--timeout", "5s", "hosts", "list", "--json"],
                                 stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=8, check=True)
            hosts = [(str(e["host"]["label"]), e["host"]["endpoints"]) for e in json.loads(run.stdout)["hosts"]]
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
            return None
        result, here = {}, hostname()
        for label, endpoints in hosts:
            for endpoint in endpoints:
                match = re.fullmatch(rf"ssh://({TARGET})(:\d+)?/?", str(endpoint))
                if not match:
                    continue
                target = f"ssh://{match[1]}{match[2]}" if match[2] else match[1]
                key = label.lower()
                if not re.fullmatch(r"[a-z0-9][a-z0-9_.-]{0,62}", key):
                    key = match[1].split("@")[-1].split(".")[0].lower()
                if key != here and target not in result.values():
                    spare, number = key, 2
                    while spare in result:
                        spare, number = f"{key}-{number}", number + 1
                    result[spare] = target
                break
        return result

    async def run(self, *args, data=None, capture=False):
        async def collect():
            if capture:
                # The CLI streams scrollback. Keep only the tail, in memory.
                tail = b""
                while True:
                    chunk = await proc.stdout.read(65536)
                    if not chunk:
                        break
                    tail += chunk
                    if len(tail) > 65536:
                        # Do not keep a partial control sequence or row.
                        tail = tail[-65536:].partition(b"\r\n")[2]
                return tail, await proc.stderr.read()
            return await proc.communicate(None if data is None else json.dumps(data).encode())

        try:
            proc = await asyncio.create_subprocess_exec(
                "rex", "--autostart=false", "--timeout", "8s", *args,
                stdin=asyncio.subprocess.PIPE if data is not None else asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        except OSError:
            raise MeshError(MISSING) from None
        try:
            out, err = await asyncio.wait_for(collect(), 10)
            await asyncio.wait_for(proc.wait(), 2)
        except asyncio.TimeoutError:
            raise MeshError("Rex timed out. Check the pane before retrying.") from None
        finally:
            if proc.returncode is None:
                with contextlib.suppress(ProcessLookupError):
                    proc.kill()
                await proc.wait()
        if proc.returncode:
            if b"no open block has ID" in err or b"no such block" in err.lower():
                raise Gone("Rex pane closed.")
            if b"no action named" in err:
                raise NoAction("Mesh needs the Tasks plugin in Rex. Run install.sh --rex-only and rex config reload.")
            raise MeshError("Mesh needs a running Rex server. Check rex whoami and the Tasks plugin.")
        if capture:
            return out.decode(errors="replace")
        try:
            result = json.loads(out)
        except ValueError:
            raise MeshError("Rex returned an invalid response.") from None
        if not isinstance(result, dict):
            raise MeshError("Rex did not return a block response.")
        return result

    async def identity(self, block):
        report = await self.run("block", "call", *at(block), "program_status")
        # A pane can keep an OSC agent record after it returns to a shell.
        # Do not let a stale record authorize input or a screen capture.
        process = await self.run("block", "call", *at(block), "process")
        if process.get("last_exit") is not None:
            raise Gone("The program in this Rex pane exited.")
        foreground = process.get("foreground") or {}
        if not foreground.get("pid") or not foreground.get("name"):
            raise MeshError("Could not verify the foreground program in this pane.")
        for record in report.get("records") or []:
            app = record.get("effective_app") or record.get("app")
            pid = (record.get("owner") or {}).get("pid")
            if app in ("codex", "claude-code") and pid:
                if pid == foreground.get("pid") and foreground.get("name") == record["owner"].get("name"):
                    return f"{app}/{pid}"
                if any(p.get("pid") == pid for p in process.get("ancestors") or []):
                    raise MeshError("The agent is running another program in this pane. Try again when it returns.")
        raise Gone("No active Codex or Claude agent in this pane.")

    @staticmethod
    def thread(caller):
        """All Codex threads can share one server process, which then says nothing about the pane. Its shells
        carry their own thread. So does another agent started from one, which must not pass for it."""
        return matching(UUID, caller.claims.get("CODEX_THREAD_ID")) if caller.program == "codex" else ""

    def proves(self, owner, caller):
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
        owner = await self.identity(block)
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
        if not matching("rex:block:" + UUID, endpoint):
            raise Gone("This agent joined without Rex.")
        if await self.identity(endpoint[4:]) != owner.partition(":")[0]:
            raise Gone("The agent in this Rex pane changed.")

    async def notify(self, endpoint, owner, line):
        thread = owner.partition(":")[2]
        if not thread:
            return await self.ask(endpoint, owner, line)
        await self.check(endpoint, owner)
        return await queue_codex(thread, line)

    async def ask(self, endpoint, owner, line):
        await self.check(endpoint, owner)
        # The local action checks the same registration immediately before
        # queueing, pasting and pressing Enter. Never type into a bare shell.
        block, (app, pid) = endpoint[4:], owner.partition(":")[0].split("/")
        data = {"message": line, "expected_block": block, "expected_pid": int(pid), "expected_app": app}
        try:
            receipt = await self.run("do", *at(block), "mesh_message", "--json", "--args", "-", data=data)
        except (Gone, NoAction):
            raise
        except MeshError as error:
            raise Unconfirmed(str(error)) from None
        status = receipt.get("status")
        if receipt.get("block") != block or status not in ("queued", "delivered", "held", "retry"):
            raise Unconfirmed(str(receipt.get("reason") or "Rex could not confirm submission."))
        return status

    async def screen(self, endpoint, owner, lines):
        await self.check(endpoint, owner)
        target = at(endpoint[4:])
        size = await self.run("block", "call", *target, "size")
        height = size.get("rows")
        if not isinstance(height, int) or height < 1:
            raise MeshError("Could not verify the visible rows. Screen discarded.")
        # Plain capture elides empty rows, even without --trim. VT preserves
        # physical rows, including blanks at the bottom of a cleared pane.
        output = await self.run("capture", *target, "--format=vt", capture=True)
        after = await self.run("block", "call", *target, "size")
        if any(size.get(k) != after.get(k) for k in ("rows", "columns")):
            raise MeshError("The pane resized during capture. Screen discarded.")
        try:
            await self.check(endpoint, owner)
        except Gone:
            raise Gone("Rex agent changed during capture. Screen discarded.") from None
        rows = output.split("\r\n")
        if height > len(rows):
            raise MeshError("Could not verify the visible rows. Screen discarded.")
        visible = []
        for row in rows[-height:]:
            # Strip terminal styling and hidden hyperlink destinations.
            row = re.sub(r"\x1b\][^\x1b\x07]*(?:\x07|\x1b\\)|\x1b\[[0-?]*[ -/]*[@-~]", "", row)
            if "\x1b" in row:
                raise MeshError("Unknown terminal sequence. Screen discarded.")
            visible.append("".join(c for c in row if c.isprintable()).rstrip())
        while visible and not visible[-1]:
            visible.pop()
        return "\n".join(visible[-lines:])


async def queue_codex(thread, message):
    """Run the native queue from the daemon's user environment, outside the Rex server."""
    try:
        proc = await asyncio.create_subprocess_exec(
            "codex", "queue", "--thread", thread, "--message=" + message,
            stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.DEVNULL,
            stderr=asyncio.subprocess.DEVNULL)
        try:
            if await asyncio.wait_for(proc.wait(), 10) == 0:
                return "queued"
        finally:
            if proc.returncode is None:
                with contextlib.suppress(ProcessLookupError):
                    proc.kill()
                await proc.wait()
    except asyncio.TimeoutError:
        raise Unconfirmed("Codex did not confirm queueing.") from None
    except OSError:
        pass
    raise MeshError("Codex did not queue the notice. Check that codex runs and is on PATH.")
