"""Run with python3 -B -m unittest discover -s backend/tests from .config/rex."""

import os
from pathlib import Path
import re
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from rexbackend import activity


def sections(text):
    found, current = {}, None
    for line in text.split("\n"):
        match = re.fullmatch(r"@@(\w+)", line)
        if match:
            current = found.setdefault(match.group(1), [])
        elif current is not None:
            current.append(line)
    return found


class Fake:
    """Answers activity.run with canned output per program and records argv."""

    def __init__(self, outputs):
        self.outputs, self.calls = outputs, []

    def __call__(self, argv, merge=False):
        self.calls.append(argv)
        answer = self.outputs.get(argv[0])
        if answer is None:
            return None
        return answer if isinstance(answer, tuple) else (answer, 0)


class FormatTests(unittest.TestCase):
    def test_span_matches_ps_etime(self):
        self.assertEqual(activity.span(5), "00:05")
        self.assertEqual(activity.span(3725), "01:02:05")
        self.assertEqual(activity.span(2 * 86400 + 61), "2-00:01:01")

    def test_lstart_matches_ps_in_utc_on_any_host(self):
        self.assertEqual(activity.lstart(1735689600), "Wed Jan  1 00:00:00 2025")
        self.assertEqual(activity.lstart(1751328000), "Tue Jul  1 00:00:00 2025")
        with patch.dict(activity.ENV, TZ="America/New_York"), patch.object(activity.subprocess, "run") as run:
            run.return_value.stdout = b""
            for fields in (activity.FIELDS, activity.ARGS, ["-o", "lstart=", "-o", "user="]):
                activity.run(["/bin/ps"] + fields)
                self.assertEqual(run.call_args[1]["env"]["TZ"], "UTC0")
            activity.run(["/bin/ps", "-o", "args="])
            self.assertEqual(run.call_args[1]["env"]["TZ"], "America/New_York")

    def test_tree_has_descendants_and_eight_ancestors(self):
        parents = {pid: pid - 1 for pid in range(1, 21)}
        parents.update({100: 15, 101: 100, 200: 3})
        tree = activity.tree_of(parents, 15)
        self.assertEqual(tree, set(range(7, 21)) | {100, 101})
        self.assertNotIn(200, tree)
        self.assertEqual(activity.tree_of(parents, 15, ancestors=False), {15, 16, 17, 18, 19, 20, 100, 101})


class PortsTests(unittest.TestCase):
    def ports(self, args, have, outputs):
        fake = Fake(outputs)
        with patch.object(activity, "run", fake), \
                patch.object(activity.shutil, "which", lambda name: name if name in have else None):
            return "".join(activity.ports(args)), fake.calls

    def test_linux_prefers_ss_and_reads_forwards(self):
        text, calls = self.ports(["Linux", "s1"], {"ss", "lsof"},
                                 {"ss": "tcp LISTEN 0 1 0.0.0.0:8000 *:*\n", "rex": '{"forwards":[]}\n'})
        self.assertEqual(text, '@@ss\ntcp LISTEN 0 1 0.0.0.0:8000 *:*\n\n@@forwards\n{"forwards":[]}\n')
        self.assertEqual(calls[-1], ["rex", "forward", "ls", "-s", "s1", "--json"])

    def test_mac_prefers_lsof_and_reports_rex_errors(self):
        text, calls = self.ports(["Darwin", "s1"], {"ss", "lsof"},
                                 {"lsof": "p1\0", "rex": ("no session\n", 1)})
        self.assertTrue(text.startswith("@@lsof\np1\0\n@@forwarderror\nno session\n"))
        self.assertEqual(calls[0], activity.LSOF)

    def test_remote_has_no_forwards(self):
        text, calls = self.ports(["Linux", "", "remote"], {"lsof"}, {"lsof": ""})
        self.assertEqual(text, '@@lsof\n\n@@forwards\n{"forwards":[]}\n')
        self.assertEqual(calls, [activity.LSOF])

    def test_agent_listeners(self):
        fake = Fake({"lsof": "COMMAND PID\n"})
        with patch.object(activity, "run", fake), \
                patch.object(activity.shutil, "which", lambda name: name if name == "lsof" else None):
            self.assertEqual("".join(activity.listeners([])), "@@lsof\nCOMMAND PID\n")


class SessionTests(unittest.TestCase):
    # pid ppid uid tty etimes comm
    TABLE = "\n".join([
        "  10     1 0 ?     900 sshd",
        "  11    10 501 pts/1 300 -zsh",
        "  12    10 501 pts/2 100 -bash",
        "  13    10 501 ?     50 bash",
        "  14    12 501 pts/2 90 python3",
        "  15    10 0 pts/3 20 -zsh",
    ])

    def root(self, port="", cwd="", previous="", shared=False, matches=(), links=None, proc=True):
        links = links or {}

        def readlink(path):
            if path in links:
                return links[path]
            raise OSError
        with patch.object(activity, "output", lambda argv: self.TABLE), \
                patch.object(activity.os.path, "isdir", lambda path: proc and path == "/proc/self"), \
                patch.object(activity, "ssh_matches", lambda p: list(matches)), \
                patch.object(activity.os, "getuid", lambda: 501), \
                patch.object(activity.os, "getpid", lambda: 14), \
                patch.object(activity.os, "readlink", readlink):
            return activity.session_root(port, cwd, previous, shared, False)

    def test_newest_interactive_shell_under_sshd(self):
        # 12 is our own connection's shell (pid 14's parent), 13 has no terminal
        # and 15 belongs to another user: 11 is the only candidate.
        self.assertEqual(self.root(), "11")

    def test_port_match_previous_and_folder(self):
        # Here pid 14 is not under 12, so 12, the newest shell, qualifies too.
        self.TABLE = self.TABLE.replace("  14    12", "  14     1")
        self.assertEqual(self.root(), "12")
        self.assertEqual(self.root(port="5000", matches=[11]), "11")
        self.assertEqual(self.root(port="5000", matches=[11], proc=False), "12")
        self.assertEqual(self.root(port="5000", matches=[11, 12], shared=True), "12")
        self.assertEqual(self.root(previous="11"), "11")
        self.assertEqual(self.root(cwd="/work", links={"/proc/11/cwd": "/work"}), "11")


@unittest.skipUnless(activity.linux(), "reads /proc")
class LinuxTests(unittest.TestCase):
    def test_a_command_line_is_one_line(self):
        for raw, line in (("/bin/x\0--token\0one\n@@two\r\n3 four\0", "/bin/x --token one @@two 3 four"),
                          ("/bin/x\0\0y\0", "/bin/x  y"), ("", "[x]")):
            with patch.object(activity, "read", lambda path, raw=raw: raw):
                self.assertEqual(activity.command_line(1, "x"), line)

    def test_pass_reads_this_process_tree_from_proc(self):
        me = os.getpid()
        text = "".join(activity.process_pass(["pane", str(me), "", "", "", str(me)]))
        table, rest = text.split("@@args\n", 1)
        rows = {line.split()[0]: line for line in table.splitlines() if line[:1].isdigit()}
        self.assertRegex(rows[str(me)], r"^%d %d [\d.]+ \d+ \d+ \S+ \S+ @\d+ python" % (me, os.getppid()))
        self.assertIn(str(os.getppid()), rows, "The chain above the root is listed for Ancestry")
        self.assertRegex(table, r"(?m)^=.*\b%d\b" % me)
        self.assertRegex(table, r"(?m)^~@\d+ \S+ \d+ -?\d+ \d+ \S+ \S+$")
        self.assertRegex(rest, r"(?m)^%d \w{3} \w{3} [ \d]\d [\d:]{8} \d{4} \S*python" % me)
        self.assertIn("q/proc/%d/cwd\0%s\0" % (me, os.getcwd()), rest)
        self.assertTrue(rest.endswith("\n@@root\n%d\n" % me))

    def test_sample_sections(self):
        text = "".join(activity.sample(["1", "1", "1"]))
        found = sections(text)
        self.assertEqual(list(found), ["linux", "lstat0", "netdev0", "diskstats0", "pstat0", "lstat", "meminfo",
                                       "vmstat", "loadavg", "netdev", "diskstats", "df", "pstat", "lconn", "pargs"])
        info = dict(line.split(" ", 1) for line in found["linux"] if line)
        self.assertTrue(int(info["cpus"]) >= 1 and info["host"])
        me = [line for line in found["pstat"] if line.split(" ", 1)[0] == str(os.getpid())]
        self.assertRegex(me[0], r"^\d+ \d+ \d+ \d+ \d+ \d+ python")
        self.assertEqual(len(found["df"][1].split()), 6)
        self.assertNotIn("lconn", sections("".join(activity.sample(["1", "0", "0"]))))


class MacTests(unittest.TestCase):
    def test_round_runs_stock_tools_without_a_shell(self):
        started = []

        class Top:
            def __init__(self, argv, stdout=None, **_):
                started.append(argv)
                stdout.write(b"Processes: 1 total\n")

            def wait(self):
                return 0
        calls = []

        def output(argv):
            calls.append(argv[0])
            return {"/usr/sbin/ioreg": 'x\n  "Statistics" = {}\ny\n'}.get(argv[0], argv[0] + "\n")
        with patch.object(activity, "linux", lambda: False), \
                patch.object(activity.os, "uname", lambda: os.uname_result(("Darwin", "m", "1", "v", "arm64"))), \
                patch.object(activity.subprocess, "Popen", Top), patch.object(activity, "output", output):
            found = sections("".join(activity.sample(["2", "1", "0"])))
        self.assertEqual(started[0][:5], ["/usr/bin/top", "-l", "2", "-s", "2"])
        self.assertEqual(list(found), ["sysctl", "vm", "net", "disk", "ps", "conn", "top"])
        self.assertEqual(found["disk"], ['  "Statistics" = {}'])
        self.assertEqual(found["top"], ["Processes: 1 total", ""])
        self.assertEqual(calls.count("/usr/sbin/sysctl"), 2)

    def test_other_systems_are_named(self):
        with patch.object(activity, "linux", lambda: False), \
                patch.object(activity.os, "uname", lambda: os.uname_result(("FreeBSD", "m", "1", "v", "x"))):
            self.assertEqual("".join(activity.sample([])), "@@unsupported\nFreeBSD\n")


class MainTests(unittest.TestCase):
    def test_unknown_command(self):
        with patch.object(sys, "stderr"):
            self.assertEqual(activity.main(["nope"]), 2)


if __name__ == "__main__":
    unittest.main()
