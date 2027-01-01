"""Prompt reminders use only Mesh and never answer the agent's prompt."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
HOOK = ROOT / ".agents/hooks/waiting"
EVENT = dict(session_id="test-session", hook_event_name="PermissionRequest", cwd="/private/location",
             tool_name="Bash", tool_input={"command": "private text"})


class Waiting(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name)
        env = patch.dict(os.environ, HOME=scratch.name, XDG_STATE_HOME=scratch.name, REX_BLOCK="test",
                         CODEX_THREAD_ID="parent")
        env.start()
        self.addCleanup(env.stop)
        spec = importlib.util.spec_from_file_location("waiting", HOOK.with_suffix(".py"))
        self.hook = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.hook)
        self.hook.MESH.parent.mkdir(parents=True)
        self.hook.MESH.write_text(f"""#!{sys.executable}
import json, os, sys
with open(os.path.join(os.environ['HOME'], 'calls'), 'a') as calls:
    print(json.dumps([sys.argv[1:], os.environ.get('CODEX_THREAD_ID')]), file=calls)
print('untrusted response')
print('error', file=sys.stderr)
sys.exit(3)
""")
        self.hook.MESH.chmod(0o700)

    def calls(self):
        path = self.home / "calls"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def markers(self):
        return list(self.hook.STATE.glob("*.open"))

    def run_hook(self, event, agent="claude", action="asked", **env):
        result = subprocess.run([HOOK, action, agent], input=json.dumps(event), text=True, timeout=4,
                                capture_output=True, env=dict(os.environ, **env))
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "", ""))

    def test_a_long_command_needs_confirmation_and_is_sent_only_once(self):
        self.run_hook(EVENT)
        marker, = self.markers()
        self.assertEqual(marker.read_bytes(), b"")
        self.assertEqual(self.calls(), [])
        earlier = time.time() - self.hook.DELAY - 1
        os.utime(marker, (earlier, earlier))
        for _ in range(2):
            self.run_hook(dict(session_id=EVENT["session_id"], hook_event_name="Notification"))
        (args, _), = self.calls()
        self.assertEqual(args, ["send", "human", "Claude needs your permission. Review the prompt in its session.",
                                "--type", "attention"])
        self.assertEqual(self.markers(), [])

    def test_codex_sends_as_its_own_thread_without_tool_or_folder_details(self):
        self.hook.DELAY = 0
        self.hook.asked("codex", dict(EVENT, tool_name="private tool name"))
        (args, thread), = self.calls()
        self.assertEqual(thread, EVENT["session_id"])
        self.assertEqual(args[:2], ["send", "human"])
        self.assertEqual(args[3:], ["--type", "attention"])
        self.assertIn("Codex", args[2])
        self.assertNotIn("private", args[2])
        self.assertEqual(self.markers(), [])

    def test_native_questions_and_plans_send_only_an_attention_message(self):
        self.hook.DELAY = 0
        for tool in ("AskUserQuestion", "ExitPlanMode"):
            self.hook.asked("claude", dict(EVENT, tool_name=tool, tool_input={"questions": [
                {"question": "private question", "options": [{"label": "yes"}, {"label": "no"}]}]}))
        self.assertEqual(len(self.calls()), 2)
        for args, _ in self.calls():
            self.assertEqual(args[:2], ["send", "human"])
            self.assertEqual(args[3:], ["--type", "attention"])
            self.assertNotIn("private", args[2])
            self.assertIn("in its session", args[2])

    def test_prompt_settled_during_delay_sends_nothing(self):
        for event in ("PostToolUse", "Stop", "Interrupt", "SessionEnd"):
            def settle(_):
                self.hook.settled("codex", dict(EVENT, hook_event_name=event))

            with patch.object(self.hook.time, "sleep", side_effect=settle):
                self.hook.asked("codex", EVENT)
            self.assertEqual(self.markers(), [])
        self.assertEqual(self.calls(), [])

    def test_replacement_does_not_inherit_the_first_timer(self):
        with patch.object(self.hook, "tell"):
            self.hook.asked("codex", EVENT)
            first, = self.markers()
            self.hook.asked("codex", EVENT)
        second, = self.markers()
        self.assertNotEqual(first, second)
        self.hook.DELAY = 0
        self.hook.tell(first, "codex", EVENT)
        self.assertEqual(self.calls(), [])
        self.hook.tell(second, "codex", EVENT)
        self.assertEqual(len(self.calls()), 1)

    def test_late_completion_cannot_cancel_next_use_of_the_same_tool(self):
        first = dict(EVENT, tool_use_id="old-call")
        second = dict(EVENT, tool_use_id="new-call")
        self.run_hook(first)
        self.run_hook(second)
        current, = self.markers()
        for event in ("PostToolUse", "PostToolUseFailure"):
            self.run_hook(dict(first, hook_event_name=event), action="settled")
            self.assertEqual(self.markers(), [current])
        self.run_hook(dict(second, hook_event_name="PostToolUse"), action="settled")
        self.assertEqual(self.markers(), [])
        self.assertEqual(self.calls(), [])

    def test_tool_name_is_the_fallback_when_either_event_lacks_an_id(self):
        for asking, done in (({}, {"tool_use_id": "id"}), ({"tool_use_id": "id"}, {})):
            self.hook.asked("claude", {**EVENT, **asking})
            self.hook.settled("claude", dict(EVENT, hook_event_name="PostToolUse", **done))
            self.assertEqual(self.markers(), [])

    def test_cleanup_respects_session_member_and_tool(self):
        for extra in ({}, {"session_id": "other"}, {"agent_id": "helper"}):
            self.hook.asked("claude", {**EVENT, **extra})
        self.assertEqual(len(self.markers()), 3)
        self.hook.settled("claude", dict(EVENT, hook_event_name="PostToolUse", tool_name="Edit"))
        self.assertEqual(len(self.markers()), 3)
        self.hook.settled("claude", dict(EVENT, hook_event_name="SubagentStop", agent_id="helper"))
        self.assertEqual(len(self.markers()), 2)
        self.run_hook(dict(EVENT, hook_event_name="PostToolUseFailure"), action="settled")
        stale, = self.markers()
        os.utime(stale, (0, 0))
        self.hook.settled("claude", dict(EVENT, hook_event_name="SessionEnd"))
        self.assertEqual(self.markers(), [])
        self.assertEqual(self.calls(), [])

    def test_invalid_input_or_no_rex_is_silent(self):
        self.run_hook(EVENT, REX_BLOCK="")
        self.run_hook({}, agent="codex")
        self.run_hook("malformed")
        self.assertEqual(self.markers(), [])
        self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()
