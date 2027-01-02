"""Run just the skills installer in an isolated home, with no live Mesh or agent."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
AGENTS = (".agents", ".claude", ".cursor", ".codex", ".gemini", ".config/opencode")

class PromptInstall(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name)
        self.env = dict(HOME=scratch.name, TERM="dumb", PATH=os.pathsep.join((str(Path(sys.executable).parent), os.defpath)),
                        MESH_HOSTS="", PYTHONDONTWRITEBYTECODE="1")
        for agent in AGENTS:
            (self.home / agent).mkdir(parents=True)

    def install(self):
        result = subprocess.run(["bash", REPO / "install.sh", "--sections", "skills"], env=self.env, cwd=self.home,
                                text=True, timeout=20, capture_output=True)
        self.assertEqual(result.returncode, 0, (result.stderr, result.stdout))
        for rel in (".agents/hooks/waiting", ".agents/hooks/waiting.py", ".config/opencode/plugins/waiting.ts",
                    ".agents/instructions", ".config/opencode/plugins/instructions.ts"):
            self.assertTrue((self.home / rel).samefile(REPO / rel), rel)
        self.assertTrue(os.access(self.home / ".agents/hooks/waiting", os.X_OK))
        for agent in AGENTS:
            self.assertTrue((self.home / agent / "skills/mesh").samefile(REPO / ".agents/skills/mesh"))
        return result.stdout

    def test_fresh_setup_and_rerun(self):
        self.install()
        codex = self.home / ".codex/hooks.json"
        saved = codex.stat().st_ino
        self.assertNotIn("Hooks in", self.install())
        self.assertEqual(codex.stat().st_ino, saved)
        self.assertFalse((self.home / ".dotfiles.backup/.codex/hooks.json").exists())
        rules = subprocess.check_output([self.home / ".agents/instructions/load", "rules"], text=True,
                                        env=dict(self.env, REX_BLOCK="example"))
        self.assertLess(len(rules), 10000)
        self.assertIn("mesh send human", rules)
        self.assertNotIn("notify", rules)
        guide = subprocess.check_output([self.home / ".local/bin/mesh", "--skill"], text=True, env=self.env)
        for part in ("mesh send human", "--type question", "--choice", "--details", "--file", "--reply-channel",
                     "mesh reply", "mesh save", "content.reply_to"):
            self.assertIn(part, guide)
        self.assertNotIn("notify", guide)


if __name__ == "__main__":
    unittest.main()
