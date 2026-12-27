"""add-session-hook.py keeps an agent's session hooks complete, in order and current."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).parents[1] / "add-session-hook.py"
OLD, RULES, MEMORY = ("/bin/sh -c '\"$HOME/.agents/instructions/load\"" + part + " 2>/dev/null || true'" for part in ("", " rules", " memory"))


class SessionHook(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.path = Path(scratch.name) / "settings.json"

    def add(self, command, marker=".agents/instructions/load"):
        return subprocess.run([sys.executable, str(SCRIPT), str(self.path), command, marker, str(self.path) + ".old"],
                              capture_output=True, text=True, check=True).stdout.strip()

    def commands(self):
        return [hook["command"] for group in json.loads(self.path.read_text())["hooks"]["SessionStart"] for hook in group["hooks"]]

    def test_one_hook_becomes_two_and_stays_so(self):
        self.path.write_text(json.dumps({"theme": "dark", "hooks": {"SessionStart": [
            {"hooks": [{"type": "command", "command": OLD, "timeout": 5}]}, {"hooks": [{"type": "command", "command": "other"}]}]}}))
        steps = [(RULES, ".agents/instructions/load", "updated"), (MEMORY, '.agents/instructions/load" memory', "added")]
        for command, marker, said in steps:
            self.assertEqual(self.add(command, marker), said)
        for command, marker, _ in steps:
            self.assertEqual(self.add(command, marker), "")
        self.assertEqual(self.commands(), [RULES, "other", MEMORY])
        self.assertEqual(json.loads(self.path.read_text())["theme"], "dark")

    def test_a_new_file_gets_the_hook_once(self):
        self.assertEqual((self.add(OLD), self.add(OLD)), ("added", ""))
        self.assertEqual(self.commands(), [OLD])


if __name__ == "__main__":
    unittest.main()
