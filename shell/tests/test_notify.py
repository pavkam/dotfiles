"""Client contract tests with a temporary outbox and no network or delivery workers."""
import contextlib
import importlib.util
import io
import json
import os
import re
import signal
import subprocess
import sys
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch
from uuid import uuid4


class Notify(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        env = patch.dict(os.environ, HOME=scratch.name, ZDOTDIR=scratch.name, XDG_STATE_HOME=scratch.name,
                         DOTFILES_CONFIG=os.path.join(scratch.name, "config.yaml"), NOTIFY_SERVER="private.test")
        env.start()
        self.addCleanup(env.stop)
        os.environ.pop("NOTIFY_HOST", None)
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
                contextlib.redirect_stderr(io.StringIO()) as err:
            code = self.cli.main() or 0
            self.stderr = err.getvalue().strip()
            return code, out.getvalue().strip()

    def refused(self, *args, code=2):
        """A command that fails prints {"error": ...} on stdout, and leaves stderr alone."""
        status, out = self.call(*args)
        self.assertEqual((status, self.stderr), (code, ""))
        return json.loads(out)["error"]

    def sent(self, *args):
        """The code and the request ID of a send, which prints {"id": ...}."""
        code, out = self.call(*args)
        data = json.loads(out)
        return code, data.get("id", data)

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

    def test_prompts_are_told_apart(self):
        def event(member):
            return {"session_id": "s", "agent_id": member, "tool_name": "AskUserQuestion",
                    "cwd": "/private/path", "tool_input": {"questions": [{"question": "Which one?"}]}}
        for name in ("left", "right"):
            self.cli.handle_hook("blocked", "opencode", event(name))
        items = [item for path, item in self.cli.pending()]
        self.assertRegex(items[0]["sender"], "^OpenCode in path #[0-9a-f]{4}$")
        self.assertEqual(items[0]["body"]["body"], "OpenCode asks: Which one?")
        self.assertNotEqual(items[0]["sender"], items[1]["sender"])
        self.assertNotEqual(items[0]["body"]["requestId"], items[1]["body"]["requestId"])
        self.cli.handle_hook("resumed", "opencode", dict(event("left"), hook_event_name="PostToolUse"))
        self.assertEqual([item for _, item in self.cli.pending()], [items[1]])

    def test_prompt_details(self):
        def described(tool, given):
            return self.cli.describe("Claude", dict(tool_name=tool, tool_input=given, cwd="/work/app"))[1]
        for tool, given, body, details in [
            ("Bash", dict(command="ls -l", description="List it"), "Claude wants to run a command: List it",
             "```bash\nls -l\n```"),
            ("Bash", dict(command="cat <<'E'\n````\nE"), "Claude wants to run a command",
             "`````bash\ncat <<'E'\n````\nE\n`````"),
            ("shell", dict(command=["echo", "a b"]), "Claude wants to run a command", "```bash\necho 'a b'\n```"),
            ("REPL", dict(code="1 + 1"), "Claude wants to run a script", "```javascript\n1 + 1\n```"),
            ("Edit", dict(file_path="/work/app/a.py", old_string="x = 1", new_string="x = 2"),
             "Claude wants to change a.py", "```diff\n@@ -1 +1 @@\n-x = 1\n+x = 2\n```"),
            ("Write", dict(file_path="/work/app/b.rs", content="fn main() {}"), "Claude wants to write b.rs",
             "```rust\nfn main() {}\n```"),
            ("Write", dict(file_path="/work/app/LICENSE", content="Free"), "Claude wants to write LICENSE",
             "```\nFree\n```"),
            ("mcp__x__add", dict(title="Hi"), "Claude wants to use mcp__x__add", '```json\n{\n  "title": "Hi"\n}\n```'),
            ("ExitPlanMode", dict(plan="# Plan"), "Claude has a plan for you to approve", "# Plan"),
            ("AskUserQuestion", dict(questions=[dict(question="Which?", options=[dict(label="A", description="first"),
                                                                                dict(label="B")])]),
             "Claude asks: Which?", "**Which?**\n\n- **A**: first\n\n- **B**"),
            ("AskUserQuestion", dict(questions=["odd"]), "Claude asks: odd",
             '```json\n{\n  "questions": [\n    "odd"\n  ]\n}\n```'),
            ("Bash", "odd", "Claude wants to run a command", None),
            ("mcp__f__edit", dict(command="create", path="/etc/x", file_text="all of it"),
             "Claude wants to use mcp__f__edit",
             '```json\n{\n  "command": "create",\n  "path": "/etc/x",\n  "file_text": "all of it"\n}\n```'),
            ("Bash", dict(command="x", description="Try", dangerouslyDisableSandbox=True),
             "Claude wants to run a command: Try",
             '```bash\nx\n```\n\n```json\n{\n  "dangerouslyDisableSandbox": true\n}\n```'),
            ("mcp__db__purge", dict(dry_run=False, keep=0, only="", tags=[], by=None),
             "Claude wants to use mcp__db__purge",
             '```json\n{\n  "dry_run": false,\n  "keep": 0,\n  "only": "",\n  "tags": [],\n  "by": null\n}\n```'),
            ("Edit", dict(file_path="/a.py", old_string="a", new_string="b", replace_all=True),
             "Claude wants to change a.py",
             '```diff\n@@ -1 +1 @@\n-a\n+b\n```\n\n```json\n{\n  "replace_all": true\n}\n```'),
            ("Edit", dict(file_path="/a.py", old_string="a\r\n", new_string="a\n"), "Claude wants to change a.py",
             "```diff\n@@ -1,2 +1,2 @@\n-a␍\n+a\n \n```"),
            ("ExitPlanMode", dict(plan="See ![d](file:arch) and `![x](file:y)`"),
             "Claude has a plan for you to approve", "See [d](file:arch) and `![x](file:y)`"),
            ("AskUserQuestion", dict(questions=[dict(question="Which?\n```\na\n```", multiSelect=True,
                                                     options=[dict(label="A", preview="p")])]),
             "Claude asks: Which? ``` a ```",
             "Which?\n```\na\n```\n\nSeveral answers are possible.\n\n- **A**\n\n```\np\n```"),
            ("AskUserQuestion", dict(questions=[dict(question="Which?"), dict(question="When?")]),
             "Claude asks: Which? (and 1 more)", "**Which?**\n\n**When?**"),
            ("REPL", dict(code="1", description="Count"), "Claude wants to run a script: Count", "```javascript\n1\n```"),
        ]:
            with self.subTest(tool=tool, details=details):
                fields = described(tool, given)
                self.assertEqual((fields["body"], fields.get("details")), (body, details))
        self.assertIn({"label": "Folder", "value": "/work/app"}, fields["facts"])
        long = described("Bash", dict(command="x", description="🚀" * 400))
        self.assertEqual(len(long["body"]), 300)
        self.assertIn("🚀" * 400, long["details"])
        for text in ("`" * 30_000, "`" * 60_000, "x" * 60_000):
            fields = described("Write", dict(file_path="/a", content=text))
            self.assertLessEqual(len(fields["details"]), self.cli.DETAILS)
            self.assertEqual(fields["files"][0]["text"], text)
        with patch.object(self.cli, "FILE_SIZE", 1000):
            self.assertEqual(described("Write", dict(file_path="/a", content="x" * 60_000))["files"], [])

    def test_a_long_command_is_attached_whole(self):
        command = "echo ``` 🚀\n" * 9000
        event = dict(session_id="s", tool_name="Bash", cwd="/work", tool_input=dict(command=command))
        self.cli.handle_hook("blocked", "codex", event)
        body = self.cli.pending()[0][1]["body"]
        self.assertLessEqual(len(body["details"]), self.cli.DETAILS)
        self.assertIn("only the start", body["details"].splitlines()[0])
        attached = body["attachments"][0]
        self.assertEqual(attached["filename"], "command.txt")
        kept = self.cli.ATTACHED / body["requestId"] / attached["sha256"]
        self.assertEqual(kept.read_text(), command.strip("\n"))
        self.cli.handle_hook("resumed", "codex", dict(event, hook_event_name="PostToolUse"))
        self.assertFalse(kept.parent.exists())

    def test_rich_content(self):
        folder = Path(os.environ["HOME"])
        (folder / "Shot 1.png").write_bytes(b"png")
        (folder / "run.log").write_text("log")
        (folder / "c.json").write_text('{"type": "Gauge", "props": {"value": 3}}')
        (folder / "d.md").write_text("See ![](file:shot-1) and ![](chart:speed)\n\n```md\n![](file:none)\n```\n")
        send = ["--type", "failed", "--sender", "build", "--emoji", "🔨", "--message", "Broken"]
        good = [*send, "--details", str(folder / "d.md"), "--fact", "Tests=3 = bad", "--link", "https://a.test/1",
                "--link", "https://a.test/2", "The run", "--file", str(folder / "Shot 1.png"), "The page",
                "--chart", f"speed={folder / 'c.json'}", "--file", str(folder / "run.log")]
        code, ident = self.sent(*good)
        self.assertEqual(code, 0)
        body = self.cli.pending()[0][1]["body"]
        self.assertEqual(body["facts"], [{"label": "Tests", "value": "3 = bad"}])
        self.assertEqual(body["links"], [{"url": "https://a.test/1"}, {"url": "https://a.test/2", "title": "The run"}])
        self.assertEqual([(a["kind"], a["name"], a.get("caption")) for a in body["attachments"]],
                         [("file", "shot-1", "The page"), ("chart", "speed", None), ("file", "run", None)])
        (folder / "run.log").unlink()
        self.assertEqual((self.cli.ATTACHED / ident / body["attachments"][2]["sha256"]).read_text(), "log")
        (folder / "bad.md").write_text("![](file:nope)")
        for wrong in (["--details", str(folder / "bad.md")], ["--file", str(folder / "gone")], ["--fact", "x"],
                      ["--chart", str(folder / "d.md")], ["--link", "http://a.test"], ["--details", str(folder)],
                      ["--file", str(folder / "d.md"), "one", "two"], ["--fact", "a=b"] * 13):
            with self.subTest(wrong=wrong):
                self.refused(*send, *wrong)
        self.refused("--type", "working", "--sender", "a", "--emoji", "🔨", "--fact", "a=b")
        self.assertEqual(len(self.cli.pending()), 1)

    def test_a_send_that_fails_changes_nothing(self):
        door = ["--sender", "a", "--emoji", "🔑", "--message", "Open the door"]
        self.call("--type", "attention", *door)
        before = self.cli.pending()
        log = Path(os.environ["HOME"], "a.log")
        log.write_text("text")
        with patch("shutil.copyfile", side_effect=OSError(28, "No space left on device")):
            self.assertEqual(self.call("--type", "failed", *door, "--file", str(log))[0], 1)
        with patch.object(self.cli, "keep_copy", side_effect=lambda ident, file: log.write_text("x" * 2000) and
                          (self.cli.ATTACHED / ident).mkdir(parents=True) or log.rename(
                              self.cli.ATTACHED / ident / "copy") and {}), patch.object(self.cli, "FILE_SIZE", 1000):
            self.assertEqual(self.call("--type", "failed", *door, "--file", str(log))[0], 2)
        self.assertEqual(self.cli.pending(), before)
        self.assertEqual(list(self.cli.ATTACHED.glob("*")), [])
        chart = Path(os.environ["HOME"], "c.json")
        chart.write_text('{"type": "Gauge", "props": {"value": NaN}}')
        self.refused("--type", "info", *door, "--chart", str(chart))

    def test_private_text_does_not_stay(self):
        asks = dict(session_id="gone", tool_name="Write", cwd="/work", hook_event_name="PermissionRequest",
                    tool_input=dict(file_path="/work/.env", content="private"))
        self.cli.handle_hook("blocked", "claude", asks)
        old = self.cli.ATTACHED / self.id
        old.mkdir(parents=True)
        other = dict(session_id="other", hook_event_name="Stop")
        self.cli.handle_hook("resumed", "claude", other)
        self.cli.forget_copies()
        self.assertEqual((len(list(self.cli.WAITING.glob("*"))), old.exists()), (1, True))
        os.utime(old, (0, 0))
        with patch("time.time", return_value=self.cli.time.time() + 2 * self.cli.DAY):
            self.cli.handle_hook("resumed", "claude", other)
            self.cli.forget_copies()
        self.assertEqual((len(list(self.cli.WAITING.glob("*"))), old.exists()), (0, False))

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

    def ask(self, questions, *answers, during=lambda number: None):
        """Run the ask hook. Each answer settles one question, and None clears it."""
        event = dict(session_id="s", tool_name="AskUserQuestion", cwd="/work/app", hook_event_name="PermissionRequest",
                     tool_input=dict(questions=questions, metadata=dict(source="x")))
        self.sent, answers = [], iter(answers)

        def deliver(_):
            for path, item in self.cli.pending():
                path.unlink()
                if item["method"] == "POST":
                    self.sent.append(item)

        def read(ident, chunk=0, deadline=None):
            during(len(self.sent))
            answer, choices = next(answers), self.sent[-1]["body"].get("choices", [])
            if answer is None:
                return 0, dict(id=ident, state="cleared", answer=None), ""
            choice = choices.index(answer) + 1 if answer in choices else None
            return 0, dict(id=ident, state="answered", choices=choices, answer=dict(choice=choice, text=answer)), ""

        with patch.object(self.cli.time, "sleep", deliver), patch.object(self.cli, "read_notice", read), \
                patch.object(self.cli, "unread", return_value=False), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            self.cli.handle_hook("blocked", "claude", event)
            self.assertEqual(self.cli.pending(), [])
            self.cli.ask("claude", event)
        self.assertEqual(list(self.cli.WAITING.glob("*.json")), [])
        self.event = event
        return json.loads(out.getvalue())["hookSpecificOutput"] if out.getvalue() else None

    def test_answers_from_elsewhere_go_back_to_claude(self):
        colour = dict(question="Which colour?", header="Colour", multiSelect=False,
                      options=[dict(label="Red", description="warm"), dict(label="Blue", description="cool")])
        name = dict(question="Which name?", options=[dict(label="A" * 101), dict(label="B")])
        given = self.ask([colour, name], "Blue", "Something else")
        self.assertEqual(given, dict(hookEventName="PermissionRequest", decision=dict(
            behavior="allow", updatedInput=dict(self.event["tool_input"],
                                                answers={"Which colour?": "Blue", "Which name?": "Something else"}))))
        first, second = self.sent
        self.assertEqual((first["type"], first["body"]["body"], first["body"]["choices"]),
                         ("question", "Which colour?", ["Red", "Blue"]))
        self.assertIn("**Blue**: cool", first["body"]["details"])
        self.assertIn(dict(label="Question", value="1 of 2"), first["body"]["facts"])
        self.assertNotIn("choices", second["body"])  # One label is too long to offer, so the details list them.
        self.assertIn("A" * 101, second["body"]["details"])
        self.assertGreater(first["after"], second["after"] + self.cli.HOOK_DELAY / 2)

    def test_an_answer_at_the_prompt_wins_over_a_later_one(self):
        questions = [dict(question=text) for text in ("One?", "Two?")]
        ends = dict(session_id="s", tool_name="AskUserQuestion", hook_event_name="PostToolUse",
                    tool_input=dict(questions=questions, answers={}))
        for last in (1, 2):
            def at_the_prompt(number, last=last):
                if number == last:
                    self.cli.handle_hook("resumed", "claude", ends)
            with self.subTest(last=last):
                # The other answer arrives all the same, and must not reach Claude.
                self.assertIsNone(self.ask(questions, "Yes", "Yes", during=at_the_prompt))
                self.assertEqual(len(self.sent), last)
                for path, _ in self.cli.pending():
                    path.unlink()

    def test_an_answer_at_the_prompt_ends_the_question(self):
        event = dict(session_id="s", tool_name="AskUserQuestion", tool_input=dict(questions=[dict(question="One?")]))
        marker = self.cli.WAITING / f"{self.cli.marks('claude', event)[2]}-{self.id}.json"
        self.cli.save(marker, dict(id=self.id, since=0, process=os.getpid()))
        other = dict(event, tool_input=dict(questions=[dict(question="Another?")]), hook_event_name="PostToolUse")
        self.cli.handle_hook("resumed", "claude", other)
        # A prompt that opens now may stand in front of the question instead of replacing it.
        self.cli.handle_hook("blocked", "claude", dict(session_id="s", tool_name="Bash", tool_input={}))
        self.assertTrue(marker.exists())
        self.cli.handle_hook("resumed", "claude", dict(event, hook_event_name="PostToolUse"))
        self.assertFalse(marker.exists())
        with patch.object(self.cli, "read_notice") as read, patch.object(self.cli, "unread", return_value=False):
            self.assertIsNone(self.cli.decision(self.id, marker))
        read.assert_not_called()  # Without a connection it ends all the same.
        self.assertEqual([(item["method"], item["path"]) for _, item in self.cli.pending()], [("PUT", f"/{self.id}")])

    def test_a_question_whose_hook_was_killed_is_cleared(self):
        gone = subprocess.Popen(["true"])
        gone.wait()
        marker = self.cli.WAITING / "x-y-z.json"
        self.cli.save(marker, dict(id=self.id, since=0, process=gone.pid))
        self.cli.handle_hook("resumed", "claude", dict(session_id="other", hook_event_name="Stop"))
        self.assertFalse(marker.exists())
        self.assertEqual([item["path"] for _, item in self.cli.pending()], [f"/{self.id}"])

    def test_a_stopped_hook_takes_its_question_back(self):
        script, waiting = Path(__file__).parents[1] / "notify.py", self.cli.WAITING
        event = dict(session_id="s", tool_name="AskUserQuestion", tool_input=dict(questions=[dict(question="One?")]))
        # An address that never answers. The question is still in the outbox when the signal comes.
        Path(os.environ["DOTFILES_CONFIG"]).write_text("notify:\n  server: '127.0.0.1:9'\n")
        hook_env = {key: value for key, value in os.environ.items() if key != "NOTIFY_SERVER"}
        with subprocess.Popen([sys.executable, str(script), "--hook", "ask", "claude"], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, env=hook_env) as hook:
            hook.stdin.write(json.dumps(event).encode())
            hook.stdin.close()
            for _ in range(200):
                if self.cli.pending():
                    break
                time.sleep(0.05)
            self.assertEqual(len(list(waiting.glob("*.json"))), 1)
            time.sleep(0.5)
            hook.send_signal(signal.SIGHUP)
            hook.send_signal(signal.SIGTERM)
            self.assertEqual(hook.wait(timeout=20), 0)
            self.assertEqual(hook.stdout.read(), b"")
        self.assertEqual((list(waiting.glob("*.json")), self.cli.pending()), ([], []))

    def test_several_answers_are_written(self):
        question = dict(question="Which?", multiSelect=True, options=[dict(label="A"), dict(label="B")])
        self.assertEqual(self.ask([question], "A, B")["decision"]["updatedInput"]["answers"], {"Which?": "A, B"})
        self.assertIn(dict(label="Several answers", value="Write them, separated by commas"),
                      self.sent[0]["body"]["facts"])

    def test_a_cleared_question_gives_no_answer(self):
        self.assertIsNone(self.ask([dict(question="One?"), dict(question="Two?")], None))
        self.assertEqual(len(self.sent), 1)

    def test_an_agent_that_is_gone_leaves_no_question(self):
        event = dict(session_id="s", tool_name="AskUserQuestion", tool_input=dict(questions=[dict(question="One?")]))
        with patch.object(self.cli, "unread", return_value=True):
            self.cli.ask("claude", event)
        self.assertEqual(self.cli.pending(), [])
        reader, writer = os.pipe()
        with open(writer, "w") as line, patch("sys.stdout", line):
            self.assertFalse(self.cli.unread())
            os.close(reader)
            self.assertTrue(self.cli.unread())

    def test_only_questions_that_can_be_answered_are_asked(self):
        def own(agent="claude", **given):
            return self.cli.own_questions(agent, dict(tool_name="AskUserQuestion", tool_input=given))
        fine = [dict(question="One?")]
        self.assertEqual(own(questions=fine), fine)
        for wrong in ([], "odd", ["odd"], [dict(question=" ")], fine * 2):
            self.assertEqual(own(questions=wrong), [])
        self.assertEqual(own("opencode", questions=fine), [])
        # Then it stays a prompt that only the terminal can answer.
        self.cli.handle_hook("blocked", "claude", dict(session_id="s", tool_name="AskUserQuestion",
                                                       tool_input=dict(questions=["odd"])))
        self.assertEqual([item["type"] for _, item in self.cli.pending()], ["attention"])

    def test_a_chosen_computer_name_is_shown(self):
        with patch("socket.gethostname", return_value="D12345.local"):
            self.assertEqual(self.cli.place("/work/app"), ("D12345", "app"))
            with patch.dict(os.environ, NOTIFY_HOST="Work Mac"):
                self.assertEqual(self.cli.place("/work/app"), ("Work Mac", "app"))
            Path(os.environ["DOTFILES_CONFIG"]).write_text("notify:\n  host: Config Mac\n")
            self.assertEqual(self.cli.place("/work/app"), ("Config Mac", "app"))
            with patch.dict(os.environ, NOTIFY_HOST="Work Mac"):
                self.assertEqual(self.cli.place("/work/app"), ("Work Mac", "app"))

    def test_question_and_unicode(self):
        code, ident = self.sent("--type", "question", "--sender", "build", "--emoji", "🚀",
                                "--message", "🚀" * 300, "--choice", "Go", "--choice", "Wait",
                                "--link", "https://example.test/1", "--project", "Example")
        self.assertEqual(code, 0)
        body = self.cli.pending()[0][1]["body"]
        self.assertEqual(body["source"]["project"], "Example")
        self.assertEqual(body["requestId"], ident)
        self.assertEqual(body["links"], [{"url": "https://example.test/1"}])
        self.assertEqual(body["choices"], ["Go", "Wait"])
        self.assertNotIn("agentId", body)
        self.assertEqual(json.loads(self.call("--get", ident)[1])["state"], "queued")
        self.refused("--answer", ident, "--text", "🌒" * 1001)
        self.http.assert_not_called()

    def test_answer_choice_and_wait(self):
        self.reply(200, {"data": {"requestId": self.id, "state": "answered", "stateAt": 1234}})
        self.assertEqual(self.call("--answer", self.id, "--choice", "2")[0], 0)
        self.assertEqual(json.loads(self.conn.request.call_args.args[2]), {"state": "answered", "choice": 2})
        self.reply(200, {"data": {"id": self.id, "state": "answered", "answer": None}})
        self.assertEqual(json.loads(self.call("--wait", self.id)[1])["state"], "answered")
        self.assertTrue(self.conn.request.call_args.args[1].endswith(self.id + "?wait=240"))

    def test_block_sends_once_and_waits_through_a_restart(self):
        requests = []

        def server(method, path, body=None, **options):
            requests.append((method, path))
            if method == "POST":
                self.id = body["requestId"]
                self.assertEqual(body["choices"], ["Go", "Stop"])
                self.assertNotIn("block", body)
                return 0, dict(self.receipt, requestId=self.id), ""
            self.assertEqual(sys.stderr.getvalue().strip(), self.id)
            self.assertEqual(options["wait"], 240)
            if len(requests) == 2:
                return 1, None, "restarting"
            if len(requests) == 3:
                return 0, dict(id=self.id, state="open"), ""
            return 0, dict(id=self.id, state="answered", choices=["Go", "Stop"],
                           answer=dict(choice=2, text="Stop"), answeredBy=dict(kind="device")), ""

        with patch.object(self.cli, "start_delivery", self.cli.deliver_all), \
                patch.object(self.cli, "ask_server", side_effect=server), \
                patch.object(self.cli, "time", wraps=self.cli.time) as clock:
            clock.sleep.side_effect = lambda _: None
            clock.monotonic.side_effect = [0, 0, 0, 600, 600, 600, 1200, 1200]
            code, out = self.call("--type", "question", "--sender", "test", "--emoji", "🚀", "--block",
                                  "--message", "Proceed?", "--choice", "Go", "--choice", "Stop")
        self.assertEqual(code, 0)
        self.assertEqual(self.stderr, self.id)
        result = json.loads(out)
        self.assertEqual(result["id"], self.id)
        self.assertEqual(result["answer"], {"choice": 2, "text": "Stop"})
        self.assertEqual(result["answeredBy"], {"kind": "device"})
        self.assertEqual(requests, [("POST", "")] + [("GET", f"/{self.id}?wait=240")] * 3)
        self.assertEqual(self.cli.pending(), [])

    def test_wait_distinguishes_an_answer_from_every_other_outcome(self):
        for state, answer, expected in [
            ("answered", {"text": "Wait until Friday", "choice": None}, 0),
            ("answered", {"text": "No", "choice": 2}, 0),
            ("cleared", None, 4), ("expired", None, 5), ("replaced", None, 6),
            ("answered", None, 7), ("answered", {}, 7), ("answered", {"text": " "}, 7),
            ("answered", {"text": "Yes", "choice": True}, 7), ("answered", {"text": "Yes", "choice": 3}, 7),
            ("answered", {"text": "Yes", "choice": 2}, 7), ("sent", None, 7),
        ]:
            with self.subTest(state=state, answer=answer):
                item = dict(id=self.id, state=state, choices=["Yes", "No"], answer=answer)
                self.reply(200, {"data": item})
                code, out = self.call("--wait", self.id)
                self.assertEqual(code, expected)
                self.assertEqual(json.loads(out), item)

    def test_block_timeout_leaves_the_same_question_for_wait(self):
        with patch.object(self.cli, "time", wraps=self.cli.time) as clock:
            clock.monotonic.side_effect = [10, 11]
            code, out = self.call("--type", "question", "--sender", "test", "--emoji", "🚀",
                                  "--message", "When?", "--block", "--timeout", "1")
        self.assertEqual(code, 3)
        [(path, queued)] = self.cli.pending()
        ident = queued["id"]
        self.assertEqual(json.loads(out), dict(id=ident, state="queued", timedOut=True, answer=None))
        self.assertEqual(self.stderr.splitlines()[0], ident)
        self.assertIn("--wait " + ident, self.stderr)
        self.http.assert_not_called()
        self.reply(201, {"data": dict(self.receipt, requestId=ident)})
        self.assertTrue(self.cli.deliver_all())
        self.assertFalse(path.exists())
        self.reply(200, {"data": dict(id=ident, state="answered", answer=dict(choice=None, text="Tomorrow"))})
        code, out = self.call("--wait", ident)
        self.assertEqual((code, json.loads(out)["answer"]["text"]), (0, "Tomorrow"))
        self.assertEqual([call.args[0] for call in self.conn.request.call_args_list], ["POST", "GET"])

    def test_timeout_bounds_connection_and_reply_and_ignores_late_answers(self):
        self.reply(200, {"data": dict(id=self.id, state="answered", answer=dict(choice=None, text="Go"))})
        with patch.object(self.cli, "time", wraps=self.cli.time) as clock:
            clock.monotonic.side_effect = [0, 0, 0.25, 0.5, 1.1, 1.1]
            code, out = self.call("--wait", self.id, "--timeout", "1")
        self.assertEqual(code, 3)
        self.assertEqual(json.loads(out), dict(id=self.id, state="timed_out", timedOut=True, answer=None))
        self.http.assert_called_with("private.test:8790", timeout=0.75)
        self.conn.sock.settimeout.assert_called_with(0.5)

    def test_wait_deadline_covers_all_the_reads_of_one_reply(self):
        response = self.conn.getresponse.return_value
        response.status = 200
        previous = signal.getsignal(signal.SIGALRM)

        def unfinished():
            self.assertGreater(signal.getitimer(signal.ITIMER_REAL)[0], 0)
            signal.raise_signal(signal.SIGALRM)
            self.fail("the read did not stop")

        with patch.object(response, "read", side_effect=unfinished), \
                patch.object(self.cli, "time", wraps=self.cli.time) as clock:
            clock.monotonic.side_effect = [0, 0, 0, 0, 1, 1]
            code, out = self.call("--wait", self.id, "--timeout", "1")
        self.assertEqual((code, json.loads(out)["state"]), (3, "timed_out"))
        self.assertEqual(signal.getitimer(signal.ITIMER_REAL)[0], 0)
        self.assertEqual(signal.getsignal(signal.SIGALRM), previous)

    def test_refusal_is_not_a_decision(self):
        self.reply(404, {"error": {"code": "notification_not_found"}})
        self.assertEqual(self.refused("--wait", self.id), "notification_not_found")
        self.reply(400, {"error": {"code": "invalid_body"}})
        with patch.object(self.cli, "start_delivery", self.cli.deliver_all):
            code, out = self.call("--type", "question", "--sender", "test", "--emoji", "🚀", "--message", "When?", "--block")
        self.assertEqual((code, self.stderr), (2, self.stderr.splitlines()[0]))
        self.assertEqual(len(self.stderr.splitlines()), 1)
        self.assertIn("not delivered", json.loads(out)["error"])

    def test_block_only_with_a_question(self):
        args = ["--sender", "test", "--emoji", "🚀", "--message", "Proceed?"]
        for wrong in (["--type", "info", *args, "--block"], ["--type", "question", *args, "--timeout", "1"],
                      ["--wait", self.id, "--block"], ["--get", self.id, "--block"], ["--skill", "--block"],
                      ["--answer", self.id, "--choice", "", "--choice", "1"]):
            with self.subTest(wrong=wrong):
                self.refused(*wrong)
        self.assertFalse(self.cli.pending())
        self.http.assert_not_called()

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
        self.assertEqual((code, self.stderr), (1, ""))
        data = json.loads(out)
        self.assertEqual((data["to_deliver"], data["problem"]), (1, "check the connection"))
        self.assertEqual([failure["reason"] for failure in data["clear_failed"]], ["already answered"] * 2)
        self.assertIn("no answer from the server", data["error"])
        self.assertNotIn("server", data)
        for text in ("build", self.id):
            self.assertIn(text, out)
        with patch.object(self.conn, "getresponse", side_effect=TimeoutError):
            code, shown = self.call("--status", "--human")
        self.assertEqual((code, self.stderr), (1, "notify: no answer from the server (TimeoutError)"))
        for text in ("To deliver: 1", "Last problem: check the connection", "Clear failed: already answered"):
            self.assertIn(text, shown)
        self.assertNotIn("\x1b", shown)
        self.assertIn("NOT REACHED", shown)
        with patch.object(self.cli, "server", return_value=None):
            code, out = self.call("--status")
        self.assertEqual(code, 1)
        self.assertEqual(json.loads(out)["to_deliver"], 1)
        self.assertIn("notify.server is not set", json.loads(out)["error"])

    def test_the_server_comes_from_the_environment_then_config_yaml(self):
        Path(os.environ["DOTFILES_CONFIG"]).write_text("notify:\n  server: from.config\n")
        self.assertEqual(self.cli.server(), "private.test:8790")
        del os.environ["NOTIFY_SERVER"]
        self.assertEqual(self.cli.server(), "from.config:8790")
        Path(os.environ["DOTFILES_CONFIG"]).write_text("notify:\n  server: local\n")
        self.assertEqual(self.cli.server(), "127.0.0.1:18791")
        Path(os.environ["DOTFILES_CONFIG"]).unlink()
        self.assertIsNone(self.cli.server())

    def test_clearing_an_unsent_request_does_not_report_a_missing_target(self):
        _, ident = self.sent("--type", "question", "--sender", "test", "--emoji", "🚀", "--message", "Hi")
        self.call("--clear", "--id", ident)
        self.reply(404, {"error": {"code": "notification_not_found", "message": "not found"}})
        self.assertTrue(self.cli.deliver_all())
        self.assertEqual(list(self.cli.CLEAR_FAILURES.glob("*.json")), [])
        self.assertEqual(json.loads(self.call("--get", ident)[1])["state"], "cleared")
        code, out = self.call("--wait", ident)
        self.assertEqual((code, json.loads(out)), (4, dict(id=ident, state="cleared", answer=None)))

    def test_withdrawal_does_not_hide_an_answer_to_an_in_flight_post(self):
        _, ident = self.sent("--type", "question", "--sender", "test", "--emoji", "🚀", "--message", "When?")
        with patch.object(self.conn, "getresponse", side_effect=TimeoutError), \
                patch.object(self.cli, "successor_waits", return_value=True):
            self.assertFalse(self.cli.deliver_all())
        self.conn.request.assert_called_once()
        self.call("--clear", "--sender", "test")
        item = dict(id=ident, state="answered", answer=dict(choice=None, text="Later"))
        self.reply(200, {"data": item})
        code, out = self.call("--wait", ident)
        self.assertEqual((code, json.loads(out)), (0, item))

    def test_ctrl_c_during_a_wait_is_an_error_with_the_id_and_changes_nothing(self):
        _, ident = self.sent("--type", "question", "--sender", "test", "--emoji", "🚀", "--message", "When?")
        self.conn.request.reset_mock()
        with patch.object(self.cli, "pending", return_value=[]), patch.object(self.cli, "read_notice", side_effect=KeyboardInterrupt), \
                patch.object(self.cli, "clear") as clear, patch.object(self.cli, "withdraw") as withdraw:
            code, out = self.call("--wait", ident)
            self.assertEqual((code, self.stderr), (130, ""))
            self.assertIn("notify --wait " + ident, json.loads(out)["error"])
            code, out = self.call("--wait", ident, "--human")
            self.assertEqual((code, out), (130, ""))
            self.assertIn("notify --wait " + ident, self.stderr)
            self.assertNotIn("Traceback", self.stderr)
            code, out = self.call("--type", "question", "--sender", "test", "--emoji", "🚀", "--message", "Again?", "--block")
            self.assertEqual(code, 130)
            self.assertIn("resume with notify --wait", json.loads(out)["error"])
        clear.assert_not_called()
        withdraw.assert_not_called()
        self.conn.request.assert_not_called()

    def test_clear_before_connect_ends_wait_even_while_offline(self):
        _, ident = self.sent("--type", "question", "--sender", "test", "--emoji", "🚀", "--message", "When?")
        with patch.object(self.conn, "connect", side_effect=ConnectionRefusedError), \
                patch.object(self.cli, "successor_waits", return_value=True):
            self.assertFalse(self.cli.deliver_all())
            self.call("--clear", "--all")
            code, out = self.call("--wait", ident, "--timeout", "1")
            self.assertEqual((code, json.loads(out)), (4, dict(id=ident, state="cleared", answer=None)))
            self.assertEqual(json.loads(self.call("--get", ident)[1])["state"], "cleared")
        self.conn.request.assert_not_called()

    def test_clear_during_connect_prevents_the_post(self):
        _, ident = self.sent("--type", "question", "--sender", "test", "--emoji", "🚀", "--message", "When?")
        path, item = self.cli.pending()[0]
        with patch.object(self.conn, "connect", side_effect=lambda: self.call("--clear", "--id", ident)):
            self.cli.deliver_item(path, item)
        self.conn.request.assert_not_called()
        self.assertEqual(self.call("--wait", ident, "--timeout", "1")[0], 4)

    def test_invalid_stdin_explains_the_error(self):
        bad = io.TextIOWrapper(io.BytesIO(b"\xff"))
        with patch("sys.stdin", bad):
            self.assertIn("UTF-8", self.refused("--type", "info", "--emoji", "🚀", "--sender", "work", "--message", "-"))
        self.http.assert_not_called()

    def test_valid_unicode_fits_the_wire_limit(self):
        question = dict(self.post, source=dict(self.post["source"], type="question"),
                        body="🚀" * 300, details="🚀" * 50_000, choices=[str(i) + "🌕" * 99 for i in range(6)])
        self.reply(201, {"data": self.receipt})
        self.assertEqual(self.cli.ask_server("POST", "", question)[0], 0)
        data = self.conn.request.call_args.args[2]
        self.assertLessEqual(len(data), 512 * 1024)
        self.assertEqual(json.loads(data), question)

    def terminal(self, *args, **env):
        """The output on a real terminal: stdout and stderr both claim to be one."""
        class Terminal(io.StringIO):
            def isatty(self):
                return True
        with patch("sys.argv", ["notify", *args]), patch.dict(os.environ, {"TERM": "xterm", **env}), \
                contextlib.redirect_stdout(Terminal()) as out, contextlib.redirect_stderr(Terminal()) as err:
            if "NO_COLOR" not in env:
                os.environ.pop("NO_COLOR", None)
            code = self.cli.main() or 0
            return code, out.getvalue(), err.getvalue()

    def test_sending_and_clearing_print_the_id(self):
        code, out = self.call("--type", "info", "--sender", "a", "--emoji", "🔨", "--message", "Done")
        self.assertEqual(code, 0)
        ident = json.loads(out)["id"]
        self.assertEqual(json.loads(out), {"id": ident})
        self.assertEqual(self.stderr, "")
        code, out = self.call("--clear", "--id", ident, "--json")
        self.assertEqual((code, json.loads(out)), (0, {"id": ident}))
        self.assertEqual(json.loads(self.call("--clear", "--sender", "a")[1]), {"sender": "a"})
        self.assertEqual(json.loads(self.call("--clear", "--all")[1]), {"all": True})
        code, shown = self.call("--human", "--type", "info", "--sender", "a", "--emoji", "🔨", "--message", "Again")
        self.assertRegex(shown, "^Queued [0-9a-f-]{36}$")
        self.assertEqual(self.call("--clear", "--id", ident, "--json", "--human")[1], f"Clearing {ident}")

    def test_json_flag_changes_nothing_and_human_wins(self):
        for args in (["--json"], ["--human", "--json"], ["--json", "--human"]):
            code, out = self.call("--status", *args)
            self.assertEqual(code, 1)
            self.assertEqual(out.startswith("{"), "--human" not in args)
        skill = self.call("--skill")[1]
        for args in (["--json", "--skill"], ["--skill", "--json"], ["--human", "--skill"], ["--skill", "--human", "--json"]):
            self.assertEqual(self.call(*args), (0, skill))
        self.assertIn("name: notify", skill)
        self.assertIn("use --skill on its own", self.refused("--skill", "--block"))
        error = self.refused("--type", "bogus")
        self.assertIn("invalid choice", error)
        code, out = self.call("--human", "--type", "bogus")
        self.assertEqual((code, out), (2, ""))
        self.assertTrue(self.stderr.startswith("notify: error: argument --type: invalid choice") or self.stderr.startswith("notify: "), self.stderr)

    def test_a_person_reads_the_answer_in_colour_on_a_terminal(self):
        item = dict(id=self.id, state="answered", choices=["Go", "Wait"], answer=dict(choice=1, text="Go"), phone="accepted",
                    message="Deploy \x1b[31mnow\x1b[0m?\x1b]0;title\x07", facts=[dict(label="Branch", value="main")],
                    links=[dict(url="https://example.test/1", title="Run")])
        self.reply(200, {"data": item})
        code, out, err = self.terminal("--get", self.id, "--human")
        self.assertEqual((code, err), (0, ""))
        self.assertIn("\x1b[32mAnswered\x1b[0m", out)
        plain = re.sub("\x1b\\[[0-9;]*m", "", out)
        for text in ("Deploy now?", "1. Go", "2. Wait", "Answer: 1. Go", "Phone: accepted by Apple", "Facts", "  Branch: main", "https://example.test/1 Run"):
            self.assertIn(text, plain)
        self.assertNotIn("\x1b", plain)
        self.assertNotIn("title", plain)
        for env in ({"NO_COLOR": "1"}, {"TERM": "dumb"}):
            self.assertNotIn("\x1b", self.terminal("--get", self.id, "--human", **env)[1])
        code, out, err = self.terminal("--get", self.id)
        self.assertEqual(json.loads(out)["answer"]["text"], "Go")
        self.assertNotIn("\x1b[", out)
        self.assertEqual(json.loads(out)["message"], "Deploy \x1b[31mnow\x1b[0m?\x1b]0;title\x07")

    def test_an_unusual_phone_field_is_shown_not_fatal(self):
        for phone in ({"state": "x"}, ["accepted"], 3):
            self.reply(200, {"data": dict(id=self.id, state="open", phone=phone)})
            code, out, err = self.terminal("--get", self.id, "--human")
            self.assertEqual((code, err), (0, ""))
            self.assertIn("Phone: ", re.sub("\x1b\\[[0-9;]*m", "", out))
        self.reply(200, {"data": dict(id=self.id, state="open", push="muted")})
        self.assertIn("Phone: muted by the user", re.sub("\x1b\\[[0-9;]*m", "", self.terminal("--get", self.id, "--human")[1]))

    def test_a_person_reads_waits_and_lists(self):
        self.reply(200, {"data": dict(id=self.id, state="open")})
        for state, word in (("cleared", "Cleared"), ("expired", "Expired"), ("replaced", "Replaced")):
            self.reply(200, {"data": dict(id=self.id, state=state, answer=None)})
            code, out = self.call("--wait", self.id, "--human")
            self.assertEqual((code, out.splitlines()[0]), ({"cleared": 4, "expired": 5, "replaced": 6}[state], f"{word}  {self.id}"))
        self.reply(200, {"data": []})
        self.assertEqual(self.call("--list", "--human"), (0, "Nothing is open."))
        self.assertEqual(self.call("--list"), (0, "[]"))


if __name__ == "__main__":
    unittest.main()
