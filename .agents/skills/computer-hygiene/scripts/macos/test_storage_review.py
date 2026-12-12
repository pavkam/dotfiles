"""Run with python3 -B scripts/macos/test_storage_review.py."""
import os
import tempfile
import unittest
from pathlib import Path

import storage_review as review


class StorageReviewTests(unittest.TestCase):
    def test_completion_files(self):
        old = review.Entry("", files=1)
        for name in (".zcompdump", ".zcompdump-host-5.9", ".zcompdump-host-5.9.1",
                     ".zcompdump-host-5.9.lock", ".zcompdump-host-5.9.zwc"):
            self.assertEqual(review.classify(old, name, False, 1, 10000), "Shell state", name)
        for name in (".zcompdump.host.1234", ".zcompdump-host-5.9.host.local.1234"):
            self.assertEqual(review.classify(old, name, False, 1, 10000), "Old zsh dump", name)

    def test_activity_overrides_age(self):
        path = "Library/Application Support/Example/Cache"
        old = review.Entry(path, files=1)
        self.assertEqual(review.classify(old, path, False, 1, 10000), "Old cache or log")
        for busy in (True, None):
            self.assertNotEqual(review.classify(old, path, busy, 1, 10000), "Old cache or log")
        old.changed = 9999
        self.assertEqual(review.classify(old, path, False, 1, 10000), "Recent")
        old.errors = 1
        self.assertEqual(review.classify(old, path, False, 1, 10000), "Incomplete")

    def test_old_prompt_fragments(self):
        old = review.Entry("", files=1)
        dump = ".cache/p10k-dump-user.zsh"
        for path in (dump + ".tmp.123", dump + ".tmp.123.zwc"):
            self.assertEqual(review.classify(old, path, False, 1, 10000), "Old zsh dump")
            self.assertEqual(review.classify(old, path, True, 1, 10000), "Open")
        for path in (dump, dump + ".zwc", dump + ".tmp.backup"):
            self.assertNotEqual(review.classify(old, path, False, 1, 10000), "Old zsh dump")

    def test_database_inventory_separates_state_from_caches(self):
        with tempfile.TemporaryDirectory() as d:
            home = Path(d)
            db = home / ".local/share/opencode/opencode.db"
            wal = db.with_name("opencode.db-wal")
            cursor = home / review.SUPPORT / "Cursor"
            state = cursor / "User/globalStorage/state.vscdb"
            cache = cursor / "CachedData"
            for p in (db, wal, state):
                p.parent.mkdir(parents=True, exist_ok=True)
                p.touch()
            cache.mkdir()
            self.assertCountEqual(review.inventory(home, []), [db, wal, state, cache])
            old = review.Entry("", files=1)
            for p in (db, state):
                rel = p.relative_to(home).as_posix()
                self.assertIn("unused pages", review.evidence_hint(rel, set()))
                self.assertNotEqual(review.classify(old, rel, False, 1, 10000), "Old cache or log")
            self.assertIn("sidecar", review.evidence_hint(wal.relative_to(home).as_posix(), set()))
            self.assertEqual(review.classify(old, cache.relative_to(home).as_posix(), False, 1, 10000),
                             "Old cache or log")

    def test_no_double_counting_or_following_links(self):
        with tempfile.TemporaryDirectory() as d:
            home = Path(d)
            app = home / review.SUPPORT / "Example"
            cache = app / "Cache"
            cache.mkdir(parents=True)
            data = cache / "file"
            data.write_bytes(os.urandom(16384))
            os.link(data, cache / "copy")
            profile = app / "IndexedDB"
            profile.mkdir()
            (home / ".config").symlink_to(app)
            (cache / "link").symlink_to(profile)
            roots = list(review.inventory(home, []))
            self.assertCountEqual(roots, [cache, profile, home / ".config"])
            item = review.measure(cache, "cache", set())
            self.assertEqual(item.size, data.stat().st_blocks * 512)
            self.assertEqual(item.links, 1)
            self.assertEqual(review.measure(home / ".config", "config", set()).kind, "Link")


if __name__ == "__main__":
    unittest.main()
