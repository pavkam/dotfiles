"""Run with python3 -B -m unittest discover -s backend/tests from .config/rex."""

import contextlib
import io
import json
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from rexbackend import _output as output


class Terminal(io.StringIO):
    def isatty(self):
        return True


def build():
    parser = output.Parser(prog="tool")
    output.add_flags(parser)
    commands = parser.add_subparsers(dest="command", required=True)
    inner = commands.add_parser("sub")
    output.add_flags(inner)
    deeper = inner.add_subparsers(dest="again", required=True)
    output.add_flags(deeper.add_parser("leaf"))
    inner.add_argument("rest", nargs="*")
    return parser


class OutputTests(unittest.TestCase):
    def setUp(self):
        patcher = patch.dict(os.environ, clear=False)
        patcher.start()
        self.addCleanup(patcher.stop)
        os.environ.pop("NO_COLOR", None)
        os.environ["TERM"] = "xterm"

    def run_main(self, argv):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                result = output.parse(build(), argv)
            except SystemExit as stop:
                result = stop.code
        return result, out.getvalue(), err.getvalue()

    def test_flags_work_at_every_level_and_default_to_json(self):
        for argv in (["sub", "leaf"], ["--json", "sub", "leaf"], ["sub", "--json", "leaf"], ["sub", "leaf", "--json"]):
            self.assertFalse(self.run_main(argv)[0][1], argv)
        for argv in (["--human", "sub", "leaf"], ["sub", "--human", "leaf"], ["sub", "leaf", "--human"]):
            self.assertTrue(self.run_main(argv)[0][1], argv)

    def test_human_wins_over_json_in_any_order_and_level(self):
        for argv in (["--human", "sub", "leaf", "--json"], ["--json", "sub", "--human", "leaf"], ["sub", "leaf", "--human", "--json"],
                     ["sub", "leaf", "--json", "--human"]):
            (_, human), out, err = self.run_main(argv)
            self.assertTrue(human, argv)
            self.assertEqual((out, err), ("", ""))

    def test_a_usage_error_is_json_unless_human(self):
        status, out, err = self.run_main(["nope"])
        self.assertEqual((status, err, list(json.loads(out))), (2, "", ["error"]))
        status, out, err = self.run_main(["--human", "nope"])
        self.assertEqual((status, out), (2, ""))
        self.assertTrue(err.startswith("tool: error: "))

    def test_double_dash_is_data(self):
        self.assertFalse(output.requested(["sub", "--", "--human"]))
        self.assertTrue(output.requested(["--human", "--", "x"]))
        self.assertTrue(output.requested(["sub", "--human"]))
        parser = output.Parser(prog="tool")
        output.add_flags(parser)
        parser.add_argument("words", nargs="*")
        args = parser.parse_args(["--", "--human", "--json"])
        self.assertEqual((args.words, output.human(args)), (["--human", "--json"], False))
        args = parser.parse_args(["--human", "--", "--json"])
        self.assertEqual((args.words, output.human(args)), (["--json"], True))

    def test_json_is_one_plain_line_even_on_a_terminal(self):
        out = Terminal()
        with contextlib.redirect_stdout(out):
            output.emit({"name": "\x1b[31mred", "n": 1})
        self.assertEqual(out.getvalue().count("\n"), 1)
        self.assertNotIn("\x1b", out.getvalue())
        self.assertEqual(json.loads(out.getvalue()), {"name": "\x1b[31mred", "n": 1})

    def test_color_only_on_a_terminal_without_opt_outs(self):
        self.assertEqual(output.paint("x", "ok", stream=Terminal()), "\x1b[32mx\x1b[0m")
        self.assertEqual(output.paint("x", "ok", stream=io.StringIO()), "x")
        with patch.dict(os.environ, NO_COLOR="1"):
            self.assertEqual(output.paint("x", "ok", stream=Terminal()), "x")
        with patch.dict(os.environ, TERM="dumb"):
            self.assertEqual(output.paint("x", "ok", stream=Terminal()), "x")
        for role in output.ROLES:
            self.assertTrue(output.paint("x", role, stream=Terminal()).startswith("\x1b["))
        with self.assertRaises(ValueError):
            output.paint("x", "nope")

    def test_untrusted_text_is_cleaned(self):
        dirty = "a\x1b[2J\x1b]0;title\x07b\x00c\u202ed\r\ne\tf\x9bg"
        self.assertEqual(output.clean(dirty), "abcd e fg")
        self.assertEqual(output.paint("\x1b[31mx", "ok", stream=Terminal()), "\x1b[32mx\x1b[0m")

    def test_human_output_and_errors(self):
        out, err = Terminal(), Terminal()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            output.emit({"a": 1}, human=True, text=output.paint("hello", "ok"))
            output.emit({"error": "bad"}, human=True, error=True)
        self.assertEqual(out.getvalue(), "\x1b[32mhello\x1b[0m\n")
        self.assertIn("bad", err.getvalue())
        self.assertNotIn("bad", out.getvalue())
        # Styled text meant for a terminal loses its colors when it lands on a pipe.
        plain = io.StringIO()
        with contextlib.redirect_stdout(plain):
            output.emit({}, human=True, text="\x1b[32mhello\x1b[0m")
        self.assertEqual(plain.getvalue(), "hello\n")

    def test_fail_reports_in_the_format_asked_for(self):
        for human, stream in ((False, "out"), (True, "err")):
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), self.assertRaises(SystemExit) as stop:
                output.fail(build(), "bad \x1b[31mvalue", human, 3)
            self.assertEqual(stop.exception.code, 3)
            self.assertEqual(json.loads(out.getvalue()) if stream == "out" else err.getvalue(),
                             {"error": "bad value"} if stream == "out" else "tool: error: bad value\n")

    def test_multiline_text_keeps_its_lines_indented_and_safe(self):
        text = output.render({"note": "one\r\ntwo\x1b[31m\n\nthree", "items": ["a\nb"]})
        self.assertEqual(text, "\n".join(["note: one", "  two", "  ", "  three", "items:", "  - a", "    b"]))
        self.assertNotIn("\x1b", text)
        colored = output.render({"note": "a\nb"}, stream=Terminal())
        self.assertEqual(colored.count("\x1b[94m"), 2)

    def test_the_zero_width_joiner_survives_but_other_format_characters_do_not(self):
        family = "\U0001F468\u200d\U0001F469\u200d\U0001F467"
        self.assertEqual(output.clean(family), family)
        self.assertEqual(output.clean("a\u202eb\u200bc\u2066d"), "abcd")

    def test_empty_values_say_none(self):
        self.assertEqual((output.render({}), output.render([])), ("none", "none"))

    def test_render_is_readable_and_safe(self):
        text = output.render({"name": "x\x1b[31m", "ok": True, "none": None, "items": [1, {"a": []}], "empty": {}})
        self.assertEqual(text, "\n".join(["name: x", "ok: yes", "none: -", "items:", "  - 1", "  -", "    a: none", "empty: none"]))
        self.assertNotIn("\x1b", text)
        self.assertIn("\x1b[", output.render({"a": 1}, stream=Terminal()))


if __name__ == "__main__":
    unittest.main()
