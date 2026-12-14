"""The host module that lib/ui/host.lua asks about panes' machines."""
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from rexbackend import host


@unittest.skipUnless(os.path.isdir("/proc/self/fd"), "needs /proc")
class HostTests(unittest.TestCase):
    def test_client_port_finds_a_tcp_socket_of_the_process(self):
        with socket.socket() as server, socket.socket() as client:
            server.bind(("127.0.0.1", 0))
            server.listen()
            client.connect(server.getsockname())
            ports = {server.getsockname()[1], client.getsockname()[1]}
            self.assertIn(host.client_port(os.getpid()), ports)

    def test_session_reports_layers_started_from_that_client_port(self):
        with TemporaryDirectory() as tmp:
            fake = Path(tmp) / "ssh"
            fake.symlink_to(shutil.which("sleep"))
            env = dict(os.environ, SSH_CONNECTION="192.0.2.1 54321 192.0.2.2 22")
            child = subprocess.Popen([str(fake), "30"], env=env)
            try:
                for _ in range(50):
                    if host.comm(child.pid) == "ssh":
                        break
                    subprocess.run(["sleep", "0.02"])
                records = host.session(54321)
                self.assertIn(("%d %d\0" % (child.pid, os.getpid())).encode() + str(fake).encode() + b"\0", records)
                self.assertTrue(records.endswith(b"S 0\1"))
                self.assertNotIn(b"%d " % child.pid, host.session(54322))
            finally:
                child.kill()
                child.wait()

    def test_free_port(self):
        self.assertGreater(host.free_port(), 0)


if __name__ == "__main__":
    unittest.main()
