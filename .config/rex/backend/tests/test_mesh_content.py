"""What a message carries besides its text: the options, the checks, the views and saving a file. No daemon is needed."""
import base64
import contextlib
import hashlib
import importlib
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
cli, content, human = (importlib.import_module(f"rexbackend.mesh.{n}") for n in ("cli", "content", "human"))
MeshError = importlib.import_module("rexbackend.mesh").MeshError

CHART = {"type": "BarChart", "props": {"data": [{"label": "Mon", "value": 12}]}}


def attached(name="shot", raw=b"PNG", **more):
    return {"kind": "file", "name": name, "filename": f"{name}.png", "data": base64.b64encode(raw).decode(), **more}


class Folder(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def file(self, name, data):
        path = self.root / name
        path.write_bytes(data if isinstance(data, bytes) else data.encode())
        return str(path)

    def refused(self, *argv, says=""):
        with self.assertRaises(MeshError) as caught:
            cli.parse(list(map(str, argv)))
        self.assertIn(says, str(caught.exception))


class Options(Folder):
    def test_a_plain_message_is_sent_as_before(self):
        self.assertEqual(cli.parse(["send", "a@b", "hi"])[0], {"op": "send", "agent": mock.ANY, "to": "a@b", "message": "hi"})
        self.assertEqual(cli.parse(["broadcast", "--channel", "docs", "hi"])[0], {
            "op": "broadcast", "agent": mock.ANY, "channel": "docs", "workspace": None, "role": None, "message": "hi"})

    def test_every_option_reaches_the_content(self):
        shot, chart = self.file("My shot.png", b"PNG"), self.file("times.json", json.dumps(CHART))
        details = self.file("report.md", "# Why\n\x1b[31mred\x1b[0m ![The page](file:my-shot) ![Times](chart:t)\n")
        for start in (["send", "human", "Deploy?"], ["broadcast", "--channel", "docs", "Deploy?"]):
            args, _ = cli.parse([*start, "--type", "question", "--choice", "Yes", "--choice", "No", "--details", details,
                                 "--file", shot, "The page", "--chart", f"t={chart}", "--fact", "Commit=1a2b=3c",
                                 "--link", "https://ci.example/1", "The run", "--project", "shop", "--emoji", "🚀",
                                 "--reply-channel", "docs"])
            self.assertEqual(args["message"], "Deploy?")
            self.assertEqual(args["content"], {
                "type": "question", "choices": ["Yes", "No"], "emoji": "🚀", "project": "shop", "reply_channel": "docs",
                "details": "# Why\nred ![The page](file:my-shot) ![Times](chart:t)",
                "facts": [{"label": "Commit", "value": "1a2b=3c"}],
                "links": [{"url": "https://ci.example/1", "title": "The run"}],
                "attachments": [
                    {"kind": "file", "name": "my-shot", "caption": "The page", "filename": "My shot.png",
                     "sha256": hashlib.sha256(b"PNG").hexdigest(), "data": base64.b64encode(b"PNG").decode()},
                    {"kind": "chart", "name": "t", "chart": CHART}]})
            self.assertFalse(set(cli.CONTENT) & set(args))

    def test_choices_make_a_question_and_progress_has_a_value(self):
        self.assertEqual(cli.parse(["send", "human", "Go?", "--choice", "A", "--choice", "B"])[0]["content"]["type"], "question")
        self.assertEqual(cli.parse(["send", "human", "Build", "--type", "progress", "--value", "60"])[0]["content"],
                         {"type": "progress", "value": 60})

    def test_files_with_one_name_stay_apart_and_keep_their_order(self):
        (self.root / "b").mkdir()
        paths = [self.file("log.txt", "1"), self.file("b/log.txt", "2")]
        found = cli.parse(["send", "a", "hi", "--file", paths[0], "--file", paths[1]])[0]["content"]["attachments"]
        self.assertEqual([one["name"] for one in found], ["log", "log-2"])

    def test_standard_input_serves_the_message_or_the_details(self):
        with mock.patch.object(sys, "stdin", io.TextIOWrapper(io.BytesIO("Größe".encode()), "utf-8")):
            self.assertEqual(cli.parse(["send", "a", "hi", "--details", "-"])[0]["content"], {"details": "Größe"})
        self.refused("send", "a", "-", "--details", "-", says="Only one")

    def test_mistakes_are_named(self):
        shot = self.file("a.png", b"x")
        for argv, says in (
                (("--choice", "A"), "2 to 6"), (("--choice", "A", "--choice", "A"), "different"),
                (("--type", "info", "--choice", "A", "--choice", "B"), "Only a question"), (("--type", "nope"), "--type"),
                (("--type", "progress"), "value"), (("--value", "5"), "progress"),
                (("--type", "working", "--fact", "A=b"), "lamp"), (("--fact", "novalue"), "LABEL=VALUE"),
                (("--link", "http://a.example"), "https"), (("--link", "https://user@a.example"), "https"),
                (("--emoji", "go"), "emoji"), (("--reply-channel", "no good"), "channel"),
                (("--file", self.root / "gone"), "no such file"), (("--file", self.root), "no such file"),
                (("--file", self.file("empty", b"")), "empty"), (("--file", shot, "two", "words"), "Quote"),
                (("--file", f"n={shot}", "--file", f"n={shot}"), "name of its own"),
                (("--chart", shot), "not valid JSON"), (("--chart", self.file("c.json", "{}")), "must be"),
                (("--chart", self.file("n.json", '{"type": "Gauge", "props": {"v": NaN}}')), "plain JSON"),
                (("--details", self.file("d.md", "![x](file:other)")), "file:other"),
                (("--details", self.file("e.md", " ")), "details")):
            with self.subTest(argv=argv):
                self.refused("send", "a", "hi", *argv, says=says)
        self.refused("send", "a", "--type", "info", says="Include a message")

    def test_files_together_have_a_limit(self):
        with mock.patch.object(content, "FILES_SIZE", 10):
            half, more = self.file("half", b"12345"), self.file("more", b"123456")
            self.assertEqual(len(cli.parse(["send", "a", "hi", "--file", half, "--file", half])[0]["content"]["attachments"]), 2)
            self.refused("send", "a", "hi", "--file", half, "--file", more, says="together")


class Validation(unittest.TestCase):
    def test_it_returns_a_new_dict_without_what_is_empty(self):
        given = {"type": "info", "choices": [], "details": "", "facts": None, "attachments": [attached()]}
        found = content.validate(given)
        self.assertEqual(set(found), {"type", "attachments"})
        self.assertEqual(found["attachments"][0]["sha256"], hashlib.sha256(b"PNG").hexdigest())
        self.assertEqual(content.validate(found), found)
        self.assertNotIn("sha256", given["attachments"][0])
        self.assertEqual(content.validate({}), {})

    def test_code_in_the_details_names_no_attachment(self):
        for details in ("`![x](file:a)`", "```\n![x](file:a)\n```"):
            content.validate({"details": details})

    def test_anything_else_is_refused(self):
        deep = []
        for _ in range(100_000):
            deep = [deep]
        for number, bad in enumerate((None, [], "x", {"more": 1}, {"type": ["info"]}, {"type": "progress", "value": True}, {"type": "progress", "value": 0},
                    {"type": "question", "choices": "AB"}, {"type": "question", "choices": ["A", 1]},
                    {"details": "a\x1b[31m"}, {"details": 5}, {"details": "x" * 50_001}, {"project": "a\nb"}, {"emoji": "a"},
                    {"emoji": "🚀🚀"}, {"reply_channel": "../x"}, {"facts": [{"label": "a"}]}, {"facts": [["a", "b"]]},
                    {"facts": [{"label": "a", "value": "b"}] * 13}, {"links": [{"url": "https://1.2.3"}]},
                    {"links": [{"url": "https://a.example", "title": None}]}, {"attachments": ["a"]}, {"attachments": {"a": 1}},
                    {"attachments": [attached(filename="../x")]}, {"attachments": [attached(filename="..")]},
                    {"attachments": [attached(data="!!")]}, {"attachments": [attached(data=None)]},
                    {"attachments": [attached(raw=b"")]}, {"attachments": [attached(sha256="0" * 64)]},
                    {"attachments": [attached(path="/etc/passwd")]}, {"attachments": [attached("A b")]},
                    {"attachments": [attached(), attached()]}, {"attachments": [attached(f"f{i}") for i in range(9)]},
                    {"attachments": [{"kind": "chart", "name": "c", "chart": {"type": "Gauge", "props": []}}]},
                    {"attachments": [{"kind": "chart", "name": "c", "chart": {"type": "Gauge", "props": {"d": deep}}}]},
                    {"attachments": [{"kind": "chart", "name": "c", "chart": {"type": "Gauge", "props": {"d": "x" * 2**19}}}]})):
            with self.subTest(number=number), self.assertRaises(MeshError):
                content.validate(bad)

    def test_the_size_of_files_counts_before_base64(self):
        with mock.patch.object(content, "FILES_SIZE", 6):
            content.validate({"attachments": [attached("a", b"123"), attached("b", b"456")]})
            for files in ([attached("a", b"1234567")], [attached("a", b"1234"), attached("b", b"567")]):
                with self.assertRaisesRegex(MeshError, "together"):
                    content.validate({"attachments": files})


class Commands(Folder):
    def run_main(self, *argv, answer=None):
        with mock.patch.object(cli, "request", return_value=answer) as asked, \
                contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(out):
            code = cli.main(list(map(str, argv)))
        return code, out.getvalue(), [call.args[0] for call in asked.call_args_list]

    def test_reply(self):
        code, _, asked = self.run_main("reply", "a" * 32, "Yes", answer={"id": "b" * 32, "to": "x@a", "status": "received"})
        self.assertEqual((code, asked), (0, [{"op": "reply", "agent": mock.ANY, "id": "a" * 32, "message": "Yes", "channel": None}]))
        code, out, asked = self.run_main("reply", "a" * 32, "Yes", "--channel", "docs", "--human",
                                         answer=[{"to": "x@a", "status": "failed", "error": "gone"}])
        self.assertEqual((code, asked[0]["channel"]), (3, "docs"))
        self.assertIn("gone", out)
        with mock.patch.object(sys, "stdin", io.StringIO("one\ntwo")):
            self.assertEqual(self.run_main("reply", "a" * 32, "-", answer={"status": "received"})[2][0]["message"], "one\ntwo")
        self.assertEqual(self.run_main("reply", "a" * 32, "")[0], 2)

    def test_save_writes_a_new_private_file(self):
        target = self.root / "shot.png"
        before = os.umask(0o022)
        self.addCleanup(os.umask, before)
        code, out, asked = self.run_main("save", "a" * 32, "shot", target, answer={"data": base64.b64encode(b"PNG").decode()})
        self.assertEqual((code, asked), (0, [{"op": "attachment", "agent": mock.ANY, "id": "a" * 32, "name": "shot"}]))
        self.assertEqual(json.loads(out), {"saved": str(target), "bytes": 3})
        self.assertEqual((target.read_bytes(), target.stat().st_mode & 0o777), (b"PNG", 0o600))

    def test_save_replaces_nothing_and_asks_only_when_it_can_write(self):
        taken = self.file("taken", "mine")
        (self.root / "link").symlink_to(self.root / "nowhere")
        for target in (taken, self.root, self.root / "no/folder", self.root / "link"):
            code, out, asked = self.run_main("save", "a" * 32, "shot", target, answer={"data": "UE5H"})
            self.assertEqual((code, asked), (2, []), target)
            self.assertIn("error", json.loads(out))
        self.assertEqual(Path(taken).read_text(), "mine")
        for answer in ({}, {"data": "!!"}, {"data": None}):
            self.assertEqual(self.run_main("save", "a" * 32, "shot", self.root / "new", answer=answer)[0], 2)
            self.assertFalse((self.root / "new").exists())


class Views(unittest.TestCase):
    def shown(self, op, data):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            human.show(op, data, True)
        return out.getvalue()

    def test_a_message_shows_what_came_with_it(self):
        row = {"id": "a" * 32, "kind": "message", "from": "x@a", "message": "Deploy?", "content": {
            "type": "question", "emoji": "🚀", "project": "shop", "choices": ["Yes", "No\x1b[2J"], "details": "# Why\nbecause\u202e",
            "facts": [{"label": "Commit", "value": "1a2b"}], "links": [{"url": "https://ci.example/1", "title": "Run"}],
            "attachments": [{"kind": "file", "name": "shot", "filename": "shot.png", "caption": "The page"}], "reply_channel": "docs"}}
        for text in (self.shown("inbox", [row]), self.shown("watch", row)):
            for part in ("Deploy?", "🚀", "question", "project shop", "1. Yes", "2. No", "    # Why\n    because", "Commit: 1a2b",
                         "https://ci.example/1 Run", "file shot  shot.png  The page", "#docs"):
                self.assertIn(part, text)
            self.assertNotIn("\x1b", text)
            self.assertNotIn("\u202e", text)

    def test_odd_content_from_a_peer_breaks_nothing(self):
        for odd in (None, [], "x", {"choices": "AB", "facts": [1, {}], "links": {"a": 1}, "attachments": [{}], "details": 5}):
            self.assertIn("hi", self.shown("inbox", [{"message": "hi", "content": odd}]))

    def test_saved(self):
        self.assertIn("/tmp/a.png", self.shown("save", {"saved": "/tmp/a.png", "bytes": 3}))


if __name__ == "__main__":
    unittest.main()
