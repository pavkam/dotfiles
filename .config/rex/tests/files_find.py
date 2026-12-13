"""Exercise the path search used by local and bundled Files viewers."""
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "plugins/files"))
from find import page


class FindTests(unittest.TestCase):
    def test_recursive_literal_paths_and_continuation(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / ".hidden" / "A [folder]"
            folder.mkdir(parents=True)
            for i in range(105):
                (folder / f"{i:03}").touch()
            (root / ".git").mkdir()
            (root / ".git" / "A [folder]").touch()
            (folder / "cycle").symlink_to(root, target_is_directory=True)
            first = page(tmp, "a [FOLDER]", 0)
            second = page(tmp, "a [FOLDER]", first["next_cursor"])
            rows = first["items"] + second["items"]
            self.assertNotIn("next_cursor", second)
            self.assertEqual(len(rows), 107)
            self.assertEqual(len({row["path"] for row in rows}), 107)
            self.assertEqual(rows[0]["label"], ".hidden/A [folder]")
            self.assertFalse(rows[0]["file"])
            self.assertTrue(rows[-1]["file"])
            link = next(row for row in rows if row["name"] == "cycle")
            self.assertTrue(link["symlink"])
            self.assertFalse(link["file"])
            self.assertFalse(rows[-1]["symlink"])
            self.assertEqual(page(tmp, "nothing here", 0), {"items": []})
            (root / "visible").touch()
            (root / ".secret").touch()
            visible = page(tmp, "", 0, show_hidden=False)
            self.assertEqual([r["label"] for r in visible["items"]], ["visible"])
            self.assertNotIn("next_cursor", visible)


if __name__ == "__main__":
    unittest.main()
