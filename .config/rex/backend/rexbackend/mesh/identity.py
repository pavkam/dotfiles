"""Which agent runs a command, as the kernel reports it.

An agent's ID belongs to the process that joined. The daemon asks the kernel
who opened the socket and walks up to the agent, so a name, a block ID or an
inherited variable is never enough to act as someone else. This guards against
mix-ups between agents of one account. It is no defence against hostile code
in that account, which could type into the pane itself.
"""
import asyncio
import os
import re
import socket
import struct
from pathlib import Path
from typing import NamedTuple

AGENTS = ("claude", "codex", "opencode")


class Process(NamedTuple):
    pid: int
    parent: int
    program: str = ""


def program(*names):
    """The agent a process runs, by any of its names, or nothing."""
    return next((base for base in (os.path.basename(n) for n in names) if base in AGENTS), "")


def from_proc(pid, root=Path("/proc")):
    try:
        head, _, tail = (root / str(pid) / "stat").read_text(errors="replace").rpartition(")")
        argv = (root / str(pid) / "cmdline").read_bytes().split(b"\0")
    except OSError:
        return None
    return Process(pid, int(tail.split()[1]), program(head.partition("(")[2], os.fsdecode(argv[0])))


def from_ps(output):
    """Rows of ps -axo pid=,ppid=,args= by PID."""
    rows = re.findall(r"^\s*(\d+)\s+(\d+)[^\S\n]*(\S*)", output, re.M)
    return {int(pid): Process(int(pid), int(parent), program(command)) for pid, parent, command in rows}


async def processes():
    """A lookup from PID to process. Linux reads /proc and macOS asks ps once."""
    if Path("/proc/self/stat").exists():
        return from_proc
    proc = await asyncio.create_subprocess_exec(
        "/bin/ps", "-axo", "pid=,ppid=,args=", stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL)
    out, _ = await proc.communicate()
    return from_ps(out.decode(errors="replace")).get


def ancestry(pid, lookup):
    """The process and its parents, nearest first."""
    found = []
    while pid > 1 and len(found) < 64:
        process = lookup(pid)
        if not process:
            break
        found.append(process)
        pid = process.parent
    return found


def peer_pid(sock):
    """The process at the other end of a local socket."""
    if hasattr(socket, "SO_PEERCRED"):
        return struct.unpack("3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[0]
    return sock.getsockopt(0, 2)  # SOL_LOCAL and LOCAL_PEERPID on macOS.


class Caller:
    """The agent behind one command. Its claims come from its environment and prove nothing alone."""

    def __init__(self, lineage=(), claims=None):
        self.claims = claims if isinstance(claims, dict) else {}
        # Only the nearest one counts. An agent started by another is itself, never its parent.
        agent = next((p for p in lineage if p.program), None)
        self.program = agent.program if agent else ""
        self.pid = agent.pid if agent else None


async def identify(sock, claims):
    return Caller(ancestry(peer_pid(sock), await processes()), claims)
