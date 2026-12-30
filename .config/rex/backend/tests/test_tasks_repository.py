"""Board location, repository identity, recovery and board stamps, through the CLI."""
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))
from rexbackend.tasks import files, local_request, repository, transport  # noqa: E402
from rexbackend.tasks.values import Failure  # noqa: E402

GIT = ["git", "-c", "user.name=Test", "-c", "user.email=user@example.invalid", "-c", "commit.gpgsign=false"]


def git(*args):
    subprocess.run([*GIT, *args], check=True, capture_output=True)


class Base(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.base = os.path.realpath(directory.name)
        self.first, self.second = self.base + "/game", self.base + "/tools"
        git("init", "-q", self.first)
        git("init", "-q", self.second)
        self.env = dict(os.environ, XDG_STATE_HOME=self.base + "/state", REX_TASK_REPOSITORY=self.first,
                        PYTHONDONTWRITEBYTECODE="1")

    def cli(self, args, request=None):
        run = subprocess.run([sys.executable, str(BACKEND), "tasks", *args], env=self.env, capture_output=True,
                             text=True, input=json.dumps(request) if request is not None else None)
        if run.returncode:
            raise Failure(run.stderr.strip())
        return json.loads(run.stdout)

    def board(self, directory):
        return self.cli(["--resolve", "local", directory, ""])["repository"] + "/.tasks"

    def tracker(self, block="", agent="", directory=None):
        def run(request):
            request = dict(request, pane_name="")
            if directory:
                request["repository"] = directory
            return self.cli([block, agent], request)
        return run


class LocationTests(Base):
    def setUp(self):
        super().setUp()
        git("-C", self.first, "commit", "--allow-empty", "-qm", "init")
        self.linked = self.base + "/linked tree"
        git("-C", self.first, "worktree", "add", "--detach", "-q", self.linked)

    def test_main_worktree_from_subdirectories_and_linked_worktrees(self):
        for stray in (self.linked + "/.tasks", self.linked + "/src/.tasks", self.first + "/src/.tasks"):
            os.makedirs(stray)
        for directory in (self.first, self.first + "/src", self.linked, self.linked + "/src"):
            self.assertEqual(repository.root(directory), self.first)
        self.assertEqual(self.board(self.linked + "/src"), self.first + "/.tasks")

    def test_symlinked_directories_resolve_to_the_checkout(self):
        os.symlink(self.linked, self.base + "/alias")
        self.assertEqual(repository.root(self.base + "/alias"), self.first)

    def test_reports_why_a_directory_cannot_be_resolved(self):
        with self.assertRaisesRegex(Failure, "Cannot resolve the board for .*/missing: .*No such file"):
            repository.root(self.base + "/missing")
        with self.assertRaisesRegex(Failure, "Not a directory"):
            repository.root(self.first + "/.git/HEAD")

    def test_first_board_goes_to_the_main_checkout_ignored_by_git(self):
        nested = self.linked + "/nested"
        os.makedirs(nested)
        self.tracker("block:worker", "Worker", nested)({"op": "create", "kind": "project", "title": "Game"})
        self.assertEqual(self.tracker(directory=self.first)({"op": "list", "kind": "project"})["count"], 1)
        self.assertEqual(self.tracker(directory=self.second)({"op": "list", "kind": "project"})["count"], 0)
        self.assertEqual(self.board(self.base), self.base + "/.tasks")
        git("-C", self.first, "check-ignore", "-q", ".tasks/1/project.json")
        self.assertFalse(os.path.exists(self.linked + "/.tasks"))


class BoardTests(Base):
    def test_ssh_reads_outlast_the_lock_without_extending_writes(self):
        for op in ("screen", "get", "show"):
            timeout = transport.ssh_timeout({"op": op})
            self.assertGreater(timeout, 12)
            self.assertLess(timeout, 20)
        self.assertEqual(transport.ssh_timeout({"op": "screen", "timeout": 50}), 66)
        self.assertEqual(transport.ssh_timeout({"op": "decide"}), 12)

    def write(self, path, text):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        Path(path).write_text(text)

    def test_folder_board_edited_outside_tasks(self):
        directory = self.base + "/plain folder"
        board = directory + "/.tasks"
        task = board + "/30/41/57"
        self.write(board + "/30/project.json", '{"title":"Planning"}')
        self.write(board + "/30/41/lane.json", '{"title":"Build"}')
        detail = task + "/task.json"
        self.write(detail, '{"title":"Ship","status":"todo"}')
        nested = directory + "/src"
        os.makedirs(nested)
        run = self.tracker("block:worker", "Worker", nested)
        tree = run({"op": "screen", "tab": "tree"})
        self.assertEqual([row["id"] for row in tree["items"]], [30, 41, 57])
        self.write(detail, '{"title":"Shipped","status":"done"}')
        updated = run({"op": "screen", "tab": "tree", "since": tree["revision"]})
        self.assertEqual(updated["items"][0]["effective_status"], "done")
        self.assertEqual(updated["items"][2]["title"], "Shipped")
        body = "Tested **both** paths.\r\n---\n✓"
        note = run({"op": "create", "kind": "comment", "parent": 57, "description": body})
        comment = "%s/comments/%d.md" % (task, note["id"])
        raw = Path(comment).read_bytes().decode()
        self.assertTrue(raw.startswith("---\n") and raw.endswith(body))
        self.assertEqual(run({"op": "get", "id": note["id"]})["description"], body)
        self.assertEqual(self.board(nested), board)
        os.remove(comment)
        self.assertTrue(run({"op": "screen", "id": note["id"]})["deleted"])
        self.assertEqual(run({"op": "history", "id": note["id"], "limit": 1})["items"][0]["action"], "deleted")
        self.assertFalse(os.path.exists(comment))
        self.assertGreater(run({"op": "create", "kind": "comment", "parent": 57, "description": "Ready"})["id"],
                           note["id"])

    def test_removed_project_is_absent_from_live_feeds(self):
        directory = self.base + "/external"
        project = Path(directory) / ".tasks/30"
        self.write(str(project / "project.json"), '{"title":"Earlier project"}')
        run = self.tracker("block:worker", "Worker", directory)
        event = run({"op": "history"})["items"][0]
        run({"op": "watch", "id": 30, "since": 0})
        project.rename(Path(directory) / "backup")
        for tab in ("tree", "history", "inbox", "timeline"):
            self.assertEqual(run({"op": "screen", "tab": tab})["count"], 0)
        self.assertEqual(run({"op": "watches"})["count"], 0)
        self.assertEqual(run({"op": "history", "id": 30})["count"], 0)
        with self.assertRaisesRegex(Failure, "No matching history entry"):
            run({"op": "event", "id": event["id"]})

    def test_interrupted_publication_recovers_before_the_next_read(self):
        # Fail after the writer durably publishes its transaction journal.
        fault = ("import sys; sys.path.insert(0, sys.argv[1])\n"
                 "from rexbackend.tasks import engine, files, system\n"
                 "atomic = system.atomic\n"
                 "def interrupted(path, data):\n"
                 "    if path.endswith('/project.json'): raise OSError('interrupted')\n"
                 "    return atomic(path, data)\n"
                 "system.atomic = interrupted\n"
                 "files.transaction(sys.argv[2], True, lambda db: engine.new(db, 'block:worker', 'Worker', '')"
                 ".run({'op': 'create', 'kind': 'project', 'title': 'Recovered'}))\n")
        failed = subprocess.run([sys.executable, "-c", fault, str(BACKEND), self.first + "/.tasks"], env=self.env,
                                capture_output=True, text=True)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn("interrupted", failed.stderr)
        run = self.tracker("block:worker", "Worker", self.first)
        self.assertEqual(run({"op": "get", "id": 1})["title"], "Recovered")
        self.assertFalse(os.path.exists(self.first + "/.tasks/.pending.json"))
        self.assertEqual(run({"op": "list", "kind": "project"})["count"], 1)

    def test_first_screen_has_its_own_stamp_even_if_a_writer_runs_as_the_lock_drops(self):
        run = self.tracker("block:worker", "Worker", self.first)
        run({"op": "create", "kind": "project", "title": "First"})
        start = run({"op": "screen", "tab": "decisions"})
        self.assertRegex(start["stamp"], r"^[0-9a-f]{64}$")
        transaction = files.transaction

        def interrupt(*args):
            result = transaction(*args)
            run({"op": "create", "kind": "project", "title": "Second"})
            return result

        with patch.object(files, "transaction", side_effect=interrupt), patch.dict(os.environ, self.env):
            older = local_request("block:worker", "Worker", {"op": "screen", "repository": self.first}, "")
        self.assertEqual(older["stamp"], start["stamp"])
        newer = run({"op": "screen", "timeout": 1, "since": older["revision"], "stamp": older["stamp"]})
        self.assertGreater(newer["revision"], older["revision"])
        self.assertNotEqual(newer["stamp"], older["stamp"])

    def test_long_poll_with_a_stamp_never_skips_a_change(self):
        run = self.tracker("block:12345678-1234-1234-1234-123456789abc", "Worker", self.first)
        run({"op": "create", "kind": "project", "title": "Stamped"})
        start = run({"op": "revision", "since": 0, "timeout": 1})
        self.assertRegex(start.get("stamp", ""), r"^[0-9a-f]{64}$")
        quiet = run({"op": "revision", "since": start["revision"], "timeout": 1, "stamp": start["stamp"]})
        self.assertEqual((quiet["revision"], quiet["stamp"]), (start["revision"], start["stamp"]))
        run({"op": "create", "kind": "project", "title": "Changed"})
        moved = run({"op": "revision", "since": start["revision"], "timeout": 1, "stamp": start["stamp"]})
        self.assertGreater(moved["revision"], start["revision"])
        self.assertNotEqual(moved["stamp"], start["stamp"])


class IdentityTests(unittest.TestCase):
    def test_every_form_of_one_origin_has_one_name(self):
        for url in ("git@GitHub.com:Org/Repo.git", "ssh://git@github.com:22/Org/Repo",
                    "https://user:secret@github.com/Org/Repo/", "https://github.com/Org/Repo.git",
                    "ssh://github.com/Org//Repo.git/"):
            self.assertEqual(repository.normalize_origin(url), "github.com/Org/Repo")
        self.assertEqual(repository.normalize_origin("git@host:~/repo.git"), "host/repo")
        self.assertEqual(repository.normalize_origin("/srv/git/x.git"), "file:/srv/git/x")
        self.assertEqual(repository.normalize_origin("file:///srv/git/x.git/"), "file:/srv/git/x")
        self.assertIsNone(repository.normalize_origin("   "))

    def test_clones_and_worktrees_share_a_key(self):
        with TemporaryDirectory() as directory:
            base = os.path.realpath(directory)
            main = base + "/main"
            git("init", "-q", main)
            git("-C", main, "commit", "--allow-empty", "-qm", "root")
            git("-C", main, "remote", "add", "origin", "git@github.com:Org/Game.git")
            clone = base + "/elsewhere/game"
            git("clone", "-q", main, clone)
            git("-C", clone, "remote", "set-url", "origin", "https://github.com/Org/Game")
            linked = base + "/linked"
            git("-C", main, "worktree", "add", "--detach", "-q", linked)
            with patch.dict(os.environ, HOME=base):
                ident = repository.identity(main)
                self.assertEqual(ident["origin"], "github.com/Org/Game")
                self.assertEqual(len(ident["root"]), 40)
                self.assertEqual(ident["key"], "git:github.com/Org/Game#" + ident["root"])
                self.assertEqual(repository.identity(clone)["key"], ident["key"], "a clone elsewhere shares the board")
                self.assertEqual(repository.identity(linked)["key"], ident["key"], "a worktree shares the board")
                git("-C", clone, "remote", "remove", "origin")
                self.assertEqual(repository.identity(clone)["key"], "root:" + ident["root"])
                os.makedirs(base + "/plain")
                self.assertTrue(repository.identity(base + "/plain")["key"].startswith("path:"))


if __name__ == "__main__":
    unittest.main()
