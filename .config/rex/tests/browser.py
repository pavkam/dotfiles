"""Run with python3 -B tests/browser.py from the Rex directory."""

from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "plugins/browser"))
import os

from history import history, normalize, stamp


class BrowserTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "rex/browser.sqlite3"

    def test_addresses(self):
        for value, expected in [
            ("3000", "http://localhost:3000"),
            ("localhost:8080/login", "http://localhost:8080/login"),
            ("127.0.0.1:9000", "http://127.0.0.1:9000"),
            ("[::1]:80", "http://[::1]:80"),
            ("Example.org/Path", "https://example.org/Path"),
            ("HTTPS://localhost:8443/x?q=y#z", "https://localhost:8443/x?q=y#z"),
            ("example.org/?u=https://other.org", "https://example.org/?u=https://other.org"),
        ]:
            with self.subTest(value=value):
                self.assertEqual(normalize(value), expected)

    def test_invalid(self):
        for value in ("", "a b", "--help", "x:abc", "70000", "0", "file:///tmp/test",
                      "https://user@example.org", "javascript:alert(1)", "https://", "a\\b"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                normalize(value)

    def test_history(self):
        addr = "https://example.org/url"
        history(self.path, "add", addr + "?temporary=yes#fragment")
        history(self.path, "add", "localhost:8080")
        items = history(self.path, "add", addr + "?temporary=no")
        self.assertEqual([item["url"] for item in items], [addr, "http://localhost:8080"])
        self.assertNotIn(b"temporary", self.path.read_bytes())
        self.assertNotIn(b"fragment", self.path.read_bytes())
        history(self.path, "pin", addr)
        history(self.path, "add", addr)
        items = history(self.path, "add", "3000")
        self.assertEqual(items[0], {"url": addr, "pinned": True})
        self.assertEqual(history(self.path, "clear"), items[:1])
        self.assertEqual(history(self.path, "remove", addr), [])

    def test_stamp(self):
        self.assertEqual(stamp(self.path), {"mtime": 0, "size": 0})
        history(self.path, "add", "3000")
        first = stamp(self.path)
        self.assertGreater(first["size"], 0)
        os.utime(self.path, ns=(1, 1))
        self.assertEqual(stamp(self.path)["mtime"], 1)
        history(self.path, "add", "4000")
        self.assertNotEqual(stamp(self.path)["mtime"], 1, "a write from another pane changes the stamp")

    def test_change_counter(self):
        # Open pickers read the SQLite header's file change counter (bytes 24-27) instead of
        # starting python; it must move on every write in this store's journal mode.
        history(self.path, "add", "3000")
        before = self.path.read_bytes()[24:28]
        history(self.path, "pin", "http://localhost:3000")
        self.assertNotEqual(self.path.read_bytes()[24:28], before)

    def test_bound(self):
        history(self.path, "add", "1000")
        history(self.path, "pin", "http://localhost:1000")
        for port in range(1001, 1053):
            history(self.path, "add", str(port))
        items = history(self.path, "list")
        self.assertEqual(len(items), 51)
        self.assertEqual(items[1]["url"], "http://localhost:1052")
        self.assertEqual(items[-1]["url"], "http://localhost:1003")
        self.assertEqual(len(history(self.path, "pin", "http://localhost:1000")), 50)


if __name__ == "__main__":
    unittest.main()
