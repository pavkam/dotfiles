"""Per-user Unix socket, daemon lifecycle and SSH stdio bridge."""
import asyncio
import contextlib
import fcntl
import hashlib
import json
import logging
import os
import re
import select
import shutil
import signal
import socket
import stat
import subprocess
import sys
import time
from pathlib import Path

from . import BUILD, MAX_FRAME, SCRIPT, MeshError, destinations, encode, hostname, read_frame, setting
from .backend import load
from .directory import Directory
from .identity import identify
from .network import Link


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
        # macOS has a 104-byte sockaddr_un. SSH and login shells can disagree on TMPDIR.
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


def search_path():
    """Where rex and codex may be installed, after the PATH this command has."""
    user = Path.home()
    node = sorted(user.glob(".nvm/versions/node/v*/bin"),
                  key=lambda p: [int(n) for n in re.findall(r"\d+", p.parent.name)])
    extra = [user / ".local/bin", Path("/opt/homebrew/bin"), Path("/usr/local/bin"), *node[-1:]]
    return os.pathsep.join([os.environ.get("PATH", os.defpath), *map(str, extra)])


def open_service(home, path, op, backend):
    with (home / "startup.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        client = connect(path)
        if op == "stop" and not client:
            (home / "stopped").touch()
        if client or op in ("stop", "status"):
            return client
        if op == "bridge" and (home / "stopped").exists():
            raise MeshError("This host has stopped mesh. Run mesh start locally.")
        hostname()
        backend.require()
        if setting("MESH_SSH_HOSTS", None) is not None:
            destinations(backend)
        env = dict(os.environ, MESH_HOME=str(home))
        # The daemon serves every agent, so it belongs to none.
        for key in (*backend.claims(), "REX_SESSION", "MESH_AGENT"):
            env.pop(key, None)
        proc = subprocess.Popen([sys.executable, str(SCRIPT), "daemon"], cwd=home, env=env,
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                start_new_session=True)
        for _ in range(150):
            client = connect(path)
            if client:
                return client
            if proc.poll() is not None:
                break
            time.sleep(0.02)
        raise MeshError("Could not start mesh. Run mesh daemon in the foreground for details.")


def bridge(client):
    """Select the restricted peer protocol locally, *before* copying any SSH input."""
    client.sendall(encode({"peer": 1}))
    while True:
        readable, _, _ = select.select([client, sys.stdin.buffer], [], [])
        if client in readable:
            chunk = client.recv(65536)
            if not chunk:
                return
            sys.stdout.buffer.write(chunk)
            sys.stdout.buffer.flush()
        if sys.stdin.buffer in readable:
            chunk = os.read(0, 65536)
            if not chunk:
                return
            client.sendall(chunk)


def ask(client, args):
    client.settimeout(35)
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
    if op == "bridge" and sys.stdin.isatty():
        raise MeshError("The bridge expects an SSH stream. Use mesh start to run the daemon.")
    home, path = location()
    # An SSH bridge arrives with a bare PATH, without rex or codex.
    os.environ["PATH"] = search_path()
    backend = load()
    if op == "daemon":
        return asyncio.run(serve(home, path, backend))
    if op == "watch":
        return follow(path, {**args, "claims": backend.claims()}, each)
    client = open_service(home, path, op, backend)
    if not client:
        return {"running": False}
    with client:
        if op == "bridge":
            return bridge(client)
        # A daemon from before channels ignores --channel and would post to every agent.
        if (op in ("channel", "channels") or args.get("channel") is not None) and outdated(path):
            raise MeshError("Channels need the current daemon. " + RESTART)
        # One from before verified callers cannot tell who runs this command.
        if (op == "whoami" or op == "join" and not args.get("from") or "agent" in args and not args["agent"]
                and op != "join") and outdated(path):
            raise MeshError(RESTART)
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
    if setting("MESH_SSH_HOSTS", None) is not None:
        destinations(backend)
    with (home / "daemon.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise MeshError("Mesh is already running. Check mesh status.") from None
        # Earlier versions wrote mail to files here.
        shutil.rmtree(home / "mail", ignore_errors=True)
        directory = Directory(hostname(), home / "mail.sqlite3", backend)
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
                    elif args["op"] in ("start", "status"):
                        result = {"running": True, "pid": os.getpid(), "build": BUILD,
                                  **await directory.command({"op": "status"})}
                    else:
                        caller = await identify(writer.get_extra_info("socket"), args.pop("claims", None))
                        if args["op"] == "watch":
                            await directory.watch(args, caller, reader, writer)
                            return
                        result = await directory.command(args, caller)
                    writer.write(encode({"result": result}))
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
        workers = (directory.maintain, directory.check_panes, directory.retry, directory.deliver, stopped.wait)
        tasks = [asyncio.create_task(f()) for f in workers]
        try:
            finished, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for task in finished:
                task.result()
        finally:
            # Keep answering while it drains, so no command starts a second daemon.
            await directory.drain(tasks[workers.index(directory.deliver)])
            server.close()
            # wait_closed also waits for *inbound* SSH bridges on recent Python.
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
