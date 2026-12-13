"""Repository identity, transaction rollback and exact legacy cursor preservation."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from task_cli import PLUGIN, Tracker, board


class RepositoryTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.first, self.second = self.base / "game", self.base / "tools"
        for path in (self.first, self.second):
            subprocess.run(["git", "init", "-q", str(path)], check=True)
        env = patch.dict(os.environ, XDG_STATE_HOME=str(self.base / "state"), REX_TASK_REPOSITORY=str(self.first))
        env.start()
        self.addCleanup(env.stop)

    def test_worktrees_ignore_and_outside_repository(self):
        subprocess.run(["git", "-C", str(self.first), "-c", "user.name=Test", "-c", "user.email=user@example.invalid",
                        "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-qm", "init"], check=True)
        linked = self.base / "linked tree"
        subprocess.run(["git", "-C", str(self.first), "worktree", "add", "--detach", "-q", str(linked)], check=True)
        nested = linked / "nested"
        nested.mkdir()
        tracker = Tracker("block:worker", "Worker", directory=nested)
        tracker.run(dict(op="create", kind="project", title="Game"))
        for path, count in [(self.first, 1), (self.second, 0)]:
            self.assertEqual(Tracker(directory=path).run(dict(op="list", kind="project"))["count"], count)
        self.assertEqual(board(self.base), self.base / ".tasks")
        subprocess.run(["git", "-C", str(self.first), "check-ignore", "-q", ".tasks/1/project.json"], check=True)
        self.assertFalse((linked / ".tasks").exists())

    def test_folder_board_paths_and_external_edits(self):
        directory = self.base / "plain folder"
        tasks = directory / ".tasks"
        task = tasks / "30/41/57"
        task.mkdir(parents=True)
        (tasks / "30/project.json").write_text('{"title":"Planning"}')
        (tasks / "30/41/lane.json").write_text('{"title":"Build"}')
        detail = task / "task.json"
        detail.write_text('{"title":"Ship","status":"todo"}')
        nested = directory / "src"
        nested.mkdir()
        t = Tracker("block:worker", "Worker", directory=nested)
        tree = t.run(dict(op="screen", tab="tree"))
        self.assertEqual([r["id"] for r in tree["items"]], [30, 41, 57])
        values = json.loads(detail.read_text())
        detail.write_text(json.dumps(dict(values, title="Shipped", status="done")))
        updated = t.run(dict(op="screen", tab="tree", since=tree["revision"]))
        self.assertEqual(updated["items"][0]["effective_status"], "done")
        self.assertEqual(updated["items"][2]["title"], "Shipped")
        body = "Tested **both** paths.\r\n---\n✓"
        note = t.run(dict(op="create", kind="comment", parent=57, description=body))
        path = task / "comments" / f"{note['id']}.md"
        self.assertTrue(path.read_bytes().startswith(b"---\n"))
        self.assertTrue(path.read_bytes().endswith(body.encode()))
        self.assertEqual(t.run(dict(op="get", id=note["id"]))["description"], body)
        self.assertFalse(list(tasks.rglob("*.sqlite3")))
        self.assertEqual(board(nested), tasks)
        path.unlink()
        self.assertTrue(t.run(dict(op="screen", id=note["id"]))["deleted"])
        self.assertEqual(t.run(dict(op="history", id=note["id"], limit=1))["items"][0]["action"], "deleted")
        self.assertFalse(path.exists())
        replacement = t.run(dict(op="create", kind="comment", parent=57, description="Ready"))
        self.assertGreater(replacement["id"], note["id"])

    def test_interrupted_publication_recovers_before_next_read(self):
        t = Tracker("block:worker", "Worker", directory=self.first)
        # Fail after the real Lua writer durably publishes its transaction journal.
        fault = """
        package.path=arg[1].."/?.lua;"..package.path
        local sys=require("system")
        local atomic=sys.atomic
        function sys.atomic(path,data)
          if path:match("/project%.json$") then error("interrupted") end
          return atomic(path,data)
        end
        require("files").transaction(arg[2],true,function(db)
          require("engine").new(db,"block:worker","Worker",""):run({op="create",kind="project",title="Recovered"})
        end)
        """
        run = subprocess.run(["lua", "-", str(PLUGIN), str(self.first / ".tasks")],
                             input=fault, text=True, capture_output=True)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("interrupted", run.stderr)
        self.assertEqual(t.run(dict(op="get", id=1))["title"], "Recovered")
        self.assertFalse((self.first / ".tasks/.pending.json").exists())
        self.assertEqual(t.run(dict(op="list", kind="project"))["count"], 1)


if __name__ == "__main__":
    unittest.main()
