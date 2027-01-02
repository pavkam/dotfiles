"""Install the public CLI and agent instructions into an isolated account."""
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mesh_rig import REX, Pane  # noqa: E402

REPO = Path(__file__).resolve().parents[4]


class MeshInstall(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name)
        self.binary = self.home / ".local/bin/mesh"
        self.env = {
            "HOME": str(self.home), "SHELL": "/bin/zsh", "TERM": "dumb",
            "PATH": os.pathsep.join((str(self.home / ".local/bin"), str(Path(sys.executable).parent), os.environ["PATH"])),
            # A daemon that outlives an interrupted test finds the real rex, so it must link nobody.
            "DOTFILES_CONFIG": str(self.home / "config.yaml"), "PYTHONDONTWRITEBYTECODE": "1", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
        }
        for directory in (".codex", ".config/opencode"):
            (self.home / directory).mkdir(parents=True)
        (self.home / "config.yaml").write_text("mesh:\n  host: station\n  hosts: []\n")

    def command(self, *args):
        result = subprocess.run(args, cwd=self.home, env=self.env, stdin=subprocess.DEVNULL,
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, (args, result.stderr, result.stdout))
        return result.stdout

    def install(self):
        self.command("bash", REPO / "install.sh", "--sections", "skills")
        self.assertTrue(self.binary.is_symlink())
        self.assertTrue(self.binary.samefile(REPO / ".config/rex/plugins/mesh/mesh"))

    def test_fresh_install_and_rerun(self):
        self.install()
        original = self.binary.lstat().st_ino
        for directory in (".agents", ".claude", ".codex", ".config/opencode"):
            skill = self.home / directory / "skills/mesh/SKILL.md"
            self.assertTrue(skill.samefile(REPO / ".agents/skills/mesh/SKILL.md"))
        self.assertEqual(self.command(self.binary, "--skill").strip(), skill.read_text().strip())
        self.assertIn("mesh join", self.command(self.home / ".agents/instructions/load", "rules"))
        project = self.home / ".local/bin/project"
        self.assertTrue(project.samefile(REPO / ".config/rex/plugins/tasks/project"))
        guide = (REPO / ".agents/skills/projects/SKILL.md").read_text()
        self.assertEqual(self.command(project, "--skill").strip(), guide.strip())
        self.assertFalse(json.loads(self.command(self.binary, "status"))["running"])
        self.addCleanup(self.command, self.binary, "stop")
        (self.binary.parent / "rex").write_text("#!" + sys.executable + "\n" + REX)
        (self.binary.parent / "rex").chmod(0o700)
        pane = Pane(self.home, "lead")
        self.addCleanup(pane.exit)

        def lead(*args):
            result = pane.run([self.binary, *args], dict(self.env, REX_BLOCK=pane.block))
            self.assertEqual(result.returncode, 0, (args, result.stderr, result.stdout))
            return json.loads(result.stdout)
        member = lead("join", "--role", "lead", "--description", "Check the release")
        self.assertEqual(member["address"], f"lead-{pane.block[6:]}@station")
        self.assertEqual([row["id"] for row in member.pop("available")], ["general"])
        self.install()
        self.assertEqual(self.binary.lstat().st_ino, original)
        self.assertFalse((self.home / ".dotfiles.backup/.local/bin/mesh").exists())
        self.assertEqual(json.loads(self.command(self.binary, "list")), [member])
        lead("leave")

    def test_an_update_restarts_a_daemon_with_older_code(self):
        self.install()
        older = self.home / "older"
        shutil.copytree(REPO / ".config/rex/backend", older / "backend", ignore=shutil.ignore_patterns("tests", "__pycache__"))
        shutil.copytree(REPO / ".config/rex/plugins/mesh", older / "plugins/mesh")
        with (older / "backend/rexbackend/mesh/__init__.py").open("a") as code:
            code.write("# Older.\n")
        (self.binary.parent / "rex").write_text("#!" + sys.executable + "\n" + REX)
        (self.binary.parent / "rex").chmod(0o700)
        self.addCleanup(self.command, self.binary, "stop")
        self.command(older / "plugins/mesh/mesh", "start")
        self.assertIn("warning", json.loads(self.command(self.binary, "status")))
        self.install()
        status = json.loads(self.command(self.binary, "status"))
        self.assertTrue(status["running"])
        self.assertNotIn("warning", status)

    def test_hooks_are_added_and_brought_up_to_date(self):
        claude, codex = self.home / ".claude/settings.json", self.home / ".codex/hooks.json"
        said = self.command("bash", REPO / "install.sh", "--sections", "skills")
        self.assertIn("Codex asks you to review its hooks", said)
        good = claude.read_text(), codex.read_text()
        said = self.command("bash", REPO / "install.sh", "--sections", "skills")
        self.assertNotIn("Codex asks", said)
        self.assertNotIn("Hooks in", said)
        self.assertEqual((claude.read_text(), codex.read_text()), good)
        self.assertFalse((self.home / ".dotfiles.backup/.codex/hooks.json").exists())
        older = good[0].replace("hook start claude", "hook begin claude")
        claude.write_text(older)
        said = self.command("bash", REPO / "install.sh", "--sections", "skills")
        self.assertIn("Hooks in ~/.claude/settings.json: 1 changed.", said)
        self.assertEqual(claude.read_text(), good[0])
        self.assertEqual((self.home / ".dotfiles.backup/.claude/settings.json").read_text(), older)

    def test_preserves_an_existing_command(self):
        self.binary.parent.mkdir(parents=True)
        self.binary.write_text("previous command")
        self.install()
        self.install()
        backup = self.home / ".dotfiles.backup/.local/bin/mesh"
        self.assertEqual(backup.read_text(), "previous command")
        self.assertFalse(backup.with_name("mesh.1").exists())
