"""Run with python3 -B tests/notes.py from the Rex directory."""

import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "plugins/notes"))
from store import update


class NotesTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "notes.json"
        self.original = "First\r\nOriginal body"
        self.note = update(self.path, "add", self.original)

    def edit(self, text):
        data = {"id": self.note, "original": self.original, "text": text}
        return update(self.path, "edit", json.dumps(data))

    def test_edit_keeps_id_and_order(self):
        other = update(self.path, "add", "Newer")
        text = "Updated ✓\n\tIndented\n"
        self.assertEqual(self.edit(text), self.note)
        self.assertEqual(json.loads(self.path.read_text()), [
            {"id": other, "text": "Newer"}, {"id": self.note, "text": text},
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
