"""The Tasks board on disk: JSON bytes, documents, snapshots, rollback and recovery.

Run with python3 -B -m unittest discover -s backend/tests from .config/rex.
"""
import importlib
import json
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
answer = importlib.import_module("rexbackend.tasks").answer
engine, files, jsonx, repository, system, transport, values = (
    importlib.import_module("rexbackend.tasks." + name)
    for name in ("engine", "files", "jsonx", "repository", "system", "transport", "values"))
DEFAULTS, Failure = values.DEFAULTS, values.Failure


class JsonTests(unittest.TestCase):
    def test_bytes_match_the_board_format(self):
        self.assertEqual(jsonx.encode([]), "[]")
        self.assertEqual(jsonx.encode({}), "{}")
        self.assertEqual(jsonx.encode(jsonx.decode('{"items":[],"a":[null,false,true]}'), True),
                         '{\n  "a": [\n    null,\n    false,\n    true\n  ],\n  "items": []\n}')
        self.assertEqual(jsonx.decode('"\\ud83d\\ude80"'), "🚀")
        self.assertEqual(jsonx.encode(jsonx.decode('"\\b\\f\\n\\r\\t\\u0001\\u0000\\/\\\\\\""')),
                         '"\\b\\f\\n\\r\\t\\u0001\\u0000/\\\\\\""')
        self.assertEqual(jsonx.encode(jsonx.decode('[1,-0.0,1e-5,1e15,1e16,1.0000000000000002,9223372036854775808]')),
                         '[1,-0.0,1e-05,1000000000000000.0,1e+16,1.0000000000000002,9223372036854775808]')
        self.assertEqual(jsonx.decode("9223372036854775807"), 2 ** 63 - 1)
        self.assertEqual(jsonx.inline(jsonx.decode('{"z":1,"a":[1,2]}')), '{"z": 1, "a": [1, 2]}')

    def test_invalid_documents(self):
        for invalid in ['[]!', '01', '1.', '.5', '--1', '1e+', '[1,]', '[,1]', '{"a":}', '{"a":1,}', 'nul',
                        '"\\x00"', '"\\ud800"', '"\\udc00"', '"\0"', b'"\xff"', '1e9999', 'NaN']:
            with self.assertRaises(jsonx.Error, msg=repr(invalid)):
                jsonx.decode(invalid)
        cyclic = {}
        cyclic["self"] = cyclic
        with self.assertRaises(jsonx.Error):
            jsonx.encode(cyclic)


def read(path):
    return Path(path).read_bytes().decode("utf-8")


class BoardTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = os.path.realpath(directory.name)
        self.path = self.root + "/space ' and newline\n/.tasks"

    def create(self, db):
        for item_id, kind in enumerate(["project", "lane", "task", "comment"], 1):
            row = dict(DEFAULTS, id=item_id, project=1, kind=kind)
            if item_id > 1:
                row["lane"], row["parent"] = 2, item_id - 1
            if item_id == 4:
                row["description"] = "Checked **both** paths.\r\n---\n✓"
                row["priorité"] = "haute"
                row["extra"] = jsonx.decode('{"z":1,"a":[null,2]}')
            else:
                row["title"] = "Day %d" % item_id
            if item_id == 3:
                row["status"] = "backlog"
            db.items[item_id] = row
        for event_id in (9, 256, 255):
            db.events[event_id] = {"id": event_id, "item": 1, "project": 1, "lane": None, "parent": None,
                                   "changes": {"title": [None, "Day 1"]}}

    def test_board(self):
        path = self.path

        def empty(db):
            self.assertEqual((db.items, db.events, db.revision), ({}, {}, 0))
            self.assertEqual(db.state["watches"], [])
        files.transaction(path, False, empty)
        self.assertFalse(os.path.exists(os.path.dirname(path)), "a read never creates a board")

        files.transaction(path, True, self.create)
        board, project, note = path + "/.board.json", path + "/1/project.json", path + "/1/2/3/comments/4.md"
        self.assertEqual(read(path + "/.gitignore"), "*\n")
        self.assertEqual(read(project), '{\n  "title": "Day 1"\n}\n')
        self.assertEqual(read(note), '---\nextra: {"z": 1, "a": [null, 2]}\npriorité: "haute"\n---\n'
                                     'Checked **both** paths.\r\n---\n✓')
        state = json.loads(read(board))
        self.assertEqual(state["fingerprints"]["1"][0], system.sha256(read(project)))
        bucket = json.loads(read(path + "/.history/0.json"))
        self.assertEqual([e["id"] for e in bucket], [9, 255])
        self.assertIsNone(bucket[0]["lane"])
        self.assertEqual(json.loads(read(path + "/.history/1.json"))[0]["id"], 256)

        # A transaction returning normally ingests external edits. Failed callbacks
        # and failed optimistic checks leave the prior board revision intact.
        calls = []

        class Fake:
            def __init__(self, db):
                self.db = db

            def archive_file(self, item_id, index):
                calls.append("archive %d" % item_id)
                assert item_id == 4 and index[1] == "comment"
                row = {"id": item_id, "project": 1, "lane": 2, "parent": 3, "kind": "comment", "title": "",
                       "deleted": 1}
                self.db.items[item_id] = row
                self.db.state["removed_files"] = {str(item_id): row}

            def record_file_edit(self, row, is_new):
                calls.append(("create " if is_new else "edit ") + str(row["id"]))
                row["version"] = 257

            def refresh(self, ids):
                assert list(ids) == [1, 2, 3, 4, 8], ids
                calls.append("refresh")

        def fake_new(db, block, agent, pane):
            assert (block, agent, pane) == ("files", "File edit", "")
            return Fake(db)

        with patch("rexbackend.tasks.engine.new", fake_new):
            before = read(board)

            def unchanged(db):
                self.assertNotIn("lane", db.items[1])
                self.assertNotIn("superseded_by", db.items[1])
                self.assertEqual(db.items[4]["priorité"], "haute")
                self.assertIsNone(db.events[9]["parent"])
                self.assertEqual(db.revision, 256)
                self.assertIn("\r\n", db.items[4]["description"])
            files.transaction(path, True, unchanged)
            self.assertEqual((calls, read(board)), ([], before))

            def rollback(db):
                db.items[1]["title"] = "Rolled back"
                raise Failure("rollback")
            with self.assertRaisesRegex(Failure, "rollback"):
                files.transaction(path, True, rollback)

            def stale(db):
                db.items[1]["title"] = "Stale edit"
                Path(project).write_text('{"title":"External"}')
            with self.assertRaisesRegex(Failure, "File changed during"):
                files.transaction(path, True, stale)
            self.assertEqual((read(board), read(project)), (before, '{"title":"External"}'))
            os.remove(note)
            os.mkdir(path + "/8")
            Path(path + "/8/project.json").write_text('{"title":"Another"}')

            def edited(db):
                self.assertEqual(db.items[1]["title"], "External")
                self.assertEqual(db.items[4]["deleted"], 1)
                self.assertEqual(db.items[8]["title"], "Another")
            files.transaction(path, False, edited)
            self.assertEqual(calls, ["archive 4", "edit 1", "create 8", "refresh"])
            self.assertIsNone(json.loads(read(board))["removed_files"]["4"]["superseded_by"])
            files.transaction(path, False, lambda db: self.assertNotIn("superseded_by", db.items[4]))
            self.assertEqual(len(calls), 4)

            atomic = system.atomic

            def interrupted(target, data):
                if target.endswith("/1/project.json"):
                    raise OSError("simulated interruption")
                return atomic(target, data)
            with patch("rexbackend.tasks.system.atomic", interrupted):
                with self.assertRaisesRegex(OSError, "simulated interruption"):
                    files.transaction(path, True, lambda db: db.items[1].update(title="Recovered"))
            self.assertTrue(os.path.exists(path + "/.pending.json"))
            files.transaction(path, False, lambda db: self.assertEqual(db.items[1]["title"], "Recovered"))
            self.assertFalse(os.path.exists(path + "/.pending.json"))
            self.assertEqual(len(calls), 4)

        pending = path + "/.pending.json"
        Path(pending).write_text(jsonx.encode({".gitignore": "changed", "../escape": "bad"}))
        with self.assertRaisesRegex(Failure, "Invalid file"):
            files.transaction(path, False, lambda db: None)
        self.assertEqual(read(path + "/.gitignore"), "*\n")
        os.remove(pending)
        os.symlink(self.root, path + "/9")
        Path(pending).write_text(jsonx.encode({"9/project.json": "bad"}))
        with self.assertRaisesRegex(Failure, "Unsafe board path"):
            files.transaction(path, False, lambda db: None)
        self.assertFalse(os.path.exists(self.root + "/project.json"))
        os.remove(pending)
        with self.assertRaisesRegex(Failure, "Unsafe board path"):
            files.transaction(path, False, lambda db: None)
        os.remove(path + "/9")
        os.symlink(self.root + "/missing", pending)
        with self.assertRaisesRegex(Failure, "Unsafe board path"):
            files.transaction(path, False, lambda db: None)
        os.remove(pending)

        os.symlink(path, self.root + "/linked")
        with self.assertRaisesRegex(Failure, "symbolic link"):
            files.transaction(self.root + "/linked", False, lambda db: None)
        os.mkdir(path + "/8/3")
        Path(path + "/8/3/lane.json").write_text("{}")
        with self.assertRaisesRegex(Failure, "Duplicate item ID #3"):
            files.transaction(path, False, lambda db: None)

    def test_delete_project_replays_and_preserves_other_projects(self):
        root = Path(self.path)
        def run(op, **args):
            return files.transaction(self.path, engine.is_write(op), lambda db:
                                     engine.new(db, "block:one", "Writer", "").run(dict(args, op=op)))

        files.transaction(self.path, True, self.create)
        other = run("create", kind="project", title="Keep me")
        run("scope", id=3, repo="repo", path="discard/file")
        run("watch", id=3, since=0)
        run("coordinate", id=1)
        run("attach", id=3, location="discard/patch")
        reminder = run("remind", project=1, delay=600, description="discard reminder")
        old = run("revision")["revision"]
        # Interrupt after publishing part of the deletion, then finish the
        # journal on the next read. The second batch also has retained work.
        remove = os.remove
        def interrupt(path):
            if path.endswith("/1/project.json"):
                raise OSError("interrupted")
            remove(path)
        with patch.object(files.os, "remove", interrupt), self.assertRaisesRegex(OSError, "interrupted"):
            run("delete", id=1)
        self.assertTrue((root / ".pending.json").exists())
        self.assertEqual(run("get", id=other["id"])["title"], "Keep me")
        self.assertFalse((root / ".pending.json").exists())
        self.assertFalse((root / "1").exists())
        self.assertFalse((root / ".history/0.json").exists())
        self.assertTrue((root / ".history/1.json").exists())
        self.assertGreater(run("revision")["revision"], old)
        self.assertTrue(run("screen", id=3)["deleted"])
        self.assertEqual(run("history", id=1)["count"], 0)
        self.assertEqual(run("watches")["count"], 0)
        self.assertEqual(run("inbox")["count"], 0)
        self.assertEqual({e["project"] for e in run("history")["items"]}, {other["id"]})
        for path in root.rglob("*.json"):
            for payload in ("Day 1", "Checked **both**", "discard"):
                self.assertNotIn(payload, read(path))
        later = run("remind", project=other["id"], delay=600, description="New")
        self.assertGreater(later["id"], reminder["id"])
        self.assertGreater(run("create", kind="project", title="Later")["version"], old)

    def test_a_repeated_comment_writes_nothing_and_a_deleted_one_stays_deleted(self):
        request = "0194-request-of-one-editor"

        def run(op, **args):
            return files.transaction(self.path, engine.is_write(op), lambda db:
                                     engine.new(db, "block:one", "Writer", "").run(dict(args, op=op)))

        def content():
            return {str(p): p.read_bytes() for p in Path(self.path).rglob("*") if p.is_file()}

        def post(text="Secret plan"):
            return run("create", kind="comment", parent=3, description=text, request_id=request)

        files.transaction(self.path, True, self.create)
        first = post()
        note = Path(self.path) / ("1/2/3/comments/%d.md" % first["id"])
        self.assertNotIn("request", note.read_text())
        before = content()
        self.assertEqual((post()["id"], post("Other text")["description"]), (first["id"], "Secret plan"))
        self.assertEqual(content(), before)
        # Another write keeps the request, and so does a copy of the file made by hand.
        run("update", id=3, title="Renamed")
        (note.parent / "900.md").write_bytes(note.read_bytes())
        self.assertEqual(post()["id"], first["id"])

        note.unlink()
        for text, same in (("Secret plan", True), ("Other", False)):
            self.assertEqual(post(text), {"id": first["id"], "kind": "comment", "parent": 3, "deleted": 1,
                                          "repeated": True, "same_text": same})
        self.assertFalse(note.exists())
        self.assertNotIn(first["id"], [row["id"] for row in run("list", kind="comment", parent=3)["items"]])
        # Its project goes, and the request with it.
        run("delete", id=1)
        self.assertNotIn(request, read(self.path + "/.board.json"))

    def test_a_write_that_the_main_computer_gets_twice_posts_one_comment(self):
        # The answer of the main computer is lost, and the person sends the request there again.
        files.transaction(self.path, True, self.create)
        request = {"op": "create", "kind": "comment", "parent": 3, "description": "Once", "repository": "/repo"}
        for fields, count in (({"request_id": "0194-request-of-one-editor"}, 1), ({}, 2)):
            answers = []

            def forward(found, ident, block, agent, sent, viewer, pane):
                sent.pop("repository")
                answers.append(files.transaction(self.path, True, lambda db: engine.new(
                    db, block + "@" + found["label"], agent, pane).run(sent)))
                if len(answers) == 1:
                    raise Failure("The board on laptop did not confirm the change.")
                return answers[-1], None

            with patch.object(transport, "master", lambda: {"dest": "hub", "label": "laptop", "via": "hosts"}), \
                    patch.object(transport, "is_master", lambda found: False), \
                    patch.object(transport, "forward_master", forward), \
                    patch.object(repository, "identity", lambda path: {"key": "repo"}):
                with self.assertRaises(Failure):
                    answer("local", "block:one", "Writer", dict(request, **fields), False, "")
                self.assertEqual(len(answers), 1)
                answer("local", "block:one", "Writer", dict(request, **fields), False, "")
            self.assertEqual(len({row["id"] for row in answers}), count)

    def test_delete_keeps_unmanaged_files(self):
        files.transaction(self.path, True, self.create)
        other = Path(self.path) / "1/2/3/comments/local.txt"
        other.write_text("keep")
        files.transaction(self.path, True, lambda db: engine.new(db, "block:one", "Writer", "").run(
            {"op": "delete", "id": 1}))
        self.assertEqual(other.read_text(), "keep")
        files.transaction(self.path, False, lambda db: self.assertFalse(db.events))

    def test_classify_board_paths(self):
        self.assertEqual(files.classify("1/2/3/task.json"), ("item", None))
        self.assertEqual(files.classify("1/2/3/comments/9.md"), ("comment", None))
        self.assertEqual(files.classify("1/2"), ("item_dir", 2))
        self.assertEqual(files.classify("1/lane.json"), ("unused_record", None))
        self.assertEqual(files.classify("01/project.json"), (None, None))
        self.assertEqual(files.classify(".history/3.json"), ("history", None))


if __name__ == "__main__":
    unittest.main()
