"""Client contract tests with a temporary outbox and no network or delivery workers."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4


class Notify(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        env = patch.dict(os.environ, HOME=scratch.name, ZDOTDIR=scratch.name,
                         XDG_STATE_HOME=scratch.name, NOTIFY_SERVER="private.test")
        env.start()
        self.addCleanup(env.stop)
        spec = importlib.util.spec_from_file_location("notify", Path(__file__).parents[1] / "notify.py")
        self.cli = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.cli)
        self.cli.start_delivery = lambda: None
        net = patch("http.client.HTTPConnection")
        self.http = net.start()
        self.addCleanup(net.stop)
        self.conn = self.http.return_value
        self.id = str(uuid4())
        self.post = dict(requestId=self.id, source=dict(name="build", type="info", emoji="🚀"), body="OK")
        self.receipt = dict(requestId=self.id, id=str(uuid4()), push="accepted", duplicate=False)

    def call(self, *args):
        with patch("sys.argv", ["notify", *args]), contextlib.redirect_stdout(io.StringIO()) as out, \
                contextlib.redirect_stderr(io.StringIO()):
            code = self.cli.main() or 0
            return code, out.getvalue().strip()

    def reply(self, status, value):
        response = self.conn.getresponse.return_value
        response.status = status
        response.read.return_value = json.dumps(value).encode()

    def test_delivery_matches_request_id(self):
        for bad in [{}, dict(self.receipt, requestId=self.receipt["id"]), dict(self.receipt, id=None),
                    dict(self.receipt, id="broken"), dict(self.receipt, push=None)]:
            self.reply(201, {"data": bad})
            self.assertEqual(self.cli.ask_server("POST", "", self.post)[0], 1)
        self.reply(201, {"data": self.receipt})
        self.assertEqual(self.cli.ask_server("POST", "", self.post)[0], 0)
        self.http.assert_called_with("private.test:8790", timeout=self.cli.CONNECT_TIMEOUT)
        method, path, payload, headers = self.conn.request.call_args.args
        self.assertEqual((method, path), ("POST", "/internal/notifications"))
        self.assertEqual(headers["Content-Type"], "application/json")
        self.assertEqual(json.loads(payload), self.post)

    def test_failures_keep_the_queue_until_a_final_refusal(self):
        for status, error, expected in [(403, "forbidden", 1), (404, "route_not_found", 1),
                                        (404, "notification_not_found", 2), (400, "invalid_body", 2),
                                        (409, "request_id_conflict", 2), (500, "server_error", 1),
                                        (404, None, 1), (307, None, 1)]:
            self.reply(status, {"error": {"code": error}})
            self.assertEqual(self.cli.ask_server("POST", "", self.post)[0], expected)
        self.conn.getresponse.return_value.read.return_value = b"bad response"
        self.assertEqual(self.cli.ask_server("POST", "", self.post)[0], 1)

    def test_lost_clear_reply_preserves_key_and_order(self):
        self.call("--clear", "--sender", "build")
        self.call("--clear", "--all")
        entries = self.cli.pending()
        self.assertEqual(len(entries), 2)
        first, second = [entry["body"] for _, entry in entries]
        self.assertNotEqual(first["requestId"], second["requestId"])
        with patch.object(self.conn, "getresponse", side_effect=TimeoutError), \
                patch.object(self.cli, "successor_waits", return_value=True):
            self.assertFalse(self.cli.deliver_all())
        self.assertEqual(self.cli.pending(), entries)
        self.reply(200, {"data": {"cleared": []}})
        self.assertTrue(self.cli.deliver_all())
        attempts = self.conn.request.call_args_list
        self.assertEqual([json.loads(call.args[2]) for call in attempts], [first, first, second])
        self.assertEqual(self.cli.pending(), [])

    def test_prompt_isolation_and_privacy(self):
        def event(member):
            return {"session_id": "s", "agent_id": member, "tool_name": "AskUserQuestion",
                    "cwd": "/private/path", "tool_input": {"questions": [{"question": "Which one?"}]}}
        for name in ("left", "right"):
            self.cli.handle_hook("blocked", "opencode", event(name))
        items = [item for path, item in self.cli.pending()]
        self.assertRegex(items[0]["sender"], "^OpenCode in path #[0-9a-f]{4}$")
        self.assertEqual(items[0]["body"]["body"], "OpenCode asks: Which one?")
        self.assertNotEqual(items[0]["sender"], items[1]["sender"])
        self.assertNotIn("private", json.dumps(items))
        for given, said in [(dict(command="secret", description="Run the tests"), ": Run the tests"),
                            (dict(command="secret"), ""), (dict(description="secret"), ""), ("secret", ""),
                            (dict(file_path="/secret/a.ts", content="secret"), ": a.ts")]:
            data = dict(event("left"), tool_name="Tool", tool_input=given)
            self.assertEqual(self.cli.describe("Claude", data)[1], "Claude wants to use Tool" + said)
        self.cli.handle_hook("resumed", "opencode", dict(event("left"), hook_event_name="PostToolUse"))
        self.assertEqual([item for _, item in self.cli.pending()], [items[1]])

    def test_claude_alerts_only_for_a_prompt_that_stays_open(self):
        asks = {"session_id": "s", "tool_name": "Bash", "cwd": "/work", "hook_event_name": "PermissionRequest"}
        still_open = {"session_id": "s", "hook_event_name": "Notification"}
        ends = dict(asks, hook_event_name="PostToolUse")
        self.cli.handle_hook("blocked", "claude", asks)
        self.assertEqual(self.cli.pending(), [])
        self.cli.handle_hook("resumed", "claude", ends)
        self.cli.handle_hook("blocked", "claude", still_open)
        self.assertEqual(self.cli.pending(), [])
        self.cli.handle_hook("blocked", "claude", asks)
        self.cli.handle_hook("blocked", "claude", still_open)
        self.cli.handle_hook("blocked", "claude", still_open)
        self.assertEqual([item["type"] for _, item in self.cli.pending()], ["attention"])
        self.cli.handle_hook("resumed", "claude", ends)
        self.assertEqual(self.cli.pending(), [])

    def test_question_and_unicode(self):
        code, ident = self.call("--type", "question", "--sender", "build", "--emoji", "🚀",
                                "--message", "🚀" * 1000, "--choice", "Go", "--choice", "Wait",
                                "--link", "https://example.test/1", "--project", "Example")
        self.assertEqual(code, 0)
        body = self.cli.pending()[0][1]["body"]
        self.assertEqual(body["source"]["project"], "Example")
        self.assertEqual(body["requestId"], ident)
        self.assertEqual(body["link"], {"url": "https://example.test/1"})
        self.assertEqual(body["choices"], ["Go", "Wait"])
        self.assertNotIn("agentId", body)
        self.assertEqual(json.loads(self.call("--get", ident)[1])["state"], "queued")
        with self.assertRaises(SystemExit):
            self.call("--answer", ident, "--text", "🌒" * 1001)
        self.http.assert_not_called()

    def test_answer_choice_and_wait(self):
        self.reply(200, {"data": {"requestId": self.id, "state": "answered", "stateAt": 1234}})
        self.assertEqual(self.call("--answer", self.id, "--choice", "2")[0], 0)
        self.assertEqual(json.loads(self.conn.request.call_args.args[2]), {"state": "answered", "choice": 2})
        self.reply(200, {"data": {"id": self.id, "state": "answered", "answer": None}})
        self.assertEqual(json.loads(self.call("--wait", self.id)[1])["state"], "answered")
        self.assertTrue(self.conn.request.call_args.args[1].endswith(self.id + "?wait=240"))

    def test_lamp_receipt_has_no_feed_id(self):
        payload = dict(self.post, source=dict(self.post["source"], type="working"))
        self.reply(201, {"data": self.receipt})
        self.assertEqual(self.cli.ask_server("POST", "", payload)[0], 1)
        self.reply(200, {"data": dict(self.receipt, push="not_sent", id=None)})
        self.assertEqual(self.cli.ask_server("POST", "", payload)[0], 0)

    def test_bad_receipt_keeps_original_operation(self):
        self.cli.queue("POST", "", self.post, kind="info", ident=self.id, sender="build")
        original = self.cli.pending()
        with patch.object(self.cli, "successor_waits", return_value=True):
            for bad in (None, {}, dict(self.receipt, push=" "), dict(self.receipt, push="bad_status")):
                self.reply(201, {"data": bad})
                self.assertFalse(self.cli.deliver_all())
                self.assertEqual(self.cli.pending(), original)
        self.reply(200, {"data": dict(self.receipt, push="unknown", duplicate=True)})
        self.assertTrue(self.cli.deliver_all())
        self.assertEqual(self.cli.pending(), [])
        self.cli.clear(self.id)
        original = self.cli.pending()
        with patch.object(self.cli, "successor_waits", return_value=True):
            for bad in (False, None, -1, 0.1, "1234"):
                self.reply(200, {"data": dict(requestId=self.id, state="cleared", stateAt=bad)})
                self.assertFalse(self.cli.deliver_all())
                self.assertEqual(self.cli.pending(), original)
        self.reply(200, {"data": dict(requestId=self.id, state="cleared", stateAt=1234)})
        self.assertTrue(self.cli.deliver_all())
        self.assertEqual(self.cli.pending(), [])

    def test_refused_clears_and_offline_status(self):
        self.call("--clear", "--sender", "build")
        self.cli.clear(self.id)
        self.reply(409, {"error": {"code": "notice_already_resolved", "message": "already answered"}})
        self.assertTrue(self.cli.deliver_all())
        self.assertFalse(self.cli.refusal(self.id))
        self.cli.queue("POST", "", self.post, kind="info", ident=self.id, sender="build")
        self.cli.save(self.cli.PROBLEM, "check the connection")
        with patch.object(self.conn, "getresponse", side_effect=TimeoutError):
            code, out = self.call("--status")
        self.assertEqual(code, 1)
        for text in ("build", self.id, "already answered", "to deliver: 1", "check the connection"):
            self.assertIn(text, out)
        with patch.object(self.cli, "server", return_value=None):
            self.assertEqual(self.call("--status"), (1, out))

    def test_clearing_an_unsent_request_does_not_report_a_missing_target(self):
        _, ident = self.call("--type", "question", "--sender", "test", "--emoji", "🚀", "--message", "Hi")
        self.call("--clear", "--id", ident)
        self.reply(404, {"error": {"code": "notification_not_found", "message": "not found"}})
        self.assertTrue(self.cli.deliver_all())
        self.assertEqual(list(self.cli.CLEAR_FAILURES.glob("*.json")), [])

    def test_invalid_stdin_explains_the_error(self):
        bad = io.TextIOWrapper(io.BytesIO(b"\xff"))
        error = io.StringIO()
        with patch("sys.stdin", bad), patch("sys.argv", ["notify", "--type", "info", "--emoji", "🚀",
                "--sender", "work", "--message", "-"]), contextlib.redirect_stderr(error):
            with self.assertRaises(SystemExit) as caught:
                self.cli.main()
        self.assertEqual(caught.exception.code, 2)
        self.assertIn("UTF-8", error.getvalue())
        self.http.assert_not_called()

    def test_valid_unicode_fits_the_wire_limit(self):
        question = dict(self.post, source=dict(self.post["source"], type="question"),
                        body="🚀" * 1000, choices=[str(i) + "🌕" * 99 for i in range(6)])
        self.reply(201, {"data": self.receipt})
        self.assertEqual(self.cli.ask_server("POST", "", question)[0], 0)
        data = self.conn.request.call_args.args[2]
        self.assertLessEqual(len(data), 16 * 1024)
        self.assertEqual(json.loads(data), question)


if __name__ == "__main__":
    unittest.main()
