"""Optional loopback integration. MESH_TEST_SSH=1 requires ssh, ssh-keygen and sshd.

Two private sshd processes stand in for inbound-only hosts. They listen only on
loopback and accept a throwaway key for one forced command. No user SSH config,
known_hosts, authorized_keys, SSH agent or system service is changed.
"""
import json
import os
import pwd
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mesh_rig import REX, SHELL, Pane  # noqa: E402


@unittest.skipUnless(os.environ.get("MESH_TEST_SSH") == "1", "set MESH_TEST_SSH=1 to run loopback sshd")
class OpenSSH(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.config = self.root / "ssh_config"
        self.hosts = self.root / "known_hosts"
        for key in ("host", "client"):
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "mesh-test",
                            "-f", str(self.root / key)], check=True)
        for node in "abc":
            binary = self.root / node / ".local/bin"
            binary.mkdir(parents=True)
            (binary / "mesh").symlink_to(SHELL / "mesh.py")
            (binary / "rex").write_text("#!" + sys.executable + "\n" + REX)
            (binary / "rex").chmod(0o700)
        wrapper = self.root / "ssh"
        wrapper.write_text(f"""#!/bin/sh
echo "$$" >> {shlex.quote(str(self.root / 'dials'))}
exec {shlex.quote(shutil.which('ssh'))} -F {shlex.quote(str(self.config))} "$@"
""")
        wrapper.chmod(0o700)
        for node in "ac":
            self.listen(node)
        self.panes = {node: Pane(self.root / node, label) for node, label in (("a", "lead"), ("c", "writer"))}
        for pane in self.panes.values():
            self.addCleanup(pane.exit)
        for node in "acb":
            self.addCleanup(self.mesh, node, "stop")

    def listen(self, node):
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        hostkey = (self.root / "host.pub").read_text().strip()
        with self.hosts.open("a") as out:
            print(f"[127.0.0.1]:{port} {hostkey}", file=out)
        with self.config.open("a") as out:
            print(f"""Host {node}
  HostName 127.0.0.1
  Port {port}
  User {pwd.getpwuid(os.getuid()).pw_name}
  IdentityFile "{self.root}/client"
  IdentitiesOnly yes
  UserKnownHostsFile "{self.hosts}"
  GlobalKnownHostsFile /dev/null
""", file=out)
        script = self.root / node / "bridge"
        script.write_text(f"""#!/bin/sh
[ "$SSH_ORIGINAL_COMMAND" = 'exec "$HOME/.local/bin/mesh" bridge' ] || exit 1
export HOME={shlex.quote(str(self.root / node))} MESH_HOST={node} MESH_SSH_HOSTS=''
export PATH={shlex.quote(str(self.root / node / '.local/bin'))}:{shlex.quote(str(Path(sys.executable).parent))}:/usr/bin:/bin
unset XDG_STATE_HOME MESH_HOME ZDOTDIR
exec "$HOME/.local/bin/mesh" bridge
""")
        script.chmod(0o700)
        config = self.root / node / "sshd_config"
        config.write_text(f"""ListenAddress 127.0.0.1
Port {port}
HostKey "{self.root}/host"
PidFile "{self.root}/{node}/sshd.pid"
AuthorizedKeysFile "{self.root}/client.pub"
PasswordAuthentication no
KbdInteractiveAuthentication no
AuthenticationMethods publickey
UsePAM no
StrictModes no
DisableForwarding yes
PermitTTY no
PermitUserRC no
ForceCommand {shlex.quote(str(script))}
""")
        daemon = subprocess.Popen([shutil.which("sshd") or "/usr/sbin/sshd", "-D", "-e", "-f", str(config)],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        self.addCleanup(self.close_server, daemon)
        for _ in range(60):
            if daemon.poll() is not None:
                self.fail(daemon.stderr.read().decode())
            if (self.root / node / "sshd.pid").exists():
                break
            time.sleep(0.05)

    def close_server(self, daemon):
        if daemon.poll() is None:
            daemon.terminate()
            daemon.wait(timeout=5)
        daemon.stderr.close()

    def mesh(self, node, *args):
        env = dict(PATH=f"{self.root / node}/.local/bin:{self.root}:{Path(sys.executable).parent}:/usr/bin:/bin",
                   HOME=str(self.root / node),
                   MESH_HOST=node, MESH_SSH_HOSTS="a c" if node == "b" else "")
        line = [self.root / node / ".local/bin/mesh", *args]
        if node in self.panes:
            result = self.panes[node].run(line, dict(env, REX_BLOCK=self.panes[node].block))
        else:
            result = subprocess.run(line, capture_output=True, text=True, env=env, timeout=20)
        self.assertEqual(result.returncode, 0, (args, result.stderr, result.stdout))
        return json.loads(result.stdout)

    def test_only_middle_host_can_dial(self):
        self.mesh("a", "join", "--role", "lead")
        self.mesh("c", "join", "--role", "writer")
        self.mesh("b", "start")
        for _ in range(70):
            if self.mesh("a", "routes").get("c") == ["a", "b", "c"] and "a" in self.mesh("c", "routes"):
                break
            time.sleep(0.1)
        else:
            self.fail(self.mesh("b", "status"))
        self.assertEqual(self.mesh("b", "status")["links"], {"a": "outbound", "c": "outbound"})
        for node in "ac":
            self.assertEqual(self.mesh(node, "status")["links"], {"b": "inbound"})
        sent = self.mesh("a", "send", "writer", "ping")
        self.mesh("c", "ack", sent["id"])
        self.assertEqual(self.mesh("a", "receipt", sent["id"])["status"], "acknowledged")
        self.mesh("c", "send", "lead", "pong")
        self.assertEqual(self.mesh("a", "inbox")[-1]["message"], "pong")
        self.assertEqual(len((self.root / "dials").read_text().splitlines()), 2)
