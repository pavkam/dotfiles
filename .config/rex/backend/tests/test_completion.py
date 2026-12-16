"""Standalone completion used by shared Rex form fields."""
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from rexbackend._completion import aliases, paths


class CompletionTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def test_config(self):
        (self.root / "config").write_text(
            'Host example one # comment\nHost !skip *.wildcard *\nHost "unfinished\n'
            'Include conf.d/*\nMatch host test\n  HostName hidden\n'
        )
        (self.root / "conf.d").mkdir()
        (self.root / "conf.d" / "other").write_text('host=two\nInclude config\n')
        self.assertEqual(list(aliases(self.root)), ["example", "one", "two"])

    def test_directory_picker(self):
        (self.root / "entries").mkdir()
        (self.root / "entries/.hidden").mkdir()
        (self.root / "entries/alpha").touch()
        (self.root / "entries/album").mkdir()
        self.assertEqual(paths(self.root, "./entries/AL", True),
                         [{"value": "./entries/album/", "label": "album/"}])
        self.assertEqual([r["value"] for r in paths(self.root, "entries/", False)],
                         ["entries/album/", "entries/alpha"])
        self.assertEqual(paths(self.root, "entries/.h", False)[0]["value"], "entries/.hidden/")

    def test_home_and_uris(self):
        (self.root / "a b#%").mkdir()
        (self.root / "a b#%/café").touch()
        with patch.dict(os.environ, HOME=str(self.root)):
            self.assertEqual(paths("/", "~/a", True)[0]["value"], "~/a b#%/")
            stem = "ssh://host/~/a%20b%23%25/"
            self.assertEqual(paths("/", stem + "ca", False),
                             [{"value": stem + "caf%C3%A9", "label": "café"}])
        self.assertEqual(paths("/", self.root.as_uri() + "/a", True)[0]["value"],
                         self.root.as_uri() + "/a%20b%23%25/")

    def test_bounded_results(self):
        for i in range(100):
            (self.root / f"entry{i:02d}").touch()
        rows = paths(self.root, "entry", False)
        self.assertEqual(len(rows), 80)
        self.assertEqual(rows[-1]["value"], "entry79")
