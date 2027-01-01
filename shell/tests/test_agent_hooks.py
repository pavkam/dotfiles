"""agent-hooks.py keeps the hooks of these dotfiles complete and current, and touches nothing else."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).parents[1] / "agent-hooks.py"
OLD = "/bin/sh -c '\"$HOME/.agents/instructions/load\" 2>/dev/null || true'"


class AgentHooks(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.path = Path(scratch.name) / "settings.json"
        self.backup = Path(scratch.name) / "old/settings.json"

    def run_script(self, agent="claude", check=True):
        return subprocess.run([sys.executable, str(SCRIPT), agent, str(self.path), str(self.backup)],
                              capture_output=True, text=True, check=check)

    def update(self, agent="claude"):
        return self.run_script(agent).stdout.strip()

    def read(self):
        return json.loads(self.path.read_text())

    def write(self, settings):
        self.path.write_text(json.dumps(settings))

    def commands(self, event="SessionStart"):
        return [hook["command"] for group in self.read()["hooks"].get(event, []) for hook in group.get("hooks", [group])]

    def test_a_new_file_gets_every_hook_once(self):
        for agent, count in (("claude", 15), ("codex", 9), ("cursor", 1)):
            self.path.unlink(missing_ok=True)
            self.assertEqual(self.update(agent), f"{count} added")
            before = self.path.stat()
            self.assertEqual(self.update(agent), "")
            # Not even written again.
            self.assertEqual(before.st_ino, self.path.stat().st_ino)
        self.assertFalse(self.backup.exists())
        self.assertEqual(self.read()["version"], 1)

    def test_sessions_join_and_leave_mesh(self):
        for agent in ("claude", "codex"):
            self.path.unlink(missing_ok=True)
            self.update(agent)
            for event, when in (("SessionStart", "start"), ("SessionEnd", "end")):
                self.assertEqual(sum(f'mesh" hook {when} {agent}' in command for command in self.commands(event)), 1)

    def test_prompts_only_have_async_reminders(self):
        for agent in ("claude", "codex"):
            self.path.unlink(missing_ok=True)
            self.update(agent)
            hooks = self.read()["hooks"]
            for event in ("PermissionRequest", "Notification") if agent == "claude" else ("PermissionRequest",):
                group, = hooks[event]
                self.assertEqual(group.get("matcher"), "permission_prompt" if event == "Notification" else None)
                hook, = group["hooks"]
                self.assertIn(f'waiting" asked {agent}', hook["command"])
                self.assertTrue(hook["async"])
                self.assertGreater(hook["timeout"], 30)
            self.assertEqual(len([s for s in self.commands("SessionEnd") if 'waiting" settled' in s]), 1)

    def test_upgrade_removes_blocking_question_hook_but_preserves_neighbor(self):
        def legacy(action):
            return {"type": "command", "command": f"/bin/sh -c '\"$HOME/.agents/hooks/notify\" {action} claude || true'"}

        mine = {"type": "command", "command": "my-permission-hook", "timeout": 12}
        custom = legacy("ask")
        custom["command"] += " && my-script"
        settings = {"hooks": {
            "PermissionRequest": [
                {"hooks": [legacy("blocked")]},
                {"matcher": "AskUserQuestion", "hooks": [legacy("ask"), mine]},
            ],
            "PostToolUse": [{"hooks": [legacy("resumed"), custom]}],
        }}
        self.write(settings)
        self.update()
        self.assertEqual(json.loads(self.backup.read_text()), settings)
        permission, question = self.read()["hooks"]["PermissionRequest"]
        self.assertTrue(permission["hooks"][0]["async"])
        self.assertEqual(question, {"matcher": "AskUserQuestion", "hooks": [mine]})
        resumed, unmodified = self.commands("PostToolUse")
        self.assertIn('waiting" settled claude', resumed)
        self.assertEqual(unmodified, custom["command"])
        self.assertEqual(self.update(), "")

    def test_an_older_form_changes_where_it_stands(self):
        other = {"matcher": "startup", "hooks": [{"type": "command", "command": "other"}]}
        self.write({"theme": "dark", "hooks": {"SessionStart": [
            {"hooks": [{"type": "command", "command": OLD, "timeout": 5}]}, other], "Stop": [other]}})
        self.assertEqual(self.update(), "14 added, 1 changed")
        commands = self.commands()
        self.assertIn('load" rules', commands[0])
        self.assertEqual(commands[1], "other")
        self.assertEqual(self.read()["theme"], "dark")
        self.assertEqual(self.read()["hooks"]["Stop"][0], other)
        self.assertEqual(json.loads(self.backup.read_text())["hooks"]["SessionStart"][0]["hooks"][0]["command"], OLD)
        self.assertEqual(self.update(), "")

    def test_what_differs_is_mended(self):
        self.update()
        good = self.read()
        settings = self.read()
        ask = settings["hooks"]["Notification"][0]
        ask["matcher"] = "Bash"
        settings["hooks"]["SessionStart"][0]["hooks"][0]["timeout"] = 99
        settings["hooks"]["SessionEnd"][0]["hooks"][0]["async"] = True
        del settings["hooks"]["Stop"]
        self.write(settings)
        self.assertEqual(self.update(), "1 added, 3 changed")
        self.assertEqual(self.read(), good | {"hooks": self.read()["hooks"]})
        for event, groups in good["hooks"].items():
            self.assertCountEqual(self.read()["hooks"][event], groups)

    def test_hooks_that_are_no_longer_wanted_go(self):
        self.update()
        good, settings = self.read(), self.read()
        gone = "/bin/sh -c '\"$HOME/.agents/hooks/notify\" blocked claude || true'"
        mine = {"type": "command", "command": "echo .agents/hooks/notify"}
        settings["hooks"]["PreToolUse"] = [{"hooks": [{"type": "command", "command": gone}]}]
        settings["hooks"]["Stop"].insert(0, {"hooks": [mine, {"type": "command", "command": gone}]})
        settings["hooks"]["Mine"] = []
        self.write(settings)
        self.assertEqual(self.update(), "2 removed")
        self.assertNotIn("PreToolUse", self.read()["hooks"])
        # A hook of the user's stays, also one that names our script, and so does an empty list.
        self.assertEqual(self.read()["hooks"]["Stop"], [{"hooks": [mine]}, *good["hooks"]["Stop"]])
        self.assertEqual(self.read()["hooks"]["Mine"], [])

    def test_a_twin_goes_and_a_shared_group_stays(self):
        self.update()
        settings = self.read()
        start = settings["hooks"]["SessionStart"]
        twin = dict(start[0]["hooks"][0])
        start[0]["hooks"].append({"type": "command", "command": "mine"})
        start.append({"hooks": [twin]})
        self.write(settings)
        self.assertEqual(self.update(), "1 removed")
        self.assertEqual(len(self.commands()), 4)
        self.assertIn("mine", self.commands())

    def test_a_link_and_the_mode_of_the_file_stay(self):
        real = self.path.with_name("real.json")
        real.write_text('{"name": "é"}')
        real.chmod(0o600)
        self.path.symlink_to(real)
        self.update()
        self.assertTrue(self.path.is_symlink())
        self.assertEqual(real.stat().st_mode & 0o777, 0o600)
        self.assertIn("é", real.read_text())

    def test_a_failed_write_leaves_nothing_behind(self):
        self.write({"theme": "dark"})
        self.backup.parent.write_text("a file where the folder should be")
        before = self.path.read_text()
        result = self.run_script(check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("Traceback", result.stderr)
        self.assertEqual(self.path.read_text(), before)
        self.assertEqual(sorted(p.name for p in self.path.parent.iterdir()), ["old", "settings.json"])

    def test_a_file_that_is_not_understood_is_left_alone(self):
        for text in ("{", "[]", '{"hooks": []}', '{"hooks": {"Stop": {}}}'):
            self.path.write_text(text)
            result = self.run_script(check=False)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(str(self.path), result.stderr)
            self.assertNotIn("Traceback", result.stderr)
            self.assertEqual(self.path.read_text(), text)


if __name__ == "__main__":
    unittest.main()
