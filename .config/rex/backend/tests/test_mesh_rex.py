"""Optional integration with real Rex servers. MESH_TEST_REX=1 requires rex.

Three private servers stand in for three computers. They listen on Unix sockets in a
temporary folder and save nothing outside it. Only the panes with agents are fake.
"""
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mesh_rig import REPO, REX, Pane  # noqa: E402

# A server expands ~ to the home directory of the account, where the real mailbox is. Point it to the test.
WRAPPER = """#!{python}
import os, sys
args = sys.argv[1:]
if "-S" not in args and "hosts" not in args:
    os.execv({fake!r}, [{fake!r}, *args])
if "-S" in args:
    args = [a.replace(":~/", ":{root}/" + args[args.index("-S") + 1] + "/") for a in args]
os.execv({rex!r}, ["rex", *args])
"""


@unittest.skipUnless(os.environ.get("MESH_TEST_REX") == "1" and shutil.which("rex"), "set MESH_TEST_REX=1 to run Rex servers")
class RealRex(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.rex = shutil.which("rex")
        self.servers = {}
        for node in "abc":
            binary = self.root / node / ".local/bin"
            binary.mkdir(parents=True)
            (self.root / node / "run").mkdir(mode=0o700)
            (binary / "mesh").symlink_to(REPO / ".config/rex/plugins/mesh/mesh")
            fake = binary / "fake-rex"
            fake.write_text("#!" + sys.executable + "\n" + REX)
            (binary / "rex").write_text(WRAPPER.format(python=sys.executable, fake=str(fake), root=self.root, rex=self.rex))
            for path in (fake, binary / "rex"):
                path.chmod(0o700)
            self.serve(node)
        for node in "ac":
            self.control("b", "hosts", "add", node, f"unix://{self.root}/{node}/run/rex/server.sock")
        self.panes = {node: Pane(self.root / node, label) for node, label in (("a", "lead"), ("c", "writer"))}
        for pane in self.panes.values():
            self.addCleanup(pane.exit)
        for node in "acb":
            self.addCleanup(self.mesh, node, "stop")

    def env(self, node):
        home = self.root / node
        return dict(PATH=f"{home}/.local/bin:{Path(sys.executable).parent}:/usr/bin:/bin", HOME=str(home), MESH_HOST=node,
                    XDG_RUNTIME_DIR=str(home / "run"), TERM="xterm-256color", SHELL="/bin/sh")

    def control(self, node, *args):
        return subprocess.run([self.rex, "--autostart=false", *args], env=self.env(node), check=True, capture_output=True,
                              text=True, timeout=20).stdout

    def serve(self, node):
        server = subprocess.Popen([self.rex, "server", "run", "--state-dir", self.root / node / "state", "--config", os.devnull],
                                  env=self.env(node), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.servers[node] = server
        self.addCleanup(self.close_server, server)
        for _ in range(100):
            if (self.root / node / "run/rex/server.sock").exists():
                break
            time.sleep(0.05)
        if not json.loads(self.control(node, "ls", "--json"))["sessions"]:
            self.control(node, "new", "Main")

    def close_server(self, server):
        if server.poll() is None:
            server.terminate()
            server.wait(timeout=10)

    def mesh(self, node, *args):
        line = [self.root / node / ".local/bin/mesh", *args]
        if node in self.panes:
            result = self.panes[node].run(line, dict(self.env(node), REX_BLOCK=self.panes[node].block))
        else:
            result = subprocess.run(line, capture_output=True, text=True, env=self.env(node), timeout=20)
        self.assertEqual(result.returncode, 0, (args, result.stderr, result.stdout))
        return json.loads(result.stdout)

    def forwards(self, node):
        return json.loads(self.control(node, "forward", "ls", "--json"))["forwards"]

    def linked(self):
        for _ in range(150):
            if self.mesh("a", "routes").get("c") == ["a", "b", "c"] and "a" in self.mesh("c", "routes"):
                return
            time.sleep(0.1)
        self.fail(self.mesh("b", "status"))

    def test_worker_starts_through_a_direct_forward_once_in_the_right_checkout(self):
        # A registered requester on b, a real destination Rex on c, no model usage.
        self.panes["b"] = Pane(self.root / "b", "requester")
        self.addCleanup(lambda: self.panes.pop("b").exit())
        binary = self.root / "c/.local/bin"
        (binary / "rex").unlink()
        (binary / "rex").symlink_to(self.rex)
        worker = binary / "claude"
        worker.write_text("#!/bin/sh\nprintf '%s\\n' \"$PWD\" \"$MESH_DESCRIPTION\" \"$@\" > started\nexec sleep 60\n")
        worker.chmod(0o700)
        checkout = self.root / "c/Project Space"
        (checkout / ".git").mkdir(parents=True)
        self.mesh("a", "start")
        self.mesh("c", "start")
        self.mesh("b", "join", "--role", "lead", "--description", "Request a worker")
        self.linked()
        for _ in range(60):
            if self.mesh("c", "list"):
                break
            time.sleep(0.1)
        args = ["spawn", "c", "--harness", "claude", "--cwd", str(checkout), "--workspace", "release-check",
                "--description", "Check the release", "--id", "one", "--brief", "Only the worker reads this"]
        self.assertEqual(self.mesh("b", *args, "--dry-run")["status"], "ready")
        made = self.mesh("b", *args)
        self.assertEqual(made["status"], "created", made)
        self.assertEqual(self.mesh("b", *args), made)
        for _ in range(60):
            if (checkout / "started").exists():
                break
            time.sleep(0.1)
        started = (checkout / "started").read_text()
        self.assertEqual(started.splitlines()[:2], [str(checkout), "Check the release"])
        self.assertIn("mesh brief " + made["id"], started)
        self.assertNotIn(args[-1], started)
        info = self.mesh("b", "inspect", "c")
        self.assertEqual([s["workspace"] for s in info["sessions"]].count("release-check"), 1)
        self.assertEqual(len(self.forwards("c")), 1)
        self.control("c", "kill", made["session_id"])

    def test_only_middle_host_can_dial(self):
        self.mesh("a", "join", "--role", "lead", "--description", "Check the release")
        self.mesh("c", "join", "--role", "writer", "--description", "Check the release")
        self.mesh("b", "start")
        self.linked()
        self.assertEqual([len(self.forwards(node)) for node in "ac"], [1, 1])
        self.assertEqual(self.mesh("b", "status")["links"], {"a": "outbound", "c": "outbound"})
        for node in "ac":
            self.assertEqual(self.mesh(node, "status")["links"], {"b": "inbound"})
        sent = self.mesh("a", "send", "writer", "ping")
        self.mesh("c", "ack", sent["id"])
        self.assertEqual(self.mesh("a", "receipt", sent["id"])["status"], "acknowledged")
        self.mesh("c", "send", "lead", "x" * 4000)
        self.assertEqual(self.mesh("a", "inbox")[-1]["message"], "x" * 4000)
        # The computer between them stores neither message, and its pane shows both.
        for _ in range(50):
            posts = self.mesh("b", "overview")["posts"]
            if [p["to"][0]["status"] for p in posts] == ["read", "acknowledged"]:
                break
            time.sleep(0.1)
        self.assertEqual([(p["message"], p["cut"], p["to"][0]["status"]) for p in posts],
                         [("x" * 300, True, "read"), ("ping", False, "acknowledged")])
        self.assertEqual(self.mesh("b", "text", posts[0]["id"]), {"message": "x" * 4000})
        # A Rex server that restarts takes its forwards along. The link comes back.
        self.close_server(self.servers["a"])
        self.serve("a")
        for _ in range(100):
            if "a" not in self.mesh("b", "status")["links"]:
                break
            time.sleep(0.1)
        self.linked()
        self.mesh("b", "stop")
        self.assertEqual([self.forwards(node) for node in "ac"], [[], []])

    def ours(self, node):
        """The forwards that this node's daemon runs."""
        found = subprocess.run(["ps", "-A", "-ww", "-o", "args="], capture_output=True, text=True).stdout.splitlines()
        return [line for line in found if f"{self.root}/{node}/" in line and " forward new " in line and "sh -c" not in line]

    def test_a_killed_daemon_leaves_no_forwards(self):
        self.mesh("a", "join", "--role", "lead", "--description", "Check the release")
        self.mesh("c", "join", "--role", "writer", "--description", "Check the release")
        for _ in range(3):
            pid = self.mesh("b", "start")["pid"]
            self.linked()
            os.kill(pid, signal.SIGKILL)
            for _ in range(50):
                if not self.ours("b"):
                    break
                time.sleep(0.1)
            self.assertEqual(self.ours("b"), [])
        self.mesh("b", "start")
        self.linked()
        self.assertEqual([len(self.forwards(node)) for node in "ac"], [1, 1])

    def test_a_computer_that_sleeps_keeps_one_forward(self):
        self.mesh("a", "join", "--role", "lead", "--description", "Check the release")
        self.mesh("c", "join", "--role", "writer", "--description", "Check the release")
        self.mesh("b", "start")
        self.linked()
        for _ in range(2):
            os.kill(self.servers["a"].pid, signal.SIGSTOP)
            try:
                for _ in range(700):
                    if "a" not in self.mesh("b", "status")["links"]:
                        break
                    time.sleep(0.1)
                # Long enough for the forward to be killed and a dial to fail.
                time.sleep(6)
            finally:
                os.kill(self.servers["a"].pid, signal.SIGCONT)
            for _ in range(600):
                if "a" in self.mesh("b", "status")["links"]:
                    break
                time.sleep(0.1)
            self.linked()
            self.assertEqual([f.get("state", f.get("status")) for f in self.forwards("a")], ["active"], self.forwards("a"))

    def test_a_dial_wakes_the_other_computer_unless_mesh_was_stopped_there(self):
        self.mesh("c", "start")
        self.mesh("c", "stop")
        self.mesh("b", "start")
        for _ in range(100):
            status = self.mesh("b", "status")
            if "a" in status["links"] and "c" in status["errors"]:
                break
            time.sleep(0.1)
        self.assertEqual(status["links"], {"a": "outbound"})
        self.assertIn("Mesh does not answer on c", status["errors"]["c"])
        self.assertEqual(self.mesh("c", "status"), {"running": False})
        self.mesh("c", "start")
        self.linked()


if __name__ == "__main__":
    unittest.main()
