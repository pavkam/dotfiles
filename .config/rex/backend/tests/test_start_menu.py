"""The Start menu backend: the requests the viewer sends and what a choice remembers."""

import json
import os
from pathlib import Path
import shutil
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

    def test_a_folder_that_would_split_the_answer_is_refused(self):
        for choice in ({"kind": "repo", "path": "/tmp\ntouch x"},
                       {"kind": "session", "agent": "claude", "id": "1", "cwd": "/tmp\ntouch x"}):
            result = self.ask("pick", request={"agent": "claude", "choice": choice})
            self.assertEqual((result.returncode, result.stdout), (1, ""))
            self.assertIn("line break", result.stderr)

    def test_row_limits_grow_only_on_auto(self):
        self.assertEqual(self.view("list")["limits"], {"repos": [5, 12], "sessions": [3, 6]})
        self.config.write_text("repositories:\n  paths: [~/nowhere]\n  count: 7\nsessions: false\n")
        data = self.view("list")
        self.assertEqual(data["limits"], {"repos": [7, 7], "sessions": [0, 0]})
        self.assertEqual((data["missing"], data["config"]), (["~/nowhere"], "~/menu.yaml"))

    def test_settings_problems_are_named(self):
        self.config.write_text("title: x\n   oops\n")
        broken = self.ask("list")
        self.assertEqual((broken.returncode, broken.stdout), (1, ""))
        self.assertIn("line 2", broken.stderr)
        self.config.unlink()
        self.assertIn("No start menu settings", self.ask("list").stderr)
        self.assertEqual(self.ask("nonsense").returncode, 2)


@unittest.skipUnless(shutil.which("zsh"), "needs zsh")
class ShellTests(unittest.TestCase):
    """shell/start-menu.zsh with a stand-in for rex and for the terminal menu."""

    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.home = Path(os.path.realpath(directory.name))
        (self.home / "bin").mkdir()
        (self.home / "picked").mkdir()

    def run_menu(self, rex, env=None, args=""):
        self.program("rex", 'print -rl -- "$@" > $HOME/rex.args\nfor a; do [[ $a == result=* ]] && result=${a#result=}; done\n' + rex)
        self.program("python3", 'print -r -- "$HOME"; print -r -- "print from-terminal"')
        return subprocess.run(
            ["zsh", "-f", "-c", f'source "$1"; start-menu {args}; print -r -- "rc=$? in $PWD"', "zsh",
             str(BACKEND.parents[2] / "shell/start-menu.zsh")],
            env={"HOME": str(self.home), "PATH": f"{self.home}/bin:{os.environ['PATH']}", "REX_BLOCK": "block:1", **(env or {})},
            cwd="/", capture_output=True, text=True)

    def program(self, name, body):
        path = self.home / "bin" / name
        path.write_text(f"#!{shutil.which('zsh')} -f\n{body}\n")
        path.chmod(0o755)

    def leftovers(self):
        return [p.name for p in (self.home / ".local/state/start-menu").iterdir()]

    def test_the_viewer_runs_in_this_pane_and_its_choice_runs_here(self):
        result = self.run_menu('print -rl -- "$HOME/picked" "print chosen" > $result')
        self.assertEqual(result.stdout, f"chosen\nrc=0 in {self.home}/picked\n")
        words = (self.home / "rex.args").read_text().split("\n")
        self.assertEqual(words[:3], ["do", "-b", "block:1"])
        self.assertNotIn("auto=true", words)
        self.assertEqual(self.leftovers(), ["rex.log"])

    def test_leaving_the_viewer_keeps_the_shell_where_it_is(self):
        self.assertEqual(self.run_menu("exit 0").stdout, "rc=0 in /\n")

    def test_an_automatic_menu_closes_the_shell_unless_the_command_is_missing(self):
        pick = 'print -rl -- "$HOME/picked" "{}" close > $result'
        done = self.run_menu(pick.format("(exit 3)"), args="--auto")
        self.assertEqual((done.returncode, done.stdout), (3, ""))
        self.assertIn("auto=true", (self.home / "rex.args").read_text())
        self.assertIn("rc=127", self.run_menu(pick.format("no-such-command"), args="--auto").stdout)

    def test_a_viewer_that_fails_gives_way_to_the_terminal_menu(self):
        result = self.run_menu("print -u2 broken; exit 1")
        self.assertIn("from-terminal", result.stdout)
        self.assertEqual((self.home / ".local/state/start-menu/rex.log").read_text(), "broken\n")

    def test_the_terminal_menu_runs_in_tmux_and_outside_rex(self):
        for env in ({"TMUX": "x"}, {"REX_BLOCK": ""}):
            with self.subTest(env=env):
                self.assertIn("from-terminal", self.run_menu("exit 0", env).stdout)
                self.assertFalse((self.home / "rex.args").exists())


if __name__ == "__main__":
    unittest.main()
