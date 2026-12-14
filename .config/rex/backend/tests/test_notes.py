"""Run with python3 -B -m unittest discover -s backend/tests from .config/rex."""

import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from rexbackend.notes import update


class NotesTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "notes.json"
        self.original = "First\r\nOriginal body"
        with patch("rexbackend.notes.time.time", return_value=1700000000):
            self.note = update(self.path, "add", self.original)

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
