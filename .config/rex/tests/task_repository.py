"""Repository identity, transaction rollback and exact legacy cursor preservation."""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from contextlib import closing
from unittest.mock import patch

PLUGIN = Path(__file__).resolve().parents[1] / "plugins/tasks"
sys.path.insert(0, str(PLUGIN))
import migrate
import repository
from store import Tracker, connect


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
        with closing(connect(repository.board(nested))) as db:
            tracker = Tracker(db, "block:worker", "Worker")
            tracker.run(dict(op="create", kind="project", title="Game"))
        with closing(connect(repository.board(self.first))) as db:
            self.assertEqual(Tracker(db).run(dict(op="list", kind="project"))["count"], 1)
        with closing(connect(repository.board(self.second))) as db:
            self.assertEqual(Tracker(db).run(dict(op="list", kind="project"))["count"], 0)
        self.assertEqual(repository.board(self.base), self.base / ".tasks")
        subprocess.run(["git", "-C", str(self.first), "check-ignore", "-q", ".tasks/1/project.json"], check=True)
        self.assertFalse((linked / ".tasks").exists())
        self.assertFalse(repository.legacy().exists())

    def test_atomic_split_and_resume(self):
        source = repository.legacy()
        source.parent.mkdir(parents=True)
        a, b, revision = 21, 23, 62
        with sqlite3.connect(source) as db:
            migrate.upgrade(db)
            db.executemany("INSERT INTO items(id,kind,project,title,block_id,agent) VALUES(?,'project',?,?,'block:old','Worker')",
                           [(a, a, "Game"), (b, b, "Tools")])
            db.execute("INSERT INTO dependencies VALUES(?,?)", (b, a))
            db.execute("UPDATE legacy_cursors SET event_floor=?", (revision,))
        assignments = [(self.first, [a]), (self.second, [b])]
        with self.assertRaisesRegex(ValueError, "same board"):
            migrate.move(source, assignments)
        self.assertFalse((self.first / ".tasks/.board.json").exists())
        with sqlite3.connect(source) as db:
            db.execute("DELETE FROM dependencies")
        before = source.read_bytes()
        report = migrate.move(source, assignments)
        self.assertEqual(sum(count["items"] for count in report.values()), 2)
        for path, project in ((self.first, a), (self.second, b)):
            t = Tracker(connect(repository.board(path)), "block:worker", "Worker")
            self.assertEqual([r["id"] for r in t.run(dict(op="list", kind="project"))["items"]], [project])
            self.assertEqual(t.run(dict(op="revision"))["revision"], revision)
            added = t.run(dict(op="create", kind="project", title="Another"))
            self.assertGreater(added["id"], max(a, b))
            self.assertGreater(added["version"], revision)
        self.assertEqual(migrate.move(source, assignments), {})
        self.assertEqual(source.read_bytes(), before)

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
        t = Tracker(connect(repository.board(nested)), "block:worker", "Worker")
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
        self.assertEqual(repository.board(nested), tasks)
        path.unlink()
        self.assertTrue(t.run(dict(op="screen", id=note["id"]))["deleted"])
        self.assertEqual(t.run(dict(op="history", id=note["id"], limit=1))["items"][0]["action"], "deleted")
        self.assertFalse(path.exists())
        replacement = t.run(dict(op="create", kind="comment", parent=57, description="Ready"))
        self.assertGreater(replacement["id"], note["id"])

    def test_interrupted_publication_recovers_before_next_read(self):
        import files
        t = Tracker(connect(repository.board(self.first)), "block:worker", "Worker")
        original = files.atomic_write
        def interrupt(path, data):
            if path.name == "project.json":
                raise OSError("interrupted")
            original(path, data)
        with patch("files.atomic_write", interrupt), self.assertRaisesRegex(OSError, "interrupted"):
            t.run(dict(op="create", kind="project", title="Recovered"))
        self.assertEqual(t.run(dict(op="get", id=1))["title"], "Recovered")
        self.assertFalse((t.db.path / ".pending.json").exists())
        self.assertEqual(t.run(dict(op="list", kind="project"))["count"], 1)
