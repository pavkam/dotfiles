"""The Browser backend: address normalisation and the history store."""

import io
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import os

import rexbackend.browser as browser
from rexbackend.browser import history, normalize, stamp


def done(stdout, code=0, stderr=""):
    return subprocess.CompletedProcess([], code, stdout, stderr)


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

    def test_every_spelling_of_this_machine(self):
        for value in ("3000", "localhost:8000", "http://LOCALHOST.:8000", "app.localhost", "127.0.0.1", "127.8.9.1:80",
                      "0.0.0.0:8000", "http://0:8000", "http://127.1:8000", "http://0x7f000001", "http://2130706433",
                      "[::1]:80", "[::]:8000", "http://[::ffff:127.0.0.1]:8000", "http://[::ffff:0.0.0.0]"):
            with self.subTest(value):
                self.assertTrue(browser.address(value)["this_machine"])
        for value in ("example.org", "localhost.example.org", "notlocalhost", "192.168.1.5:9000", "10.0.0.1", "8.8.8.8",
                      "[2001:db8::1]:80", "http://[::ffff:8.8.8.8]", "http://1.example:80"):
            with self.subTest(value):
                self.assertFalse(browser.address(value)["this_machine"])
        self.assertEqual(browser.address("0.0.0.0:8000/x"), {"url": "http://0.0.0.0:8000/x", "this_machine": True})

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

    def test_a_pin_can_be_repeated(self):
        addr = "http://localhost:3000"
        history(self.path, "add", "3000")
        for operation, pinned in (("pin", True), ("pin", True), ("unpin", False), ("unpin", False)):
            self.assertEqual(history(self.path, operation, addr), [{"url": addr, "pinned": pinned}])
        self.assertEqual(history(self.path, "pin", "http://localhost:4000"), [{"url": addr, "pinned": False}])

    def test_bound(self):
        history(self.path, "add", "1000")
        history(self.path, "pin", "http://localhost:1000")
        for port in range(1001, 1053):
            history(self.path, "add", str(port))
        items = history(self.path, "list")
        self.assertEqual(len(items), 51)
        self.assertEqual(items[1]["url"], "http://localhost:1052")
        self.assertEqual(items[-1]["url"], "http://localhost:1003")
        self.assertEqual(len(history(self.path, "unpin", "http://localhost:1000")), 50)


class ListeningTests(unittest.TestCase):
    def test_sections_and_the_cheap_same_answer(self):
        replies = {
            ("ss", "-H", "-ltn"): "LISTEN 0 5 127.0.0.1:8000 0.0.0.0:*\nLISTEN 0 5 0.0.0.0:22 0.0.0.0:*\n",
            ("ss", "-H", "-ltnp"): 'LISTEN 0 5 127.0.0.1:8000 0.0.0.0:* users:(("MainThread",pid=42,fd=3))\n',
            ("ps", "-o", "pid=,args=", "-p", "42"): "   42 /usr/bin/python3 -m http.server\n",
        }
        with patch.object(browser.shutil, "which", side_effect=lambda name: name == "ss"), \
             patch.object(browser, "run", side_effect=lambda argv: done(replies[tuple(argv)])):
            text = browser.listening("")
            self.assertEqual(text.splitlines()[0], "@@ports 0.0.0.0:22 127.0.0.1:8000 ")
            self.assertIn("@@ss\nLISTEN", text)
            self.assertIn("@@ps\n   42 /usr/bin/python3", text)
            self.assertEqual(browser.listening("0.0.0.0:22 127.0.0.1:8000 "), "@@same\n")

    def test_a_failed_listing_is_not_an_empty_one(self):
        def tool(name, answer):
            run = {"side_effect": answer} if isinstance(answer, Exception) else {"return_value": answer}
            return patch.multiple(browser, run=Mock(**run)), \
                patch.object(browser.shutil, "which", side_effect=lambda program: program == name)
        for name, answer, problem in (
            ("ss", done("", 1, "Cannot open netlink socket\nmore\n"), "ss: Cannot open netlink socket"),
            ("ss", done("", 1), "ss: exit 1"),
            ("ss", subprocess.TimeoutExpired("ss", 6), "ss did not answer in time"),
            ("lsof", done("", 1, "lsof: no access"), "lsof: lsof: no access"),
            (None, done(""), "ss or lsof is not installed"),
        ):
            running, installed = tool(name, answer)
            with self.subTest(problem), running, installed, \
                    patch("sys.stdout", new_callable=io.StringIO) as out, \
                    patch("sys.stderr", new_callable=io.StringIO) as err:
                self.assertEqual(browser.main(["listening"]), 1)
                self.assertEqual((out.getvalue(), err.getvalue()), ("", problem + "\n"))
        for name in ("ss", "lsof"):
            running, installed = tool(name, done("", 1 if name == "lsof" else 0))
            with self.subTest(name), running, installed:
                self.assertNotIn("LISTEN", browser.listening(""), "nothing listens")

    def test_the_ports_stay_when_the_owner_lookup_fails(self):
        plain = "LISTEN 0 5 127.0.0.1:8000 0.0.0.0:*\n"
        with patch.object(browser.shutil, "which", side_effect=lambda name: name == "ss"), \
             patch.object(browser, "run", side_effect=lambda argv: done(plain if argv[-1] == "-ltn" else "", 0)):
            self.assertIn("@@ss\n" + plain, browser.listening(""))

    def test_a_forward_stays_until_no_tab_shows_it(self):
        def tabs(*ports):
            return done(json.dumps([{"url": f"http://localhost:{port}/"} for port in ports]))
        lost = subprocess.TimeoutExpired("terminal-browser", 6)
        for answers, looks in (
            ([tabs(4000), lost, done("", 1), tabs(4000), tabs(40001)], 5),
            ([tabs(4000)] + [lost] * 5 + [tabs(4000)] + [lost] * 6, 13),
            ([FileNotFoundError()] * 6, 6),
        ):
            with self.subTest(looks), patch.object(browser, "run", side_effect=answers) as run, \
                    patch.object(browser.time, "sleep"), patch.object(browser.os, "execvp") as cancel:
                browser.close_tunnel("4000", ["ssh", "-O", "cancel"])
                self.assertEqual(run.call_count, looks)
                cancel.assert_called_once_with("ssh", ["ssh", "-O", "cancel"])


if __name__ == "__main__":
    unittest.main()
