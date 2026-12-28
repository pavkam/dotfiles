"""mesh --human: JSON stays the default and the parseable one, --human is readable and safe to print.
A private mesh with its own daemon and panes. Only rex is fake."""
import contextlib
import importlib
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path[:0] = [str(Path(__file__).resolve().parent), str(Path(__file__).resolve().parents[1])]
Cluster = importlib.import_module("mesh_rig").Cluster
human = importlib.import_module("rexbackend.mesh.human")

ESCAPE = "\x1b"


class Terminal(io.StringIO):
    def isatty(self):
        return True


class Views(unittest.TestCase):
    def shown(self, op, data, tty=False, **env):
        stream = Terminal() if tty else io.StringIO()
        # An ordinary terminal, whatever this shell says, unless a test asks for NO_COLOR or TERM=dumb.
        with mock.patch.dict("os.environ", {"TERM": "xterm", **env}), contextlib.redirect_stdout(stream):
            if "NO_COLOR" not in env:
                os.environ.pop("NO_COLOR", None)
            human.show(op, data, True)
        return stream.getvalue()

    def test_untrusted_text_loses_its_controls_and_a_terminal_gets_colors(self):
        mail = [{"id": "a" * 32, "kind": "message", "from": "agent\x1b[31m@host", "channel": "team\x1b]0;x\x07",
                 "sent": "2026-12-28T10:00:00Z", "message": "hello \x1b[2J\x07\nsecond\u202eline", "acknowledged": False}]
        plain = self.shown("inbox", mail)
        self.assertNotIn(ESCAPE, plain)
        for part in ("agent@host", "#team", "hello", "second", "unread", "a" * 32):
            self.assertIn(part, plain)
        self.assertNotIn("\u202e", plain)
        self.assertIn(ESCAPE, self.shown("inbox", mail, tty=True))
        for quiet in ({"NO_COLOR": "1"}, {"TERM": "dumb"}):
            self.assertNotIn(ESCAPE, self.shown("inbox", mail, tty=True, **quiet))

    def test_the_views(self):
        agents = [{"address": "writer@a", "agent": "writer", "role": "writer", "workspace": "docs",
                   "description": "Notes", "channels": ["general", "docs"]}]
        text = self.shown("list", agents)
        for part in ("writer@a", "docs", "Notes", "docs, general"):
            self.assertIn(part, text)
        self.assertIn("No unread", self.shown("inbox", []))
        sent = self.shown("send", {"id": "b" * 32, "to": "x@a", "status": "failed", "error": "gone"})
        for part in ("x@a", "failed", "gone", "b" * 32):
            self.assertIn(part, sent)
        channels = self.shown("channels", [{"id": "docs", "description": "Docs team", "agents": ["a@x", "b@x"]}])
        for part in ("#docs", "2 agents", "Docs team", "a@x, b@x"):
            self.assertIn(part, channels)
        status = self.shown("status", {"running": True, "host": "a", "agents": 2, "local": 1, "pending": 0,
                                       "links": {"b": "outbound"}, "routes": {"b": ["b"]}, "errors": {"c": "no route"}})
        for part in ("outbound", "no route", "2 (1 here)"):
            self.assertIn(part, status)
        self.assertIn("not running", self.shown("status", {"running": False}))
        # Anything without a view of its own is still readable.
        self.assertIn("flag", self.shown("api", {"flag": True}))

    def test_a_watch_prints_one_record_per_message(self):
        stream = io.StringIO()
        with contextlib.redirect_stdout(stream):
            human.show("watch", {"id": "c" * 32, "kind": "message", "from": "a@b", "channel": None,
                                 "sent": "2026-12-28T10:00:00Z", "message": "one"}, False)
            human.show("watch", {"id": "d" * 32, "kind": "message", "from": "a@b", "channel": None,
                                 "sent": "2026-12-28T10:00:01Z", "message": "two"}, False)
        self.assertEqual([json.loads(line)["message"] for line in stream.getvalue().splitlines()], ["one", "two"])


class Interpreter(unittest.TestCase):
    def test_a_mac_framework_links_the_program_inside_its_app(self):
        rig = importlib.import_module("mesh_rig")
        with tempfile.TemporaryDirectory() as prefix:
            app = Path(prefix) / "Resources/Python.app/Contents/MacOS/Python"
            with mock.patch.object(sys, "base_prefix", prefix):
                for platform, made, expected in (("linux", True, Path(sys.executable)), ("darwin", False, Path(sys.executable)),
                                                 ("darwin", True, app)):
                    app.parent.mkdir(parents=True, exist_ok=True)
                    app.unlink(missing_ok=True)
                    if made:
                        app.touch()
                    with mock.patch.object(sys, "platform", platform):
                        self.assertEqual(rig.interpreter(), expected, (platform, made))


class Joining(Views):
    def test_join_lists_the_channels_to_join(self):
        text = self.shown("join", {"address": "me@a", "role": "writer", "channels": ["general"], "available": [
            {"id": "general", "description": "Everyone", "members": 21, "team": False},
            {"id": "docs\x1b[1m", "description": "Docs team", "members": 3, "team": True}]})
        for part in ("me@a", "Channels you can join", "#general", "21 agents", "#docs", "Docs team"):
            self.assertIn(part, text)
        self.assertNotIn(ESCAPE, text)

    def test_errors_are_red_with_the_command_name_on_stderr(self):
        for tty in (True, False):
            stream = Terminal() if tty else io.StringIO()
            with mock.patch.dict("os.environ", {"TERM": "xterm"}), contextlib.redirect_stderr(stream), \
                    contextlib.redirect_stdout(io.StringIO()) as out:
                os.environ.pop("NO_COLOR", None)
                human.show("send", {"error": "Choose a recipient"}, True, error=True)
            self.assertEqual(out.getvalue(), "")
            self.assertIn("mesh: error: Choose a recipient", stream.getvalue())
            self.assertEqual(ESCAPE + "[31m" in stream.getvalue(), tty)


class Flags(Cluster):
    def setUp(self):
        super().setUp()
        self.node("a")
        self.join("a", "writer")
        self.join("a", "reader")

    def run_raw(self, *args, agent="writer", code=0):
        result = self.command("a", *args, agent=agent)
        self.assertEqual(result.returncode, code, (args, result.stdout, result.stderr))
        return result

    def test_json_is_the_default_and_human_is_plain_text(self):
        for args in (("list",), ("list", "--json"), ("--json", "list")):
            rows = json.loads(self.run_raw(*args).stdout)
            self.assertEqual(sorted(r["agent"].split("-")[0] for r in rows), ["reader", "writer"])
        for args in (("list", "--human"), ("--human", "list"), ("--human", "list", "--json"), ("--json", "list", "--human")):
            out = self.run_raw(*args).stdout
            self.assertRaises(ValueError, json.loads, out)
            self.assertIn("reader-", out)
            self.assertNotIn(ESCAPE, out)

    def test_human_works_at_every_level_and_reaches_no_request(self):
        for args in (("--human", "channel", "create", "docs", "Docs"), ("channel", "--human", "create", "ops", "Ops"),
                     ("channel", "create", "--human", "qa", "QA")):
            out = self.run_raw(*args).stdout
            self.assertTrue(out.startswith("#"), out)
        self.run_raw("send", "reader", "hello", "--human")
        self.run_raw("send", "reader", "--", "--human")
        self.assertEqual([r["message"] for r in self.run_mesh("a", "inbox", agent="reader")], ["hello", "--human"])
        self.assertIn("No unread", self.run_raw("--human", "inbox", agent="writer").stdout)

    def test_errors_are_json_on_stdout_or_a_line_on_stderr(self):
        failed = self.run_raw("send", "nobody", "hi", code=2)
        self.assertIn("error", json.loads(failed.stdout))
        for args in (("--human", "send", "nobody", "hi"), ("send", "nobody", "hi", "--human"), ("--human", "bogus"),
                     ("send", "--human", "--nope")):
            failed = self.run_raw(*args, code=2)
            self.assertEqual(failed.stdout, "", args)
            self.assertTrue(failed.stderr.strip(), args)
            self.assertNotIn(ESCAPE, failed.stderr)
        failed = self.run_raw("--nope", code=2)
        self.assertIn("error", json.loads(failed.stdout))
        # After --, the flag is part of the message.
        self.assertEqual(json.loads(self.run_raw("send", "reader", "--", "--human").stdout)["status"], "received")

    def test_the_internal_commands_stay_machine_only(self):
        for op in ("overview", "text", "hook"):
            failed = self.run_raw("--human", op, "x", "y", code=2) if op != "overview" else self.run_raw("--human", op, code=2)
            self.assertEqual(failed.stdout, "")
        self.assertIsInstance(json.loads(self.run_raw("overview", "--json").stdout), dict)
        self.assertEqual(self.run_raw("--json").stdout, self.run_raw().stdout)
        self.assertEqual(self.run_raw("--human").stdout, self.run_raw().stdout)


if __name__ == "__main__":
    unittest.main()
