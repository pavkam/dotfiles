"""fleet.py reads this computer and, through Rex, every other host, and leaves no block behind."""
import contextlib
import io
import json
import os
import re
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).parents[1]))
import fleet

SHELL = Path(__file__).parents[1]

MAC = """M darwin 1
M cores 8
M load 3.44 3.70
M cpu_idle 73
M mem_total 1600000
M pressure 2
M swap_mb 4096.00 1024.50
M page_size 100
M wired 1000
M anonymous 5000
M purgeable 1000
M compressed 3000
M disk_kb 1000 250
M done
"""
LINUX = """M linux 1
M cores 4
M load 0.94 1.89
M stat_a 100 0 100 700 100 0 0 0
M stat_b 130 0 120 740 110 0 0 0
M mem_kb 1000
M available_kb 600
M swap_total_kb 100
M swap_free_kb 40
M disk_kb 2000 500
M done
"""

# Every call Rex gets is logged. How a host behaves comes from scenario.json.
REX = r"""#!__PYTHON__
import json, os, re, sys, time
from pathlib import Path
root = Path(__file__).parent
args = sys.argv[1:]
# One write, since hosts are asked in parallel.
with (root / "calls").open("ab", buffering=0) as out:
    out.write((json.dumps(args) + "\n").encode())
world = json.loads((root / "scenario.json").read_text())
host = next((a.split("=", 1)[1] for a in args if a.startswith("--server=")), None)
kind = world["hosts"].get(host, "here")
if "hosts" in args:
    if world.get("discovery") == "fails":
        sys.exit("Error: secret detail")
    print(json.dumps({"home": {"reached": True}, "hosts": [{"host": {"label": label}} for label in world["hosts"]]}))
elif "server.status" in args:
    if kind == "offline":
        sys.exit("Error: connecting to Rex server: dial tcp: no such host")
    if kind == "denied":
        sys.exit("Error: connecting to Rex server: 403 Forbidden")
    print(json.dumps({"host_id": "me" if kind in ("here", "self") else host}))
elif "session.list" in args:
    print(json.dumps({"sessions": [] if kind == "empty" else [{"session_id": "session:1"}]}))
elif "session.new_block" in args:
    if kind == "refuses":
        sys.exit("Error: conflict: secret detail")
    (root / (host + ".command")).write_text(json.loads(args[-1])["options"]["command"][2])
    print(json.dumps({"block_id": "block:" + host}))
elif "capture" in args:
    mark = re.search("^m=(.*)$", (root / (host + ".command")).read_text(), re.M).group(1)
    if kind == "hangs":
        print(mark + " linux 1")
    elif kind == "garbage":
        print("secret detail\n" + mark + " done")
    else:
        print((root / "linux").read_text().replace("M ", mark + " "))
elif "close" not in args:
    sys.exit("unexpected")
""".replace("__PYTHON__", sys.executable)


class Parsing(unittest.TestCase):
    def test_mac(self):
        self.assertEqual(fleet.parse(MAC, "M", fleet.METRICS), {
            "cores": 8, "cpu_pct": 27.0, "load_1m": 3.44, "load_5m": 3.7,
            # App (anonymous less purgeable), wired and compressed: 8000 pages of 100 bytes.
            "mem_used_pct": 50.0, "mem_pressure": "warning", "mem_total_bytes": 1600000, "mem_used_bytes": 800000,
            "swap_total_bytes": 4294967296, "swap_used_bytes": 1074266112,
            "disk_used_pct": 75.0, "disk_free_bytes": 256000, "disk_total_bytes": 1024000})

    def test_linux(self):
        fields = fleet.parse(LINUX, "M", fleet.METRICS)
        # 100 ticks passed, 50 of them idle or waiting for the disk.
        self.assertEqual((fields["cpu_pct"], fields["mem_used_pct"], fields["mem_pressure"], fields["disk_used_pct"]),
                         (50.0, 40.0, None, 75.0))
        self.assertEqual(fields["swap_used_bytes"], 60 * 1024)

    def test_nothing_is_made_up(self):
        for output in ("", MAC.replace("M done\n", ""), MAC.replace("M cpu_idle 73\n", ""),
                       MAC.replace("M disk_kb 1000 250", "M disk_kb 0 0"), MAC.replace("M load 3.44 3.70", "M load"),
                       MAC.replace("M cores 8", "M cores eight"), MAC.replace("M darwin 1\n", "")):
            self.assertIsNone(fleet.parse(output, "M", fleet.METRICS), output)

    def test_numbers_too_large_to_be_real(self):
        for line in MAC.splitlines()[1:-1] + LINUX.splitlines()[1:-1]:
            sample = MAC if line in MAC.splitlines() else LINUX
            key = line.split()[1]
            for token in ("9" * 400, "9" * 30):
                bad = sample.replace(line, " ".join(["M", key] + [token] * len(line.split()[2:])))
                self.assertIsNone(fleet.parse(bad, "M", fleet.METRICS), key)

    def test_four_hosts_fit_80_columns(self):
        host = dict(fleet.parse(MAC, "M", fleet.METRICS), local=False, online=True, cores=128, cpu_pct=100.0,
                    load_1m=174.84, load_5m=129.88, mem_used_pct=100.0, mem_total_bytes=512 << 30,
                    swap_used_bytes=999 << 20, disk_used_pct=100.0, disk_free_bytes=999 << 30)
        hosts = [dict(host, name=name) for name in ("Northwind", "Zephyr", "Harborview")]
        hosts.append({"name": "Echo", "local": False, "online": True, "error": "probe_timeout"})
        lines = fleet.table({"hosts": hosts}, fleet.METRICS).splitlines()
        self.assertLessEqual(max(map(len, lines)), 80, lines)

    def test_only_what_was_asked(self):
        self.assertEqual(set(fleet.parse(MAC, "M", ["disk"])), {"disk_used_pct", "disk_free_bytes", "disk_total_bytes"})
        self.assertNotIn("iostat", fleet.script(["mem"], "M"))

    def test_this_computer(self):
        fields = fleet.probe_local(fleet.METRICS, time.monotonic() + 20)
        self.assertGreater(fields["cores"], 0)
        self.assertGreater(fields["mem_used_bytes"], 0)
        self.assertGreater(fields["disk_free_bytes"], 0)


# What Rex 1.0.1 prints, and the forms a refusal takes.
DIAL = ('connecting to API control: failed to WebSocket dial: failed to send handshake request: '
        'Get "https://127.0.0.1:403/api/control": dial tcp 127.0.0.1:403: connect: connection refused')
FAILURES = (
    ('Error: host "Forbidden 403" could not be reached:\n  https://127.0.0.1:403: ' + DIAL, "unreachable"),
    ("Error: connecting to Rex server https://127.0.0.1:403: " + DIAL, "unreachable"),
    ("Error: no Rex server is running at /tmp/unauthorized/403.sock, and autostart is disabled", "unreachable"),
    ('Error: host "Lab" could not be reached:\n  https://lab.invalid: connecting to API control: failed to '
     'WebSocket dial: expected handshake response status code 101 but got 403', "denied"),
    ("Error: connecting to Rex server: 401 Unauthorized", "denied"),
    ('Error: host "Lab" could not be reached:\n  http://127.0.0.1:35137: connecting to API control: '
     'server returned 401 Unauthorized', "denied"),
    ('Error: host "Lab" could not be reached:\n  http://127.0.0.1:35137: connecting to API control: '
     'server returned 403 Forbidden', "denied"),
    ("Error: connecting to Rex server: dial unix /tmp/rex.sock: connect: permission denied", "denied"),
    ("Error: conflict: too many blocks", "rex_error"),
)


class Failures(unittest.TestCase):
    def test_what_rex_says_decides_how_a_host_is(self):
        rex = fleet.Rex("rex", time.monotonic() + 5, "Lab")
        for message, code in FAILURES:
            with mock.patch.object(rex, "call", lambda *args: (4, "", message)):
                with self.assertRaises(fleet.Failed) as raised:
                    rex.api("server.status")
            self.assertEqual((raised.exception.code, raised.exception.online), (code, code != "unreachable"), message)


class Fleet(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        (self.root / "rex").write_text(REX)
        (self.root / "rex").chmod(0o755)
        (self.root / "linux").write_text(LINUX)
        for patch in (mock.patch.dict(os.environ, PATH=str(self.root) + os.pathsep + os.environ["PATH"]),
                      mock.patch.object(fleet, "PROBE", 1.5),
                      mock.patch.object(fleet, "probe_local", lambda metrics, deadline: {"cores": 2})):
            patch.start()
            self.addCleanup(patch.stop)

    def world(self, discovery=None, **hosts):
        (self.root / "scenario.json").write_text(json.dumps({"hosts": hosts, "discovery": discovery}))

    def calls(self, word):
        return [call for call in map(json.loads, (self.root / "calls").read_text().splitlines()) if word in call]

    def test_every_host_says_how_it_is(self):
        self.world(Up="ok", Gone="offline", Bare="empty", Locked="denied", Full="refuses", Slow="hangs",
                   Odd="garbage", Me="self")
        report = fleet.collect()
        self.assertNotIn("error", report)
        hosts = {host.pop("name"): host for host in report["hosts"][1:]}
        self.assertEqual(report["hosts"][0]["local"], True)
        self.assertNotIn("Me", hosts)
        self.assertEqual(hosts["Up"]["cpu_pct"], 50.0)
        self.assertEqual(hosts["Gone"], {"local": False, "online": False, "error": "unreachable"})
        for name, error in (("Bare", "no_session"), ("Locked", "denied"), ("Full", "probe_failed"),
                            ("Slow", "probe_timeout"), ("Odd", "probe_failed")):
            self.assertEqual(hosts[name], {"local": False, "online": True, "error": error}, name)
        self.assertNotIn("secret", json.dumps(report))
        # Each block that was made is closed, by its own id, and no session is made.
        closed = sorted(call[-1] for call in self.calls("close"))
        self.assertEqual(closed, ["block:Odd", "block:Slow", "block:Up"])
        self.assertEqual(self.calls("session.create"), [])
        options = json.loads(self.calls("session.new_block")[0][-1])["options"]
        self.assertEqual((options["shell"], options["login"]), ("none", False))
        self.assertEqual(options["exit"], {"on_completion": True, "quick_exit_threshold_ms": 0})
        self.assertTrue(options["command"][2].endswith("exec sleep 15\n"))
        for call in self.calls("api") + self.calls("capture"):
            self.assertIn("--autostart=false", call)
            self.assertIn("--timeout", call)

    def main(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), mock.patch.object(signal, "signal"):
            status = fleet.main(["status"] + list(args))
        return status, out.getvalue(), err.getvalue()

    def test_table_is_for_people_and_json_the_default(self):
        self.world(Up="ok", Gone="offline")
        status, out, _ = self.main("--human", "--cpu")
        self.assertEqual(status, 0)
        self.assertIn("LOAD 1m/5m", out)
        self.assertNotIn("DISK", out)
        self.assertRegex(out, r"Gone +unreachable +-")
        self.assertNotIn("\x1b", out)
        for args in (("--json", "--disk", "--mem"), ("--disk", "--mem")):
            status, out, err = self.main(*args)
            up = json.loads(out)["hosts"][1]
            self.assertEqual((status, err), (0, ""))
            self.assertNotIn("cpu_pct", up)
            self.assertEqual((up["name"], up["mem_pressure"], up["disk_used_pct"]), ("Up", None, 75.0))

    def test_human_goes_before_or_after_the_subcommand_and_beats_json(self):
        self.world(Up="ok")
        for argv in (["--human", "status", "--disk"], ["status", "--disk", "--human"], ["--json", "status", "--human", "--disk"],
                     ["--human", "status", "--json", "--disk"]):
            with contextlib.redirect_stdout(io.StringIO()) as out, mock.patch.object(signal, "signal"):
                self.assertEqual(fleet.main(argv), 0)
            self.assertTrue(out.getvalue().startswith("HOST"), argv)

    def test_a_usage_error_is_json_unless_human(self):
        for argv, stream in ((["status", "--nope"], "out"), (["--human", "status", "--nope"], "err")):
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), self.assertRaises(SystemExit) as stop:
                fleet.main(argv)
            self.assertEqual(stop.exception.code, 2)
            if stream == "out":
                self.assertEqual((list(json.loads(out.getvalue())), err.getvalue()), (["error"], ""))
            else:
                self.assertEqual(out.getvalue(), "")
                self.assertIn("unrecognized arguments", err.getvalue())

    def test_the_table_is_colored_on_a_terminal_only(self):
        class Terminal(io.StringIO):
            def isatty(self):
                return True

        host = dict(fleet.parse(MAC, "M", fleet.METRICS), local=False, online=True, name="Up\x1b[31m\x07")
        report = {"hosts": [host, {"name": "Gone", "local": False, "online": False, "error": "unreachable"}]}
        with mock.patch.dict(os.environ, {"TERM": "xterm"}, clear=False):
            os.environ.pop("NO_COLOR", None)
            colored = fleet.table(report, fleet.METRICS, Terminal())
            plain = fleet.table(report, fleet.METRICS, io.StringIO())
            os.environ["NO_COLOR"] = "1"
            self.assertEqual(fleet.table(report, fleet.METRICS, Terminal()), plain)
        self.assertIn("\x1b[", colored)
        for text in (colored, plain):
            self.assertNotIn("\x07", text)
        self.assertIn("Up\x1b[0m", colored)
        self.assertNotIn("\x1b", plain)
        self.assertEqual(re.sub(r"\x1b\[[0-9;]*m", "", colored), plain)

    def test_hosts_that_cannot_be_listed_are_an_error(self):
        self.world(discovery="fails", Up="ok")
        status, out, err = self.main("--json")
        report = json.loads(out)
        self.assertEqual((status, report["error"], len(report["hosts"])), (0, "discovery", 1))
        self.assertEqual(err, "")
        status, out, err = self.main("--human")
        self.assertEqual(status, 1)
        self.assertIn("could not be listed", err)
        self.assertNotIn("secret", out + err)
        with mock.patch.object(fleet, "find_rex", lambda: None):
            status, out, _ = self.main()
            self.assertEqual(self.main("--human")[0], 1)
        self.assertEqual((status, json.loads(out)["error"], len(json.loads(out)["hosts"])), (0, "discovery", 1))

    def test_this_computer_failing_is_still_a_row(self):
        self.world()

        def fails(metrics, deadline):
            raise fleet.Failed("probe_failed")

        with mock.patch.object(fleet, "probe_local", fails):
            host = fleet.collect()["hosts"][0]
        del host["name"]
        self.assertEqual(host, {"local": True, "online": True, "error": "probe_failed"})

    def test_an_interrupt_closes_the_block(self):
        self.world(Slow="hangs")
        process = subprocess.Popen([sys.executable, str(SHELL / "fleet.py"), "status", "--disk"],
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(process.kill)
        end = time.monotonic() + 8
        while time.monotonic() < end and not ((self.root / "calls").exists() and self.calls("capture")):
            time.sleep(0.05)
        process.send_signal(signal.SIGTERM)
        process.communicate(timeout=10)
        self.assertEqual(process.returncode, 130)
        self.assertEqual([call[-1] for call in self.calls("close")], ["block:Slow"])


if __name__ == "__main__":
    unittest.main()
