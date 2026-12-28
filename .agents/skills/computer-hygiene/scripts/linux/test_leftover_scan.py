import contextlib
import importlib.util
import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

spec = importlib.util.spec_from_file_location("scan", Path(__file__).with_name("leftover_scan.py"))
scan = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scan)


class ExecPaths(unittest.TestCase):
    def test_prefixes_and_home(self):
        text = "ExecStart=-%h/bin/relay --x\nExecStartPre=/bin/sleep 2\nExecStop=\nEnvironment=A=1\n"
        self.assertEqual(scan.exec_paths(text), [str(scan.HOME / "bin/relay"), "/bin/sleep"])

    def test_relative_ignored(self):
        self.assertEqual(scan.exec_paths("ExecStart=npm start"), [])


class Backup(unittest.TestCase):
    def test_names(self):
        for name in ("a.service.bak", "a.reconcile-1.receipt.bak", "x.dpkg-old", "y.ucf-dist", "z~", "j.json.bak.2"):
            self.assertTrue(scan.BACKUP.search(name), name)
        for name in ("backup.sh", "a.service", "bakery"):
            self.assertFalse(scan.BACKUP.search(name), name)


class BrokenLinks(unittest.TestCase):
    def test_finds_dangling_skips_singleton(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            (p / "dead").symlink_to(p / "missing")
            (p / "SingletonLock").symlink_to("host-1")
            (p / "ok").symlink_to(p)
            rows = scan.broken_links([d], depth=2)
            self.assertEqual(len(rows), 1)
            self.assertIn("dead", rows[0])


class Output(unittest.TestCase):
    def run_main(self, *argv, **env):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), \
                mock.patch("sys.argv", ["leftover_scan"] + list(argv)), mock.patch.dict(os.environ, env):
            try:
                scan.main()
                status = 0
            except SystemExit as stop:
                status = stop.code
        return status, out.getvalue(), err.getvalue()

    def test_json_by_default_with_structured_sections_and_warnings(self):
        with mock.patch.object(scan, "scan_cache", lambda limit: ["~/.cache/x 1K, newest write 2d ago"]):
            status, out, err = self.run_main("--only", "cache", "nope")
        report = json.loads(out)
        self.assertEqual((status, err, report["warnings"]), (0, "", ["unknown section: nope"]))
        self.assertEqual(report["sections"], [{"id": "cache", "title": "XDG cache by size", "count": 1,
                                               "rows": ["~/.cache/x 1K, newest write 2d ago"]}])
        self.assertNotIn("\x1b", out)
        # --json is the default spelled out, and --human wins over it.
        with mock.patch.object(scan, "scan_cache", lambda limit: []):
            self.assertEqual(self.run_main("--json", "--only", "cache")[0], 0)

    def test_human_text_matches_the_old_layout_and_is_plain_when_piped(self):
        with mock.patch.object(scan, "scan_cache", lambda limit: []):
            status, out, _ = self.run_main("--json", "--only", "cache", "--human")
        lines = out.splitlines()
        self.assertEqual((status, lines[0][:26], lines[1:]), (0, "# Linux leftover inventory", ["", "## XDG cache by size", "(none)"]))

    def test_a_usage_error_is_json(self):
        status, out, err = self.run_main("--days", "x")
        self.assertEqual((status, err, list(json.loads(out))), (2, "", ["error"]))


if __name__ == "__main__":
    unittest.main()
