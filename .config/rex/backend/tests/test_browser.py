"""The Browser backend: address normalisation and the history store."""

from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import os

from rexbackend.browser import history, normalize, stamp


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


class ListeningTests(unittest.TestCase):
    def test_sections_and_the_cheap_same_answer(self):
        from unittest.mock import patch
        import rexbackend.browser as browser
        replies = {
            ("ss", "-H", "-ltn"): "LISTEN 0 5 127.0.0.1:8000 0.0.0.0:*\nLISTEN 0 5 0.0.0.0:22 0.0.0.0:*\n",
            ("ss", "-H", "-ltnp"): 'LISTEN 0 5 127.0.0.1:8000 0.0.0.0:* users:(("MainThread",pid=42,fd=3))\n',
            ("ps", "-o", "pid=,args=", "-p", "42"): "   42 /usr/bin/python3 -m http.server\n",
        }
        with patch.object(browser.shutil, "which", side_effect=lambda name: name == "ss"), \
             patch.object(browser, "output", side_effect=lambda argv: replies[tuple(argv)]):
            text = browser.listening("")
            self.assertEqual(text.splitlines()[0], "@@ports 0.0.0.0:22 127.0.0.1:8000 ")
            self.assertIn("@@ss\nLISTEN", text)
            self.assertIn("@@ps\n   42 /usr/bin/python3", text)
            self.assertEqual(browser.listening("0.0.0.0:22 127.0.0.1:8000 "), "@@same\n")


if __name__ == "__main__":
    unittest.main()
