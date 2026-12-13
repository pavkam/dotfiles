"""Repository identity, transaction rollback and exact legacy cursor preservation."""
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
        with closing(connect(repository.database(nested))) as db:
            tracker = Tracker(db, "block:worker", "Worker")
            tracker.run(dict(op="create", kind="project", title="Game"))
        with closing(connect(repository.database(self.first))) as db:
            self.assertEqual(Tracker(db).run(dict(op="list", kind="project"))["count"], 1)
        with closing(connect(repository.database(self.second))) as db:
            self.assertEqual(Tracker(db).run(dict(op="list", kind="project"))["count"], 0)
        with self.assertRaisesRegex(ValueError, "Git checkout"):
            repository.database(self.base)
        subprocess.run(["git", "-C", str(self.first), "check-ignore", "-q", ".tasks/tasks.sqlite3"], check=True)
        self.assertFalse((linked / ".tasks").exists())
        self.assertFalse(repository.legacy().exists())

    def test_atomic_split_and_resume(self):
        source = repository.legacy()
        with closing(connect(source)) as db:
            t = Tracker(db, "block:worker", "Worker")
            a, b = [t.run(dict(op="create", kind="project", title=name))["id"] for name in ("Game", "Tools")]
            t.run(dict(op="watch", id=a))
            t.run(dict(op="depend", id=b, requires=a))
        with self.assertRaisesRegex(ValueError, "existing host board"):
            connect(repository.database(self.first))
        assignments = [(self.first, [a]), (self.second, [b])]
        with self.assertRaises((sqlite3.IntegrityError, ValueError)):
            migrate.move(source, assignments)
        with closing(connect(source)) as db:
            self.assertEqual(set(migrate.projects(db)), {a, b})
            Tracker(db, "block:worker", "Worker").run(dict(op="undepend", id=b, requires=a))
            revision = Tracker(db).run(dict(op="revision"))["revision"]
        report = migrate.move(source, assignments)
        self.assertEqual(sum(count["items"] for count in report.values()), 2)
        self.assertEqual(migrate.move(source, assignments), {})
        for path, project in ((self.first, a), (self.second, b)):
            with closing(connect(repository.database(path))) as db:
                t = Tracker(db, "block:worker", "Worker")
                self.assertEqual(set(migrate.projects(db)), {project})
                self.assertEqual(t.run(dict(op="revision"))["revision"], revision)
                added = t.run(dict(op="create", kind="project", title="Another"))
                self.assertGreater(added["id"], max(a, b))
                self.assertGreater(added["version"], revision)
        with closing(sqlite3.connect(source)) as old:
            self.assertEqual(migrate.projects(old), {})
