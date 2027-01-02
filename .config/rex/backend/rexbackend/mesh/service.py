"""Per-user Unix socket, commands and daemon lifecycle."""
import asyncio
import contextlib
import fcntl
import hashlib
import json
import logging
import os
import re
import signal
import socket
import stat
import subprocess
import sys
import time
from pathlib import Path

from . import BUILD, COMMAND, MAX_FRAME, MeshError, Refused, encode, hostname, read_frame, setting
from .backend import load
from .directory import Directory
from .calls import CLOSED
from .cockpit import Cockpit
from .identity import identify, peer_pid
from .network import Link
from .openclaw import OpenClaw


RESTART = "The daemon runs other code than this command. Run mesh stop && mesh start after an upgrade."


def private(path):
    path.mkdir(parents=True, mode=0o700, exist_ok=True)
    metadata = path.lstat()
    if not stat.S_ISDIR(metadata.st_mode) or metadata.st_uid != os.getuid() or metadata.st_mode & 0o077:
        raise MeshError(f"Mesh needs a private directory owned by you with mode 700 at {path}.")
    return path


def location():
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state")
    home = private(Path(os.environ.get("MESH_HOME") or state / "mesh").expanduser().absolute())
    run = home
    if len(os.fsencode(home / "mesh.sock")) >= 100:
        # macOS has a 104-byte sockaddr_un. Shells can disagree on TMPDIR.
        digest = hashlib.sha256(os.fsencode(home.resolve())).hexdigest()[:20]
        run = private(Path("/tmp") / f"mesh-{os.getuid()}-{digest}")
    return home, str(run / "mesh.sock")


def connect(path):
    client = socket.socket(socket.AF_UNIX)
    try:
        client.connect(path)
        return client
    except (FileNotFoundError, ConnectionRefusedError):
        client.close()
        return None


def search_path(base=None):
    """Where rex and codex may be installed, after the PATH this command has (or base, when given)."""
    user = Path.home()
    node = sorted(user.glob(".nvm/versions/node/v*/bin"),
                  key=lambda p: [int(n) for n in re.findall(r"\d+", p.parent.name)])
    extra = [user / ".local/bin", user / ".npm-global/bin", Path("/opt/homebrew/bin"), Path("/usr/local/bin"), *node[-1:]]
    return os.pathsep.join([os.environ.get("PATH", os.defpath) if base is None else base, *map(str, extra)])


def held(home):
    """Whether a daemon of this home runs: it holds the lock."""
    with (home / "daemon.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
    return False


def open_service(home, path, op, backend):
    with (home / "startup.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        client = connect(path)
        if op == "stop" and not client:
            (home / "stopped").touch()
        if client or op in ("stop", "status", "overview", "text"):
            return client
        if op == "wake" and (home / "stopped").exists():
            raise MeshError("This host has stopped mesh. Run mesh start locally.")
        hostname()
        backend.require()
        env = dict(os.environ, MESH_HOME=str(home))
        # The daemon serves every agent, so it belongs to none.
        for key in (*backend.claims(), "REX_SESSION", "MESH_AGENT", "MESH_DESCRIPTION"):
            env.pop(key, None)
        proc = subprocess.Popen([sys.executable, *COMMAND, "daemon"], cwd=home, env=env,
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                start_new_session=True)
        for _ in range(150):
            client = connect(path)
            if client:
                return client
            if proc.poll() is not None:
                break
            time.sleep(0.02)
        # A daemon that lost the race for the lock ends at once, and the one that won may not serve yet. Wait for it.
        if proc.poll() is not None and held(home):
            for _ in range(500):
                client = connect(path)
                if client:
                    return client
                time.sleep(0.02)
        raise MeshError("Could not start mesh. Run mesh daemon in the foreground for details.")


# The commands that wait for the reply to a call. The daemon bounds the wait, so the command does not.
WAITING = ("call", "call_status", "call_cancel")


def ask(client, args):
    client.settimeout(None if args.get("op") in WAITING else 35)
    client.sendall(encode(args))
    with client.makefile("rb") as stream:
        raw = stream.readline(MAX_FRAME + 1)
    if not raw or len(raw) > MAX_FRAME:
        raise MeshError("Lost connection to mesh. Check mesh status.")
    return json.loads(raw)


def rows(client, args):
    """What the daemon prints on one connection."""
    with client, client.makefile("rb") as stream:
        with contextlib.suppress(ConnectionError):
            client.sendall(encode(args))
        while True:
            try:
                raw = stream.readline()
            except ConnectionError:
                return
            if not raw.endswith(b"\n"):
                return
            yield json.loads(raw)


def follow(path, args, each):
    """Hand over every row. While the daemon is away, for an upgrade perhaps, wait for it and never start it."""
    while True:
        client = connect(path)
        for row in rows(client, args) if client else ():
            if "error" in row:
                raise MeshError(row["error"] + (" " + RESTART if outdated(path) else ""))
            each(row)
        time.sleep(1)


def outdated(path):
    """The daemon keeps running the code it started with after an upgrade."""
    client = connect(path)
    if not client:
        return False
    with client:
        return ask(client, {"op": "status"})["result"].get("build") != BUILD


def request(args, each=None):
    """Run one command. A watch hands over each message and never returns."""
    op = args["op"]
    home, path = location()
    # Another computer may wake this one with a bare PATH, without rex or codex.
    os.environ["PATH"] = search_path()
    backend = load()
    if op == "daemon":
        if args.get("login"):
            from .autostart import login
            return login(home, path, backend, serve)
        return asyncio.run(serve(home, path, backend))
    if op == "watch":
        return follow(path, {**args, "claims": backend.claims()}, each)
    client = open_service(home, path, op, backend)
    if not client:
        return {"running": False}
    with client:
        if op == "wake":
            return {"running": True}
        # What this shell says about itself. The daemon checks it against the calling process.
        args = {**args, "claims": backend.claims()}
        response = ask(client, args)
        if "error" in response:
            raise MeshError(response["error"] + (" " + RESTART if outdated(path) else ""))
        if op == "stop":
            # Newer asyncio unlinks the socket before clients have disconnected.
            # Wait for the process lock so a restart cannot race its predecessor.
            with (home / "daemon.lock").open("a") as lock:
                for _ in range(1750):
                    try:
                        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        time.sleep(0.02)
                else:
                    raise MeshError("Mesh is still shutting down. Check mesh status.")
        return response["result"]


async def serve(home, path, backend):
    backend.require()
    with (home / "daemon.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise MeshError("Mesh is already running. Check mesh status.") from None
        backend.folder = Path(path).parent
        directory = Directory(hostname(), home / "mail.sqlite3", backend, OpenClaw.load(), home)
        subscriber = setting("MESH_COCKPIT")
        if subscriber:
            directory.cockpit = Cockpit(directory, subscriber)
        stopped = asyncio.Event()
        loop = asyncio.get_running_loop()
        for sig in (signal.SIGTERM, signal.SIGINT):
            loop.add_signal_handler(sig, stopped.set)

        clients = set()

        async def handle(reader, writer):
            clients.add(writer)
            try:
                args = await asyncio.wait_for(read_frame(reader), 10)
                if args.get("peer") == 1:
                    await Link(directory.network, reader, writer).run()
                    return
                try:
                    if args["op"] == "stop":
                        (home / "stopped").touch()
                        stopped.set()
                        result = {"running": False}
                    elif args["op"] == "dispatch":
                        result = await directory.dispatch.accept(args, peer_pid(writer.get_extra_info("socket")))
                    elif args["op"] == "openclaw":
                        result = await directory.openclaw.tool(directory, peer_pid(writer.get_extra_info("socket")), args)
                    elif args["op"] in ("start", "status", "overview"):
                        op = "status" if args["op"] == "start" else args["op"]
                        result = {"running": True, "pid": os.getpid(), "build": BUILD,
                                  **await directory.command({"op": op})}
                    else:
                        caller = await identify(writer.get_extra_info("socket"), args.pop("claims", None))
                        if args["op"] == "watch":
                            await directory.watch(args, caller, reader, writer)
                            return
                        result = await directory.command(args, caller, reader)
                        if result is CLOSED:
                            return
                    writer.write(encode({"result": result}))
                except Refused as error:
                    writer.write(encode({"error": str(error), "refused": True}))
                except (MeshError, ValueError, KeyError, TypeError) as error:
                    writer.write(encode({"error": str(error)}))
                await writer.drain()
            except (OSError, EOFError, MeshError, ValueError, KeyError, TypeError, asyncio.TimeoutError):
                # A disconnected client or malformed peer affects only its stream.
                pass
            finally:
                clients.discard(writer)
                writer.close()
                with contextlib.suppress(OSError):
                    await writer.wait_closed()

        if os.path.lexists(path):
            if not stat.S_ISSOCK(os.lstat(path).st_mode):
                raise MeshError("A file already occupies the mesh socket path.")
            os.unlink(path)
        directory.network.start()
        server = await asyncio.start_unix_server(handle, path, limit=MAX_FRAME)
        (home / "stopped").unlink(missing_ok=True)
        workers = (directory.maintain, directory.check_panes, directory.retry, directory.deliver, directory.tidy, stopped.wait)
        if directory.cockpit:
            workers += (directory.cockpit.run, lambda: directory.cockpit.run(answers=True))
        tasks = [asyncio.create_task(f()) for f in workers]
        try:
            finished, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for task in finished:
                task.result()
        finally:
            # Keep answering while it drains, so no command starts a second daemon. What runs for callers ends first,
            # so that the mail about it still goes out.
            await directory.stop_calls()
            await asyncio.gather(directory.drain(tasks[workers.index(directory.deliver)]), directory.boards.drain())
            server.close()
            # wait_closed also waits for *inbound* links on recent Python.
            for writer in clients:
                writer.close()
            for task in tasks:
                task.cancel()
            await directory.network.stop()
            await server.wait_closed()
            await asyncio.gather(*tasks, return_exceptions=True)
            directory.store.db.close()
            Path(path).unlink(missing_ok=True)
            logging.info("Mesh stopped")
