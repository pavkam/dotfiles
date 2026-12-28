"""The Start menu backend: the requests the viewer sends and what a choice remembers."""

import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

BACKEND = Path(__file__).resolve().parents[1]


class StartMenuTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.home = Path(os.path.realpath(directory.name))
        self.config = self.home / "menu.yaml"
        self.config.write_text(f"""\
title: test
repositories:
  paths: [{self.home}/dev]
agents:
  - name: claude
    run: sh -c true
    icon: X
commands:
  - name: home
    cwd: {self.home}
  - name: list
    run: ls
    cwd: /
""")
        self.repo = self.home / "dev" / "with space"
        self.git("init", "-q", "-b", "main", str(self.repo))
        self.git("-C", str(self.repo), "commit", "-q", "--allow-empty", "-m", "first commit")
        (self.repo / "new.txt").write_text("x")

    def environment(self):
        keep = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "XDG_", "CLAUDE", "CODEX", "START_MENU"))}
        return dict(keep, HOME=str(self.home), START_MENU_CONFIG=str(self.config), GIT_CONFIG_NOSYSTEM="1",
                    GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.org",
                    GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.org")

    def git(self, *args):
        subprocess.run(["git", *args], check=True, env=self.environment())

    def ask(self, *args, request=None):
        return subprocess.run([sys.executable, "-B", str(BACKEND), "start_menu", *args], env=self.environment(),
                              input=json.dumps(request) if request is not None else "", capture_output=True, text=True)

    def view(self, op):
        result = self.ask(op)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def state(self):
        return json.loads((self.home / ".local/state/start-menu/state.json").read_text())

    def test_list_answers_before_and_after_a_scan(self):
        before = self.view("list")
        self.assertFalse(before["scanned"])
        self.assertEqual(before["repos"], [])
        self.assertEqual([c["name"] for c in before["commands"]], ["home", "list"])
        self.assertEqual(before["agents"], [{"name": "shell", "icon": ""}, {"name": "claude", "icon": "X"}])
        self.assertEqual(before["agent"], "claude")

        for data in (self.view("scan"), self.view("list")):
            self.assertTrue(data["scanned"])
            repo, = data["repos"]
            self.assertEqual((repo["name"], repo["path"], repo["branch"], repo["dirty"]),
                             ("with space", str(self.repo), "main", 1))
            self.assertEqual(repo["commits"][0][1], "first commit")

    def test_picking_a_repository_runs_the_agent_and_remembers_both(self):
        result = self.ask("pick", request={"agent": "claude", "choice": {"kind": "repo", "path": str(self.repo)}})
        self.assertEqual(result.stdout, f"{self.repo}\nsh -c true\n")
        self.assertEqual(self.state()["agent"], "claude")
        self.assertIn(str(self.repo), self.state()["opened"])

    def test_the_shell_only_changes_folder_and_never_closes_the_tab(self):
        result = self.ask("pick", "--auto", request={"agent": "shell", "choice": {"kind": "repo", "path": str(self.repo)}})
        self.assertEqual(result.stdout, f"{self.repo}\n\n")
        self.assertEqual(self.view("list")["agent"], "shell")

    def test_an_automatic_menu_closes_the_tab_after_a_command(self):
        choice = {"kind": "cmd", "cwd": "/", "run": "ls"}
        self.assertEqual(self.ask("pick", "--auto", request={"agent": "claude", "choice": choice}).stdout, "/\nls\nclose\n")
        self.assertEqual(self.ask("pick", request={"agent": "claude", "choice": choice}).stdout, "/\nls\n")

    def test_a_session_resumes_with_its_own_agent(self):
        choice = {"kind": "session", "agent": "codex", "id": "a b", "cwd": "/"}
        self.assertEqual(self.ask("pick", request={"agent": "claude", "choice": choice}).stdout, "/\ncodex resume 'a b'\n")

    def test_leaving_remembers_the_agent_and_picks_nothing(self):
        self.assertEqual(self.ask("pick", request={"agent": "shell", "choice": None}).stdout, "")
        self.assertEqual(self.state()["agent"], "shell")

    def test_settings_problems_are_named(self):
        self.config.write_text("title: x\n   oops\n")
        broken = self.ask("list")
        self.assertEqual((broken.returncode, broken.stdout), (1, ""))
        self.assertIn("line 2", broken.stderr)
        self.config.unlink()
        self.assertIn("No start menu settings", self.ask("list").stderr)
        self.assertEqual(self.ask("nonsense").returncode, 2)


if __name__ == "__main__":
    unittest.main()
