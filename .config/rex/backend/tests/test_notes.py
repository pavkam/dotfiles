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
            self.assertEqual(json.loads(out.getvalue()), {"path": str(target), "git": "ignored", "text": "[]"})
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

    def edit(self, text):
        data = {"id": self.note, "original": self.original, "text": text}
        return update(self.path, "edit", json.dumps(data))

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
        update(self.path, "delete", self.note)
        with self.assertRaisesRegex(ValueError, "deleted elsewhere"):
            self.edit("Late draft")
        self.assertEqual(json.loads(self.path.read_text()), [])

    def test_blank_edit_preserves_original(self):
        with self.assertRaisesRegex(ValueError, "empty"):
            self.edit("\t\n")
        self.assertEqual(json.loads(self.path.read_text())[0]["text"], self.original)


if __name__ == "__main__":
    unittest.main()
