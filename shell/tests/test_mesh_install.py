"""Install the public CLI and agent instructions into an isolated account."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]


class MeshInstall(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name)
        self.binary = self.home / ".local/bin/mesh"
        self.env = {
            "HOME": str(self.home), "SHELL": "/bin/zsh", "TERM": "dumb",
            "PATH": os.pathsep.join((str(Path(sys.executable).parent), os.environ["PATH"])),
            "PYTHONDONTWRITEBYTECODE": "1", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
        }
        for directory in (".codex", ".config/opencode"):
            (self.home / directory).mkdir(parents=True)
        (self.home / ".zshenv.local").write_text('export MESH_HOST="station"\nexport MESH_SSH_HOSTS=""\n')

    def command(self, *args):
        result = subprocess.run(args, cwd=self.home, env=self.env, stdin=subprocess.DEVNULL,
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, (args, result.stderr, result.stdout))
        return result.stdout

    def install(self):
        self.command("bash", REPO / "install.sh", "--skills-only")
        self.assertTrue(self.binary.is_symlink())
        self.assertTrue(self.binary.samefile(REPO / "shell/mesh.py"))

    def test_fresh_install_and_rerun(self):
        self.install()
        original = self.binary.lstat().st_ino
        for directory in (".agents", ".claude", ".codex", ".config/opencode"):
            skill = self.home / directory / "skills/mesh/SKILL.md"
            self.assertTrue(skill.samefile(REPO / ".agents/skills/mesh/SKILL.md"))
        self.assertEqual(self.command(self.binary, "--skill").strip(), skill.read_text().strip())
        self.assertIn("mesh join", self.command(self.home / ".agents/instructions/load", "rules"))
        self.assertFalse(json.loads(self.command(self.binary, "status", "--json"))["running"])
        self.addCleanup(self.command, self.binary, "stop")
        member = json.loads(self.command(self.binary, "join", "--agent", "lead", "--role", "lead",
                                         "--from", "inbox", "--json"))
        self.assertEqual(member["address"], "lead@station")
        self.assertEqual([row["id"] for row in member.pop("available")], ["general"])
        self.install()
        self.assertEqual(self.binary.lstat().st_ino, original)
        self.assertFalse((self.home / ".dotfiles.backup/.local/bin/mesh").exists())
        self.assertEqual(json.loads(self.command(self.binary, "list", "--json")), [member])
        self.command(self.binary, "leave", "--agent", "lead")

    def test_preserves_an_existing_command(self):
        self.binary.parent.mkdir(parents=True)
        self.binary.write_text("previous command")
        self.install()
        self.install()
        backup = self.home / ".dotfiles.backup/.local/bin/mesh"
        self.assertEqual(backup.read_text(), "previous command")
        self.assertFalse(backup.with_name("mesh.1").exists())
