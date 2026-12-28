"""Agents in panes for the Mesh tests: real processes around a fake rex, and a backend without any."""
import contextlib
import importlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid
from pathlib import Path

BACKEND = Path(__file__).resolve().parents[1]
REPO = BACKEND.parents[2]
# The bell rings after one second here.
MESH = BACKEND / "tests/mesh_quick.py"
sys.path.insert(0, str(BACKEND))
MeshError = importlib.import_module("rexbackend.mesh").MeshError
Backend, Found, Gone = (getattr(importlib.import_module("rexbackend.mesh.backend"), n) for n in ("Backend", "Found", "Gone"))
Caller, Process = (getattr(importlib.import_module("rexbackend.mesh.identity"), n) for n in ("Caller", "Process"))

UUID = "[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"

# An agent that runs what it is told, one line of JSON at a time. It detaches first, so
# that the agent running these tests, if any, is not one of its parents.
AGENT = """
import json, os, subprocess, sys
if os.fork():
    os._exit(0)
print(json.dumps(os.getpid()), flush=True)
for line in sys.stdin:
    job = json.loads(line)
    run = subprocess.run(job["args"], env=job["env"], input=job["input"], capture_output=True, text=True, timeout=40)
    print(json.dumps([run.returncode, run.stdout, run.stderr]), flush=True)
"""

# Everything Mesh asks of Rex. Each pane is one JSON file that a test can change.
REX = r"""
import json, os, socket, subprocess, sys, threading, time
from pathlib import Path
root = Path(os.environ["HOME"])
args = sys.argv[1:]
if "hosts" in args:
    peers = Path(os.environ.get("MESH_HOME", root)) / "peers"
    labels = dict.fromkeys(peers.read_text().split()) if peers.exists() else ()
    print(json.dumps({"hosts": [{"host": {"label": s, "endpoints": ["https://" + s]}} for s in labels]}))
    sys.exit(0)
if "-S" in args:
    # Another computer, with its own daemon in a folder of that name.
    here, there = os.environ["MESH_HOST"], args[args.index("-S") + 1]
    node = root / there
    if not node.is_dir() or (root / (there + ".down")).exists() or (root / f"{here}-{there}.down").exists():
        sys.exit("cannot connect to the server")
    if "ls" in args:
        print(json.dumps({"sessions": [{"session_id": "session:1"}, {"session_id": "session:2"}]}))
        sys.exit(0)
    assert args[args.index("-s") + 1] == "session:1"
    if "session.new_block" in args:
        options = json.loads(args[-1])["options"]
        assert options == {"shell": "none", "command": ["sh", "-c", '"$HOME/.local/bin/mesh" wake; exit 0']}
        env = dict(os.environ, MESH_HOST=(node / "called").read_text(), MESH_HOME=str(node))
        subprocess.Popen([sys.executable, (node / "script").read_text(), "wake"], env=env, stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        print(json.dumps({"block_id": "block:1"}))
        sys.exit(0)
    local, remote = args[args.index("-L") + 1].split(":")
    assert remote == "~/.local/state/mesh/mesh.sock"
    with (root / "dials").open("a") as out:
        print(here, there, os.getpid(), file=out)
    deadline = time.monotonic() + 5
    while (root / "race").exists() and len((root / "dials").read_text().splitlines()) < 2 and time.monotonic() < deadline:
        time.sleep(0.02)
    server = socket.socket(socket.AF_UNIX)
    server.bind(local)
    server.listen()

    def copy(source, target):
        try:
            while data := source.recv(65536):
                target.sendall(data)
        except OSError:
            pass
        for end in (source, target):
            try:
                end.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
    while True:
        client, _ = server.accept()
        peer = socket.socket(socket.AF_UNIX)
        try:
            peer.connect(str(node / "mesh.sock"))
        except OSError:
            client.close()
            continue
        for ends in ((client, peer), (peer, client)):
            threading.Thread(target=copy, args=ends, daemon=True).start()
if (root / "rex.down").exists():
    sys.exit("cannot connect to the server")
if "session" in args:
    block = args[args.index("inspect") + 1]
else:
    block = args[args.index("-s") + 1]
    assert block in args[args.index("-s") + 2:] or args[args.index("inspect") + 1] == block
path = root / "panes" / block[6:]
if not path.exists():
    sys.exit("no open block has ID " + block)
pane = json.loads(path.read_text())
owner = {"pid": pane["pid"], "name": pane["app"]}
if "inspect" in args:
    value = {"label": pane["session"]} if "session" in args else {"block": {"label": pane["label"]}}
elif "program_status" in args:
    value = {"records": [{"app": pane["app"], "owner": owner, "state": pane.get("state", "idle")}]}
elif "process" in args:
    value = {"foreground": pane.get("foreground", owner), "last_exit": pane.get("last_exit")}
elif "send" in args:
    path.write_text(json.dumps({**pane, "input": pane.get("input", "") + args[-1]}))
    sys.exit(0)
elif "send-key" in args:
    assert args[-1] == "enter"
    with (root / "typed").open("a") as out:
        print(json.dumps([block, time.time(), pane["input"]]), file=out)
    path.write_text(json.dumps({**pane, "input": ""}))
    sys.exit(0)
# Only earlier releases use this one.
elif "mesh_message" in args:
    assert "--args" in args and "-" in args
    data = json.load(sys.stdin)
    assert (data["expected_app"], data["expected_pid"], data["expected_block"]) == (pane["app"], pane["pid"], block)
    with (root / "typed").open("a") as out:
        print(json.dumps([block, time.time(), data["message"]]), file=out)
    value = {"status": pane.get("receipt", "delivered"), "reason": "as told", "block": block}
else:
    raise Exception(args)
print(json.dumps(value))
"""


def interpreter():
    """What a pane's agent links to. The Python launcher of a Mac framework runs the real program under another
    name, which would hide the agent, so there the program inside the app is linked."""
    app = Path(sys.base_prefix) / "Resources/Python.app/Contents/MacOS/Python"
    return app if sys.platform == "darwin" and app.is_file() else Path(sys.executable)


class Pane:
    """One agent in one pane. Commands run as its children, as an agent's shell does."""

    def __init__(self, root, label, app="claude-code", block=None):
        self.root, self.label = root, label
        self.block = block or "block:" + str(uuid.uuid4())
        self.lock = threading.Lock()
        self.start(app)

    def start(self, app="claude-code"):
        binary = self.root / "agents" / {"claude-code": "claude"}.get(app, app)
        binary.parent.mkdir(exist_ok=True)
        with contextlib.suppress(FileExistsError):
            binary.symlink_to(interpreter())
        self.process = subprocess.Popen([binary, "-c", AGENT], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
                                        env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"))
        self.process.wait()
        self.pid = json.loads(self.process.stdout.readline())
        self.change(label=self.label, session="feature", app=app, pid=self.pid)

    @property
    def path(self):
        return self.root / "panes" / self.block[6:]

    def change(self, **values):
        self.path.parent.mkdir(exist_ok=True)
        before = json.loads(self.path.read_text()) if self.path.exists() else {}
        draft = self.path.with_suffix(".new")
        draft.write_text(json.dumps({**before, **values}))
        draft.replace(self.path)

    def run(self, args, env, text=None):
        with self.lock:
            print(json.dumps({"args": list(map(str, args)), "env": env, "input": text}), file=self.process.stdin, flush=True)
            return subprocess.CompletedProcess(args, *json.loads(self.process.stdout.readline()))

    def exit(self):
        self.process.stdin.close()
        self.process.stdout.close()

    def close(self):
        self.path.unlink(missing_ok=True)


class Cluster(unittest.TestCase):
    """Computers a, b and c with their own daemons. Only rex and codex are replaced: the client,
    the daemons, socket locks, framing and all routing run in separate processes."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.nodes, self.panes = {}, {}
        self.addCleanup(self.shutdown)
        self.executable("rex", REX)
        (self.root / "tools").mkdir()
        for tool in ("sh", "cat", "sleep", "git"):
            (self.root / "tools" / tool).symlink_to(shutil.which(tool))
        self.executable("codex", r"""
import os, sys
from pathlib import Path
assert sys.argv[1:3] == ["queue", "--thread"] and sys.argv[4].startswith("--message=")
with (Path(os.environ["HOME"]) / "native").open("a") as out:
    print(sys.argv[3], sys.argv[4][10:], file=out)
""")

    def executable(self, name, contents):
        path = self.root / name
        path.write_text("#!" + sys.executable + "\n" + contents)
        path.chmod(0o700)

    def node(self, name, peers="", script=MESH, called=None):
        self.nodes[name] = script
        (self.root / name).mkdir(mode=0o700, exist_ok=True)
        for key, value in (("peers", peers), ("script", script), ("called", called or name)):
            (self.root / name / key).write_text(str(value))

    def env(self, host, **extra):
        return dict(HOME=str(self.root), MESH_HOST=(self.root / host / "called").read_text(),
                    MESH_HOME=str(self.root / host), MESH_SSH_HOSTS="",  # For earlier releases.
                    # Without the real rex, so that a daemon that outlives an interrupted test stays alone.
                    PATH=os.pathsep.join((str(self.root), str(self.root / "tools"))), PYTHONDONTWRITEBYTECODE="1", **extra)

    def pane(self, host, agent, **options):
        """The pane of an agent, by its label. A test names agents by label, which is unique on each host."""
        if (host, agent) not in self.panes:
            self.panes[host, agent] = Pane(self.root, agent, **options)
        return self.panes[host, agent]

    def command(self, host, *args, agent=None, env=(), text=None):
        """Run mesh as an agent, or as nobody."""
        line = [sys.executable, self.nodes[host], *args]
        if agent is None:
            return subprocess.run(line, env=self.env(host, **dict(env)), input=text, capture_output=True, text=True,
                                  timeout=40)
        pane = self.pane(host, agent)
        return pane.run(line, self.env(host, REX_BLOCK=pane.block, **dict(env)), text)

    def short(self, output):
        """Leave the block IDs out, so that agent-1b2c…@a reads agent@a."""
        for pane in self.panes.values():
            output = output.replace("-" + pane.block[6:], "")
        return output

    def run_mesh(self, host, *args, agent=None, error=False, raw=False, **options):
        # Earlier releases print JSON on request only.
        old = () if self.nodes[host] == MESH else ("--json",)
        result = self.command(host, *args, *old, agent=agent, **options)
        self.assertEqual(result.returncode != 0, error, (host, agent, args, result.stdout, result.stderr))
        try:
            return json.loads(result.stdout if raw else self.short(result.stdout))
        except ValueError:
            self.fail((args, result.stdout, result.stderr))

    def shutdown(self):
        for host in sorted(self.nodes, reverse=True):
            subprocess.run([sys.executable, self.nodes[host], "stop"], env=self.env(host), capture_output=True, timeout=20)
        for pane in self.panes.values():
            pane.exit()

    def join(self, host, agent, *args, **options):
        return self.run_mesh(host, "join", "--role", "specialist", "--description", "tests", *args, agent=agent, **options)

    def wait_for(self, read, condition, seconds=10):
        deadline = time.monotonic() + seconds
        last = read()
        while not condition(last) and time.monotonic() < deadline:
            time.sleep(0.1)
            last = read()
        self.assertTrue(condition(last), last)
        return last

    def roster(self, host):
        return {r["address"] for r in self.run_mesh(host, "list")}

    def inbox(self, host, agent):
        """The whole mailbox, also what was acknowledged and who came and went."""
        return self.run_mesh(host, "inbox", "--all", agent=agent)

    def typed(self, host, agent):
        """The lines submitted in a pane."""
        path, block = self.root / "typed", self.pane(host, agent).block
        rows = map(json.loads, path.read_text().splitlines()) if path.exists() else ()
        return [text for where, _, text in rows if where == block]

    def channel(self, host, agent, action, *args, error=False):
        return self.run_mesh(host, "channel", action, *args, agent=agent, error=error)

    def in_channel(self, host, channel, *agents):
        """Wait until a host sees exactly these agents in a channel. Without any, the channel is gone."""
        def read():
            return [sorted(r["agents"]) for r in self.run_mesh(host, "channels") if r["id"] == channel]
        self.wait_for(read, lambda rows: rows == ([sorted(agents)] if agents else []))


class Fake(Backend):
    """A backend without panes. What it says about an agent is what the test told it."""
    name = "fake"

    def __init__(self):
        self.gone, self.typed = set(), []
        # Panes that got a code, and the processes the kernel cannot place in a pane.
        self.asked, self.unplaced = [], set()
        # Processes whose agent Rex does not see yet.
        self.unseen = set()
        # How many of the next lines get lost.
        self.down = 0

    def require(self):
        pass

    def claims(self):
        return {}

    def hosts(self):
        return {}

    def proves(self, owner, caller):
        return owner == f"fake/{caller.pid}"

    async def find(self, caller, endpoint=None):
        if caller.pid in self.unseen:
            raise Gone("not there yet")
        return Found(endpoint or f"fake:{caller.pid}", f"fake/{caller.pid}", caller.claims["label"], "feature",
                     caller.pid not in self.unplaced)

    async def check(self, endpoint, owner):
        if endpoint in self.gone:
            raise Gone("gone")

    async def notify(self, endpoint, owner, line):
        await self.put(endpoint, owner, line, self.typed)

    async def type(self, endpoint, owner, line):
        await self.put(endpoint, owner, line, self.asked)

    async def put(self, endpoint, owner, line, lines):
        await self.check(endpoint, owner)
        if self.down:
            self.down -= 1
            raise MeshError("Rex is down")
        lines.append((endpoint, line))


def caller(label, pid):
    return Caller([Process(pid, 1, "claude")], {"label": label})
