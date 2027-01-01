"""Which board a pane opens and the boards offered to choose from, through the CLI."""
import json
import os
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_tasks_repository import Base, git  # noqa: E402

AGENT = "block:00000000-0000-4000-8000-000000000001"
OTHER = "block:00000000-0000-4000-8000-000000000002"


class BoardsTests(Base):
    def setUp(self):
        super().setUp()
        del self.env["REX_TASK_REPOSITORY"]
        self.home = self.base + "/home"
        self.menu = self.base + "/config.yaml"
        os.makedirs(self.home)
        self.write_menu("repositories:\n  paths: []\n")
        self.env.update(HOME=self.home, DOTFILES_CONFIG=self.menu, XDG_CONFIG_HOME=self.base + "/config",
                        PATH=self.fake_rex() + os.pathsep + os.environ["PATH"])

    def write_menu(self, text):
        """The menu section of the config.yaml the backend reads."""
        Path(self.menu).write_text("menu:\n" + "".join("  " + line + "\n" for line in text.splitlines()))

    def fake_rex(self):
        """No Rex hosts, so no master and no network."""
        folder = self.base + "/bin"
        os.makedirs(folder)
        Path(folder + "/rex").write_text("#!/bin/sh\necho '{\"hosts\":[]}'\n")
        os.chmod(folder + "/rex", 0o755)
        return folder

    def project(self, repository, block=AGENT, directory=None, title="Game"):
        return self.cli([block, "agent"], {"op": "create", "kind": "project", "title": title,
                                           "repository": repository, "directory": directory or self.home})

    def open(self, block=AGENT, directory=None, **extra):
        return self.cli([block, "agent (board)", "--viewer"],
                        dict({"op": "screen", "tab": "tree", "limit": 25, "locate": True,
                              "directory": directory or self.home}, **extra))

    def forget(self):
        os.remove(self.base + "/state/rex/tasks/known.json")

    def test_opens_the_board_the_agent_writes_to(self):
        self.project(self.first)
        reply = self.open()
        self.assertEqual([row["title"] for row in reply["items"]], ["Game"])
        self.assertEqual(reply["located"], {"repository": self.first, "reason": "agent"})
        # Another pane in the same folder has no agent on that board.
        self.assertEqual(self.open(OTHER)["located"], {"repository": self.home, "reason": "folder", "empty": True, "others": 1})

    def test_the_last_board_written_wins_and_reads_do_not_count(self):
        self.project(self.first)
        self.project(self.second, title="Tools")
        self.cli([AGENT, "agent"], {"op": "list", "kind": "project", "repository": self.first, "directory": self.home})
        self.assertEqual(self.open()["located"]["repository"], self.second)

    def test_a_directory_with_projects_wins_once_the_pane_moved_there(self):
        self.project(self.first)
        self.project(self.second, block=OTHER)
        self.assertEqual(self.open(directory=self.second)["located"], {"repository": self.second, "reason": "folder"})
        self.assertEqual(self.open()["located"]["repository"], self.first)

    def test_the_noted_board_beats_an_empty_directory_after_a_move(self):
        self.project(self.first)
        self.assertEqual(self.open(directory=self.second)["located"], {"repository": self.first, "reason": "agent"})

    def test_an_agent_from_before_the_notes_is_found_in_board_history(self):
        self.project(self.first)
        self.project(self.second, block=OTHER)
        self.forget()
        self.write_menu("repositories:\n  paths:\n    - %s\n" % self.base)
        self.assertEqual(self.open()["located"], {"repository": self.first, "reason": "agent"})
        self.assertEqual(self.open(OTHER)["located"], {"repository": self.second, "reason": "agent"})

    def test_a_picked_board_stays_with_the_pane(self):
        self.project(self.first)
        self.project(self.second, block=OTHER)
        self.open(locate=False, remember=True, repository=self.second)
        self.assertEqual(self.open()["located"], {"repository": self.second, "reason": "picked"})
        rows = self.cli(["--boards", self.home, AGENT])["items"]
        self.assertEqual([(row["name"], row.get("agent")) for row in rows if row.get("picked")], [("tools", None)])
        self.project(self.second)
        self.assertEqual(self.open()["located"]["reason"], "agent", "its agent has now worked there")

    def test_comments_from_the_viewer_do_not_move_the_agent(self):
        self.project(self.first)
        created = self.project(self.second, block=OTHER)
        self.cli([AGENT, "agent (board)"], {"op": "create", "kind": "comment", "parent": created["id"],
                                            "description": "Looks good", "repository": self.second, "directory": self.home})
        self.assertEqual(self.open()["located"]["repository"], self.first)

    def test_a_deleted_checkout_and_a_damaged_note_fall_back(self):
        self.project(self.first)
        os.rename(self.first, self.base + "/gone")
        self.assertEqual(self.open()["located"]["repository"], self.home)
        Path(self.base + "/state/rex/tasks/known.json").write_text('{"blocks": {"%s": 5}, "boards": []}' % AGENT)
        self.assertEqual(self.open()["located"]["repository"], self.home)

    def test_a_pane_whose_folder_was_removed_still_finds_boards(self):
        gone = self.base + "/worktree"
        self.project(self.first, directory=gone)
        for directory in (gone, gone + " (deleted)"):
            self.assertEqual(self.open(directory=directory)["located"], {"repository": self.first, "reason": "agent"})
            self.assertEqual([row["name"] for row in self.cli(["--boards", directory, AGENT])["items"]], ["game"])
        self.assertEqual(self.open(OTHER, gone)["located"],
                         {"repository": self.home, "reason": "gone", "empty": True, "others": 1})

    def test_a_noted_board_on_an_unreachable_computer_says_so(self):
        path = Path(self.base + "/state/rex/tasks/known.json")
        os.makedirs(path.parent)
        path.write_text(json.dumps({"blocks": {AGENT: {"at": 1, "board": "team", "directory": self.home}}}))
        with self.assertRaisesRegex(Exception, "Mesh is not running"):
            self.open()

    def test_a_damaged_note_never_fails_a_saved_write(self):
        path = Path(self.base + "/state/rex/tasks/known.json")
        os.makedirs(path.parent)
        path.write_text(json.dumps({"blocks": {AGENT: {"at": "soon"}}, "boards": {self.first: {"at": []}}}))
        self.assertEqual(self.project(self.first)["title"], "Game")
        self.assertEqual(self.open()["located"]["repository"], self.first)

    def test_reading_a_folder_never_creates_a_board(self):
        self.open()
        self.cli(["--boards", self.home, AGENT])
        self.assertFalse(os.path.exists(self.home + "/.tasks"))

    def test_lists_boards_with_projects_first_then_start_menu_repositories(self):
        os.makedirs(self.base + "/src/skipped")
        git("init", "-q", self.base + "/src/zeta")
        git("init", "-q", self.base + "/src/alpha")
        git("init", "-q", self.base + "/src/skipped/deep")
        self.write_menu("repositories:\n  paths:\n    - %s/src\n  exclude: [skipped]\n" % self.base)
        self.project(self.first)
        self.project(self.second, block=OTHER)
        os.utime(self.first + "/.tasks/.board.json", (1, 1))
        rows = self.cli(["--boards", self.home, AGENT])["items"]
        self.assertEqual([(row["name"], row["projects"]) for row in rows],
                         [("tools", 1), ("game", 1), ("alpha", 0), ("home", 0), ("zeta", 0)])
        self.assertEqual([row["name"] for row in rows if row.get("agent")], ["game"])
        self.assertEqual([row["path"] for row in rows if row.get("here")], ["~"])

    def test_worktrees_and_unreadable_notes_do_not_repeat_a_board(self):
        git("-C", self.first, "commit", "--allow-empty", "-qm", "init")
        git("-C", self.first, "worktree", "add", "--detach", "-q", self.base + "/linked")
        self.project(self.base + "/linked")
        rows = self.cli(["--boards", self.base + "/linked"])["items"]
        self.assertEqual([row["repository"] for row in rows], [self.first])

    def test_notes_are_private_and_unchanged_ones_are_not_rewritten(self):
        self.project(self.first)
        path = self.base + "/state/rex/tasks/known.json"
        self.assertEqual(os.stat(path).st_mode & 0o077, 0)
        before = os.stat(path).st_ino
        self.project(self.first, title="Second")
        self.assertEqual(os.stat(path).st_ino, before)
        self.assertEqual(json.loads(Path(path).read_text())["blocks"][AGENT]["repository"], self.first)


if __name__ == "__main__":
    unittest.main()
