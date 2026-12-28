"""Run with python3 -B scripts/macos/test_storage_review.py."""
import contextlib
import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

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


class OutputTests(unittest.TestCase):
    def run_main(self, *argv, opened=(), **env):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), \
                mock.patch("sys.argv", ["storage_review"] + list(argv)), mock.patch.dict(os.environ, env), \
                mock.patch.object(review, "open_paths", lambda: None if opened is None else set()):
            try:
                review.main()
                status = 0
            except SystemExit as stop:
                status = stop.code
        return status, out.getvalue(), err.getvalue()

    def test_json_by_default_and_the_files_stay_markdown_and_csv(self):
        with tempfile.TemporaryDirectory() as raw:
            d = str(Path(raw).resolve())
            old = Path(d) / "old.txt"
            old.write_bytes(b"x" * 5000)
            os.utime(old, (1, 1))
            folder = Path(d) / "out"
            folder.mkdir()
            status, out, err = self.run_main("--check", str(old), "--report", str(folder))
            report = json.loads(out)
            self.assertEqual((status, err), (0, ""))
            entry = report["sections"][0]["entries"][0]
            self.assertEqual((entry["path"], entry["status"], report["cleanup_performed"]), (str(old), "Recent", False))
            written = Path(report["report_directory"])
            self.assertTrue(written.parent == folder and (written / "Inventory.csv").is_file())
            markdown = (written / "Review.md").read_text()
            self.assertTrue(markdown.startswith("# Storage review"))
            self.assertNotIn("\x1b", markdown)
            status, human, _ = self.run_main("--human", "--json", "--check", str(old))
            self.assertEqual((status, human.splitlines()[0]), (0, "# Storage review"))

    def test_a_report_that_cannot_be_written_is_an_error_not_a_traceback(self):
        with tempfile.TemporaryDirectory() as d:
            folder = str(Path(d).resolve())
            denied = PermissionError(13, "Permission denied")
            with mock.patch.object(review, "report", side_effect=denied):
                status, out, err = self.run_main("--check", folder, "--report", folder)
                self.assertEqual((status, err, json.loads(out)), (1, "", {"error": "could not write the report: Permission denied"}))
                status, out, err = self.run_main("--human", "--check", folder, "--report", folder)
                self.assertEqual((status, out, err.strip()), (1, "", "storage_review: error: could not write the report: Permission denied"))

    def test_incomplete_check_keeps_status_one_in_both_formats(self):
        for flag in ((), ("--human",)):
            with tempfile.TemporaryDirectory() as d:
                status, out, _ = self.run_main("--check", str(Path(d).resolve()), *flag, opened=None)
                self.assertEqual(status, 1)
                self.assertTrue(out)

    def test_usage_errors_are_json_or_text(self):
        status, out, err = self.run_main("--limit", "0")
        self.assertEqual((status, err, list(json.loads(out))), (2, "", ["error"]))
        status, out, err = self.run_main("--human", "--report", "/nonexistent-dir-for-test")
        self.assertEqual((status, out), (2, ""))
        self.assertIn("existing local directory", err)

    def test_colors_only_on_a_terminal(self):
        summary = "# Storage review\n- 1.00 MB · 2020-01-01 · Old cache or log · `~/x`\n"

        class Terminal(io.StringIO):
            def isatty(self):
                return True

        with contextlib.redirect_stdout(Terminal()) as out, mock.patch.dict(os.environ, {"TERM": "xterm"}):
            os.environ.pop("NO_COLOR", None)
            colored = review.styled(summary)
        self.assertIn("\x1b[", colored)
        self.assertEqual(review.styled(summary), summary)
        self.assertEqual(out.getvalue(), "")


if __name__ == "__main__":
    unittest.main()
