import importlib.util
import tempfile
import unittest
from pathlib import Path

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


if __name__ == "__main__":
    unittest.main()
