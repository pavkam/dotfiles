"""Run with python3 -B -m unittest discover -s backend/tests from .config/rex."""

import io
import json
import os
import subprocess
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from rexbackend.notes import default_path, folder_path, git_status, main, update

NEW = "0123456789abcdef0123456789abcdef"


class NotesTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "notes.json"
        self.original = "First\r\nOriginal body"
        with patch("rexbackend.notes.time.time", return_value=1700000000):
            self.note = update(self.path, "add", self.original)

    def test_home_uses_the_store_hosts_data_directory(self):
        with patch.dict(os.environ, HOME=str(self.path.parent), XDG_DATA_HOME=""):
            self.assertEqual(default_path(), self.path.parent / ".local/share/rex/notes.json")
        with patch.dict(os.environ, XDG_DATA_HOME=str(self.path.parent)):
            self.assertEqual(default_path(), self.path.parent / "rex/notes.json")

    def test_git_state_before_creation_and_after_tracking(self):
        base = self.path.parent
        nested = base / "sub folder"
        nested.mkdir()
        target = folder_path(nested)

        def git(*args):
            subprocess.run(["git", *args], cwd=base, check=True, capture_output=True)

        self.assertEqual(git_status(target), "outside")
        git("init", "-q")
        (base / ".gitignore").write_text("!.rex/\n!.rex/notes.json\n")
        self.assertEqual(git_status(target), "visible")
        (base / ".gitignore").write_text(".rex/notes.json\n")
        self.assertEqual(git_status(target), "visible")
        (nested / ".gitignore").write_text(".rex/notes.json\n")
        with patch("sys.stdout", new_callable=io.StringIO) as out:
            self.assertEqual(main(["folder:" + str(nested), "inspect"]), 0)
            self.assertEqual(json.loads(out.getvalue()), {"path": str(target), "git": "ignored", "text": "[]", "revision": ""})
        self.assertFalse(target.parent.exists())
        update(target, "add", "Local", folder=True)
        self.assertEqual(list(target.parent.iterdir()), [target])
        self.assertEqual(json.loads(target.read_text())[0]["text"], "Local")
        self.assertEqual(json.loads(self.path.read_text())[0]["text"], self.original)
        git("add", "-f", "sub folder/.rex/notes.json")
        self.assertEqual(git_status(target), "tracked")
        with patch("subprocess.run", side_effect=FileNotFoundError):
            self.assertEqual(git_status(target), "unknown")

    def test_missing_root_and_redirected_folder(self):
        for directory in ("/", "relative", self.path.parent / "gone"):
            with self.assertRaises(ValueError):
                folder_path(directory)
        (self.path.parent / ".rex").symlink_to(self.path.parent)
        with self.assertRaises(ValueError):
            folder_path(self.path.parent)

    def test_permission_error_has_a_short_actionable_message(self):
        with patch("rexbackend.notes.update", side_effect=PermissionError(13, "Permission denied", "/private")), \
                patch("sys.stdin", buffer=io.BytesIO(b"title")), patch("sys.stderr", new_callable=io.StringIO) as err:
            self.assertEqual(main(["folder:" + str(self.path.parent), "add"]), 1)
            self.assertEqual(err.getvalue(), "No permission to write notes here. Check folder permissions.\n")

    def edit(self, text, **more):
        data = {"id": self.note, "original": self.original, "text": text, **more}
        return update(self.path, "edit", json.dumps(data))

    def revision(self):
        with patch("sys.stdout", new_callable=io.StringIO) as out:
            self.assertEqual(main([str(self.path), "inspect"]), 0)
        return json.loads(out.getvalue())["revision"]

    def create(self, text, **more):
        return self.edit(text, **{"id": NEW, "original": None, "revision": self.revision(), **more})

    def delete(self, original, note=None):
        return update(self.path, "delete", json.dumps({"id": note or self.note, "original": original}))

    def texts(self):
        return [note["text"] for note in json.loads(self.path.read_text())]

    def test_edit_keeps_id_and_order(self):
        other = update(self.path, "add", "Newer")
        text = "Updated ✓\n\tIndented\n"
        with patch("rexbackend.notes.time.time", return_value=1700100000):
            self.assertEqual(self.edit(text), self.note)
        newest, edited = json.loads(self.path.read_text())
        self.assertEqual(newest["id"], other)
        self.assertEqual(newest["text"], "Newer")
        self.assertEqual(newest["created_at"], newest["updated_at"])
        self.assertEqual(edited, {
            "id": self.note, "text": text, "created_at": 1700000000, "updated_at": 1700100000,
        })

    def test_unchanged_edit_keeps_dates(self):
        original = self.path.read_bytes()
        self.edit(self.original)
        self.assertEqual(self.path.read_bytes(), original)

    def test_legacy_note_gets_only_real_update_time(self):
        legacy = {"id": self.note, "text": self.original}
        self.path.write_text(json.dumps([legacy]))
        with patch("rexbackend.notes.time.time", return_value=1700100000):
            self.edit("Edited")
        self.assertEqual(json.loads(self.path.read_text()), [
            {"id": self.note, "text": "Edited", "updated_at": 1700100000}
        ])

    def test_conflicting_edit(self):
        self.edit("New version")
        with self.assertRaisesRegex(ValueError, "changed elsewhere"):
            self.edit("Stale draft")
        self.assertEqual(json.loads(self.path.read_text())[0]["text"], "New version")

    def test_deleted_note_stays_deleted(self):
        self.delete(self.original)
        with self.assertRaisesRegex(ValueError, "deleted elsewhere"):
            self.edit("Late draft")
        self.assertEqual(json.loads(self.path.read_text()), [])

    def test_blank_edit_preserves_original(self):
        with self.assertRaisesRegex(ValueError, "empty"):
            self.edit("\t\n")
        self.assertEqual(json.loads(self.path.read_text())[0]["text"], self.original)

    def test_an_edit_can_be_repeated_after_a_lost_reply(self):
        self.edit("T1")
        stored = self.path.read_bytes()
        self.assertEqual(self.edit("T1"), self.note)
        self.assertEqual(self.path.read_bytes(), stored)

    def test_a_later_text_replaces_one_whose_reply_was_lost(self):
        self.edit("T1")
        with self.assertRaisesRegex(ValueError, "changed elsewhere"):
            self.edit("T2")
        self.edit("T2", sent=["T0", "T1"])
        self.assertEqual(self.texts(), ["T2"])
        with self.assertRaisesRegex(ValueError, "changed elsewhere"):
            self.edit("T1")  # arrives late
        self.assertEqual(self.texts(), ["T2"])

    def test_a_new_note_can_be_repeated_after_a_lost_reply(self):
        self.assertEqual(self.create("New"), NEW)
        stored = self.path.read_bytes()
        self.assertEqual(self.create("New"), NEW)
        self.assertEqual(self.path.read_bytes(), stored)
        newest = json.loads(stored)[0]
        self.assertEqual((newest["id"], newest["text"]), (NEW, "New"))
        self.assertEqual(newest["created_at"], newest["updated_at"])

    def test_a_new_note_goes_on_from_a_text_whose_reply_was_lost(self):
        self.create("T1")
        self.create("T2", sent=["T1"])
        with self.assertRaisesRegex(ValueError, "changed elsewhere"):
            self.create("T1")  # arrives late
        self.assertEqual(self.texts(), ["T2", self.original])

    def test_a_new_note_never_replaces_another(self):
        self.create("Theirs")
        with self.assertRaisesRegex(ValueError, "changed elsewhere"):
            self.create("Mine", sent=["Older"])
        self.assertEqual(self.texts(), ["Theirs", self.original])

    def test_a_late_create_does_not_bring_back_a_deleted_note(self):
        seen = self.revision()
        self.create("New")  # the repeat arrives first
        self.delete("New", NEW)
        with self.assertRaisesRegex(ValueError, "Save again"):
            self.create("New", revision=seen)
        self.assertEqual(self.texts(), [self.original])
        self.assertEqual(self.create("New"), NEW)

    def test_a_create_after_another_change_is_refused_and_a_known_note_is_not(self):
        seen = self.revision()
        self.edit("Another pane")
        with self.assertRaisesRegex(ValueError, "Save again"):
            self.create("New", revision=seen)
        self.create("New")
        update(self.path, "add", "Later")
        # The note is there, so an old revision does not matter.
        self.assertEqual(self.create("New", revision=seen), NEW)
        self.create("Newer", revision=seen, sent=["New"])
        self.assertEqual(self.texts(), ["Later", "Newer", "Another pane"])

    def test_only_a_stale_create_has_its_own_exit_code(self):
        seen = self.revision()
        self.edit("Another pane")
        for change, code in (({"id": NEW, "revision": seen}, 4), ({"id": NEW, "revision": None}, 1),
                             ({"id": self.note, "original": "Stale"}, 1)):
            data = json.dumps({"text": "New", **change}).encode()
            with self.subTest(change), patch("sys.stdin", buffer=io.BytesIO(data)), \
                    patch("sys.stdout", new_callable=io.StringIO) as out, patch("sys.stderr", new_callable=io.StringIO):
                self.assertEqual(main([str(self.path), "edit"]), code)
                self.assertEqual(out.getvalue(), "")
        self.assertEqual(self.texts(), ["Another pane"])

    def test_the_first_note_of_a_store(self):
        self.path.unlink()
        self.assertEqual(self.revision(), "")
        self.create("First")
        self.assertEqual(self.texts(), ["First"])
        self.assertNotEqual(self.revision(), "")

    def test_delete_removes_only_what_was_shown_and_can_be_repeated(self):
        self.create("Other")
        self.edit("New version")
        with self.assertRaisesRegex(ValueError, "changed elsewhere"):
            self.delete(self.original)
        self.assertEqual(self.texts(), ["Other", "New version"])
        self.assertEqual(self.delete("New version"), self.note)
        stored = self.path.read_bytes()
        self.assertEqual(self.delete("New version"), self.note)
        self.assertEqual(self.path.read_bytes(), stored)
        self.assertEqual(self.texts(), ["Other"])

    def test_incomplete_requests_change_nothing(self):
        stored = self.path.read_bytes()
        # An older viewer sends the bare ID, which can read as a number.
        for value in (self.note, "12345678901234567890123456789012", "null", "[]", json.dumps({"id": self.note}),
                      json.dumps({"id": self.note, "original": None}), json.dumps({"original": self.original})):
            with self.subTest(delete=value), self.assertRaisesRegex(ValueError, "Invalid note request"):
                update(self.path, "delete", value)
        for more in ({"id": 7}, {"original": 7}, {"sent": "T1"}, {"sent": [7]}, {"text": None}):
            with self.subTest(edit=more), self.assertRaisesRegex(ValueError, "Invalid note request"):
                self.edit(**{"text": "New", **more})
        for note_id in ("", "short", NEW.upper(), NEW + "0", NEW + "\n"):
            with self.subTest(new=note_id), self.assertRaisesRegex(ValueError, "Invalid ID"):
                self.create("New", id=note_id)
        with self.assertRaisesRegex(ValueError, "Invalid note request"):
            self.create("New", revision=None)
        self.assertEqual(self.path.read_bytes(), stored)

    def test_an_edit_from_an_older_editor_still_works(self):
        update(self.path, "edit", json.dumps({"id": self.note, "original": self.original, "text": "Edited"}))
        self.assertEqual(self.texts(), ["Edited"])


if __name__ == "__main__":
    unittest.main()
