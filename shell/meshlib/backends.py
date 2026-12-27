"""Only a joined local endpoint can be probed, notified or read.

An adapter binds an endpoint to a specific running instance. Remote requests
never supply an endpoint, a PID, a thread ID, or a command to execute.
"""
import asyncio
import contextlib
import json
import re

from . import MeshError, text

UUID = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"


class Gone(MeshError):
    """The registered agent has definitely stopped."""


class Inbox:
    """A pull-only endpoint for harnesses without a terminal."""

    async def bind(self, thread):
        if thread:
            raise MeshError("--thread needs a Codex agent in Rex.")
        return "", "", ""

    async def check(self, owner):
        pass

    async def notify(self, owner, message):
        return "inbox"

    async def screen(self, owner, lines):
        raise MeshError("This agent has no screen.")


class Rex:
    def __init__(self, address):
        if not re.fullmatch("block:" + UUID, address):
            raise MeshError("Use --from rex:block:<full UUID> for a verified local Rex pane.")
        self.block = address
        # The full block also identifies its current session, even after a move.
        self.target = ("-s", address, "-b", address)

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
            raise MeshError("Cannot start rex. Check that it is on PATH.") from None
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
            raise MeshError("Rex is unavailable. Check the pane and the Tasks actions.")
        if capture:
            return out.decode(errors="replace")
        try:
            result = json.loads(out)
        except ValueError:
            raise MeshError("Rex returned an invalid response.") from None
        if not isinstance(result, dict):
            raise MeshError("Rex did not return a block response.")
        return result

    async def identity(self):
        report = await self.run("block", "call", *self.target, "program_status")
        # A pane can keep an OSC agent record after it returns to a shell.
        # Do not let a stale record authorize input or a screen capture.
        process = await self.run("block", "call", *self.target, "process")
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
        raise Gone("No active Codex or Claude agent in this pane. Use --from inbox for a polling agent.")

    async def bind(self, thread):
        owner = await self.identity()
        if thread:
            if not owner.startswith("codex/") or not re.fullmatch(UUID, thread):
                raise MeshError("--thread needs the Codex thread UUID for this pane.")
            # Keep thread IDs in the local registration only. A thread switch
            # is a new registration even if the TUI process did not change.
            owner += ":" + thread.lower()
        session = await self.run("session", "inspect", self.block, "--json")
        pane = await self.run("block", "inspect", self.block, "-s", self.block, "--json")
        workspace = text(session.get("label") or session["session_id"], "workspace", 128)
        return owner, workspace, str((pane.get("block") or {}).get("label") or "")

    async def check(self, owner):
        if await self.identity() != owner.partition(":")[0]:
            raise Gone("The agent in this Rex pane changed.")

    async def notify(self, owner, message):
        await self.check(owner)
        thread = owner.partition(":")[2]
        if thread:
            return await queue_codex(thread, message)
        # The local action checks the same registration immediately before
        # queueing, pasting and pressing Enter. Never type into a bare shell.
        app, pid = owner.split("/")
        data = {"message": message, "expected_block": self.block, "expected_pid": int(pid), "expected_app": app}
        receipt = await self.run("do", *self.target, "mesh_message", "--json", "--args", "-", data=data)
        status = receipt.get("status")
        if receipt.get("block") != self.block or status not in ("queued", "delivered", "held"):
            raise MeshError("Rex could not confirm submission. Check mesh inbox.")
        return status

    async def screen(self, owner, lines):
        await self.check(owner)
        size = await self.run("block", "call", *self.target, "size")
        height = size.get("rows")
        if not isinstance(height, int) or height < 1:
            raise MeshError("Could not verify the visible rows. Screen discarded.")
        # Plain capture elides empty rows, even without --trim. VT preserves
        # physical rows, including blanks at the bottom of a cleared pane.
        output = await self.run("capture", *self.target, "--format=vt", capture=True)
        after = await self.run("block", "call", *self.target, "size")
        if any(size.get(k) != after.get(k) for k in ("rows", "columns")):
            raise MeshError("The pane resized during capture. Screen discarded.")
        try:
            await self.check(owner)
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
    except (OSError, asyncio.TimeoutError):
        pass
    raise MeshError("Codex did not confirm queueing. Check mesh inbox.")


def backend(endpoint):
    if endpoint == "inbox":
        return Inbox()
    if isinstance(endpoint, str) and endpoint.startswith("rex:"):
        return Rex(endpoint[4:])
    raise MeshError("Choose --from rex:block:<full UUID> or --from inbox.")
