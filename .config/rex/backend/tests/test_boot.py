"""The SSH shipping protocol, run locally against a private cache folder."""

import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

BACKEND = Path(__file__).resolve().parents[1]
BOOT = (BACKEND / "boot.py").read_text()


class BootTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.home = Path(directory.name)
        self.env = dict(os.environ, XDG_CACHE_HOME=str(self.home / "cache"), XDG_DATA_HOME=str(self.home / "data"))
        built = subprocess.run([sys.executable, str(BACKEND / "build.py"), "--out", str(self.home / "build")],
                               capture_output=True, text=True, check=True)
        self.sha, encoded = built.stdout.split()
        self.encoded = Path(encoded).read_bytes()

    def boot(self, *args, stdin=b""):
        return subprocess.run([sys.executable, "-c", BOOT, *args], input=stdin, capture_output=True, env=self.env)

    def test_check_reports_whether_the_blob_is_here(self):
        self.assertEqual(self.boot(self.sha, "--check").returncode, 75)
        self.assertEqual(self.boot(self.sha, "--install", stdin=self.encoded).returncode, 0)
        self.assertEqual(self.boot(self.sha, "--check").returncode, 0)

    def test_missing_blob_asks_for_upload_then_runs(self):
        missing = self.boot(self.sha, "notes", "default", "list")
        self.assertEqual(missing.returncode, 75)
        self.assertIn(b"rex-backend-missing", missing.stderr)
        self.assertEqual(self.boot(self.sha, "--install", stdin=self.encoded).returncode, 0)
        blob = self.home / "cache" / "rex" / "backend" / (self.sha + ".pyz")
        self.assertTrue(blob.is_file())
        self.assertEqual(oct(blob.parent.stat().st_mode & 0o777), "0o700")
        added = self.boot(self.sha, "notes", "default", "add", stdin="Title\nbody".encode())
        self.assertEqual(added.returncode, 0, added.stderr)
        listed = self.boot(self.sha, "notes", "default", "list")
        self.assertIn(b"Title", listed.stdout)

    def test_corrupt_upload_is_rejected(self):
        bad = self.boot("0" * 64, "--install", stdin=self.encoded)
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn(b"does not match", bad.stderr)
        self.assertFalse((self.home / "cache" / "rex" / "backend" / ("0" * 64 + ".pyz")).exists())

    def test_build_is_reproducible(self):
        again = subprocess.run([sys.executable, str(BACKEND / "build.py"), "--out", str(self.home / "again")],
                               capture_output=True, text=True, check=True)
        self.assertEqual(again.stdout.split()[0], self.sha)


if __name__ == "__main__":
    unittest.main()
