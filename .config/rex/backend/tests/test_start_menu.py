"""The Start menu backend: the requests the viewer sends and what a choice remembers."""

import importlib.util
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
        self.config = self.home / "config.yaml"
        self.menu(f"""\
title: test
repositories:
  paths: [{self.home}/dev]
agents:
  - name: claude
    run: sh -c true
items:
  - name: home
    cwd: {self.home}/
  - name: dots
    cwd: {BACKEND.parents[2]}/
  - name: list
    run: ls
    cwd: /
    description: Files here
    icon: folder
    color: blue
    tag: ls
groups:
  - title: Tools
    icon: rocket
    position: bottom
    items:
      - name: top
        run: top
""")
        self.repo = self.home / "dev" / "with space"
        self.git("init", "-q", "-b", "main", str(self.repo))
        self.git("-C", str(self.repo), "commit", "-q", "--allow-empty", "-m", "first commit")
        (self.repo / "new.txt").write_text("x")

    def menu(self, text):
        self.config.write_text("menu:\n" + "".join("  " + line + "\n" for line in text.splitlines()))

    def environment(self):
        keep = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "XDG_", "CLAUDE", "CODEX", "DOTFILES_"))}
        return dict(keep, HOME=str(self.home), DOTFILES_CONFIG=str(self.config), GIT_CONFIG_NOSYSTEM="1",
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
        self.assertEqual([r["pinned"] for r in before["repos"]], [True])
        self.assertEqual([c["name"] for c in before["pinned"]], ["Home"])
        # Home and the dotfiles are always listed, so the entries that only open them are dropped.
        self.assertEqual([(g["title"], g["position"], [i["name"] for i in g["items"]]) for g in before["groups"]],
                         [("Shortcuts", "top", ["list"]), ("Tools", "bottom", ["top"])])
        shortcut = before["groups"][0]["items"][0]
        self.assertEqual((shortcut["description"], shortcut["icon"], shortcut["color"], shortcut["tag"]),
                         ("Files here", "folder", 75, "ls"))
        self.assertEqual(before["agents"], [{"name": "shell", "program": "shell"}, {"name": "claude", "program": "sh"}])
        self.assertEqual(before["agent"], "claude")

        for data in (self.view("scan"), self.view("list")):
            self.assertTrue(data["scanned"])
            dotfiles, repo = data["repos"]
            self.assertEqual((dotfiles["pinned"], repo["pinned"]), (True, False))
            checkouts = [dotfiles["path"]] + [w["path"] for w in dotfiles["worktrees"]]
            self.assertIn(str(BACKEND.parents[2]), checkouts)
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

    def test_an_agent_that_cannot_be_saved_is_named_only_when_leaving(self):
        (self.home / ".local/state").mkdir(parents=True)
        (self.home / ".local/state/start-menu").write_text("a file in its place")
        result = self.ask("pick", request={"agent": "shell", "choice": None})
        self.assertEqual((result.returncode, result.stdout), (1, ""))
        self.assertRegex(result.stderr, r"^state\.json: .*[a-z]")
        result = self.ask("pick", request={"agent": "claude", "choice": {"kind": "repo", "path": str(self.repo)}})
        self.assertEqual((result.returncode, result.stdout), (0, f"{self.repo}\nsh -c true\n"))

    def test_a_folder_that_would_split_the_answer_is_refused(self):
        for choice in ({"kind": "repo", "path": "/tmp\ntouch x"},
                       {"kind": "session", "agent": "claude", "id": "1", "cwd": "/tmp\ntouch x"}):
            result = self.ask("pick", request={"agent": "claude", "choice": choice})
            self.assertEqual((result.returncode, result.stdout), (1, ""))
            self.assertIn("line break", result.stderr)

    def test_row_limits_grow_only_on_auto(self):
        self.assertEqual(self.view("list")["limits"], {"repos": [5, 12], "sessions": [3, 6]})
        self.menu("repositories:\n  paths: [~/nowhere]\n  count: 7\nsessions: false\n")
        data = self.view("list")
        self.assertEqual(data["limits"], {"repos": [7, 7], "sessions": [0, 0]})
        self.assertEqual(data["problem"], "")
        self.assertEqual(self.view("scan")["problem"], "No folder at ~/nowhere. Check menu.repositories.paths in ~/config.yaml")
        self.menu("title: x\n")
        self.assertEqual(self.view("scan")["problem"], "No other repositories found. Set menu.repositories.paths in ~/config.yaml")

    def test_home_and_the_dotfiles_need_no_settings(self):
        self.menu("repositories:\n  count: 0\n")
        for data in (self.view("list"), self.view("scan")):
            self.assertEqual([(c["name"], c["cwd"]) for c in data["pinned"]], [("Home", str(self.home))])
            self.assertEqual(data["groups"], [])
            self.assertEqual([r["pinned"] for r in data["repos"]], [True])
            self.assertEqual(data["problem"], "")

    def test_each_repository_keeps_its_agent(self):
        def opens(choice, agent):
            self.assertEqual(self.ask("pick", request={"agent": agent, "choice": choice}).returncode, 0)
        opens({"kind": "repo", "path": "/a"}, "claude")
        opens({"kind": "repo", "path": "/b/tree", "repo": "/b"}, "shell")
        opens({"kind": "cmd", "cwd": "/c", "run": ""}, "claude")
        opens({"kind": "cmd", "cwd": "/d", "run": "ls"}, "shell")
        data = self.view("list")
        self.assertEqual(data["folder_agents"], {"/a": "claude", "/b": "shell", "/c": "claude"})
        self.assertEqual(data["agent"], "shell")
        self.ask("pick", request={"agent": "claude", "choice": None})
        self.assertEqual(self.view("list")["folder_agents"]["/b"], "shell")

    def test_an_agent_that_is_gone_gives_way_to_the_last_one(self):
        self.ask("pick", request={"agent": "shell", "choice": {"kind": "repo", "path": "/a"}})
        state = self.state()
        state["agents"]["/a"] = "removed"
        (self.home / ".local/state/start-menu/state.json").write_text(json.dumps(state))
        self.assertEqual(self.view("list")["folder_agents"]["/a"], "shell")

    def test_the_terminal_menu_follows_the_repository_too(self):
        spec = importlib.util.spec_from_file_location("terminal_menu", BACKEND.parents[2] / "shell/start-menu.py")
        menu = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(menu)
        def repo(path, pinned=False, trees=()):
            return {"path": path, "pinned": pinned, "worktrees": [{"path": p} for p in trees]}
        cfg = {"count": 1, "sessions": 0, "paths": [], "icons": False,
               "agents": [{"name": "shell"}, {"name": "claude"}, {"name": "codex"}],
               "pinned": [{"name": "Home", "run": "", "cwd": "/h", "pinned": True}],
               "groups": [{"title": "Tools", "position": "bottom", "items": [{"name": "top", "run": "top", "cwd": "/h"}]}]}
        cfg["commands"] = menu.flat_entries(cfg)
        ui = menu.UI(None, cfg, [repo("/dot", True), repo("/a", trees=["/a/tree"]), repo("/b")], [],
                     {"agent": "claude", "agents": {"/a": "codex"}})
        self.assertEqual([i["id"][1] for i in ui.items], ["Home", "/dot", "/a", "top"])
        self.assertEqual([i["key"] for i in ui.items], ["1", "2", "3", "4"])
        self.assertEqual(ui.agent, 1)
        ui.move(2)
        self.assertEqual(ui.agent, 2)
        ui.items = menu.build_items(cfg, ui.repos, 9)
        ui.move(1)
        self.assertEqual((ui.current()["kind"], ui.agent), ("wt", 2))
        ui.move(-3)
        ui.agent = 0
        ui.move(2)
        self.assertEqual((ui.current()["id"][1], ui.agent), ("/a", 0))    # picked by hand: wins over the remembered one

    def test_an_agent_is_drawn_by_the_program_it_runs(self):
        sys.path.insert(0, str(BACKEND))
        from rexbackend.start_menu import program_of
        self.assertEqual([program_of("claude --model x"), program_of("/opt/bin/codex --full-auto"), program_of("cursor-agent"),
                          program_of("", "shell")], ["claude", "codex", "cursor", "shell"])

    def test_an_agent_and_a_project_are_drawn_by_registry_kinds(self):
        from rexbackend import glyphs
        from rexbackend.start_menu import KIND, program_kind, project_kind
        self.assertEqual([program_kind(p) for p in ("claude", "codex", "pi", "shell", "sh", "weird")],
                         ["claude", "codex", "pi", "shell", "agent", "agent"])
        self.assertEqual((project_kind("rust"), project_kind("nonsense")), ("proj_rust", "proj_git"))
        for kind in KIND:
            self.assertIn(project_kind(kind), glyphs.KINDS)
        for program in ("claude", "codex", "opencode", "cursor", "pi", "shell", "agent"):
            self.assertIn(program_kind(program), glyphs.KINDS)

    def test_the_viewer_gets_kinds_and_colours_never_glyphs(self):
        repo = self.view("scan")["repos"][1]
        self.assertEqual((repo["kind"], repo["color"]), ("git", 202))
        self.assertNotIn("icon", repo)
        (self.repo / "Cargo.toml").write_text("")
        repo = self.view("scan")["repos"][1]
        self.assertEqual((repo["kind"], repo["color"]), ("rust", 173))
        self.assertNotIn("icon", repo)

    def test_groups_are_checked(self):
        for text, message in (
                ("groups:\n  - title: A\n    position: side\n    items:\n      - name: x\n        cwd: /\n",
                 "groups[0].position must be top or bottom"),
                ("groups:\n  - title: A\n    items:\n      - name: x\n        cwd: /\n        color: mauve\n",
                 "groups[0].items[0].color must be one of"),
                ("groups:\n  - title: A\n    items:\n      - name: x\n", "groups[0].items[0] needs a 'run' or 'cwd'")):
            with self.subTest(message=message):
                self.menu(text)
                result = self.ask("list")
                self.assertEqual((result.returncode, result.stdout), (1, ""))
                self.assertIn(message, result.stderr)

    def test_an_icon_can_be_written_as_a_code(self):
        self.config.write_text('menu:\n  groups:\n    - title: "Go \\uf135"\n      items:\n        - name: x\n          cwd: /\n'
                               '          icon: "\\uf019"\n          color: 200\n')
        group = self.view("list")["groups"][0]
        self.assertEqual((group["title"], group["items"][0]["icon"], group["items"][0]["color"]),
                         ("Go \uf135", "\uf019", 200))

    def test_settings_problems_are_named(self):
        self.menu("title: x\n   oops\n")
        broken = self.ask("list")
        self.assertEqual((broken.returncode, broken.stdout), (1, ""))
        self.assertIn("line 3", broken.stderr)
        self.config.unlink()
        self.assertIn("No menu section", self.ask("list").stderr)
        self.config.write_text("mesh:\n  host: x\n")
        self.assertIn("No menu section", self.ask("list").stderr)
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
