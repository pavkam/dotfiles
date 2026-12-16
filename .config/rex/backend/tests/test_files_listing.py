"""Files listings, metadata and small reads, as the Lua decoders expect them."""
import errno
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest import mock

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))


def files(*args, **kw):
    return subprocess.run([sys.executable, "-B", str(BACKEND), "files"] + list(args), capture_output=True, **kw)


def records(data):
    """Decode a framed listing like location.lua's decode_scan."""
    assert data.startswith(b"files\0"), data
    body, footer = data[6:].rsplit(b"end ", 1)
    count, size = footer.rstrip(b"\0").split()
    parts = body.split(b"\0")[:-1]
    rows = [(parts[i].decode(), parts[i + 1]) for i in range(0, len(parts), 2)]
    assert int(count) == len(rows) and int(size) == len(body), (count, size, len(body))
    return rows


class ListingTests(unittest.TestCase):
    def setUp(self):
        self.tmp = TemporaryDirectory()
        self.root = Path(self.tmp.name)
        (self.root / "Mixed Folder").mkdir()
        (self.root / "Mixed Folder" / "Report").touch()
        (self.root / ".hidden").mkdir()
        (self.root / ".hidden" / "Report").touch()
        (self.root / ".git").mkdir()
        (self.root / ".git" / "Report").touch()
        (self.root / "plain").write_bytes(b"abc")
        (self.root / "dir link").symlink_to("Mixed Folder")
        (self.root / "broken").symlink_to("absent")
        os.mkfifo(self.root / "pipe")

    def tearDown(self):
        self.tmp.cleanup()

    def test_list_rows(self):
        done = files("list", self.tmp.name)
        self.assertEqual(done.returncode, 0, done.stderr)
        rows = dict((name, meta.split()) for meta, name in records(done.stdout))
        self.assertEqual(len(rows), 7)
        self.assertEqual(rows[b"plain"][0][0], "-")
        self.assertEqual(rows[b"plain"][1], "3")
        self.assertEqual(rows[b"Mixed Folder"][0][0], "d")
        self.assertEqual(rows[b"dir link"][0][0], "l")
        self.assertEqual(rows[b"dir link"][5], "1", "A link to a directory opens as one")
        self.assertEqual(rows[b"broken"][5], "0")
        self.assertEqual(rows[b"pipe"][0][0], "p")

    def test_raw_filename(self):
        raw = b"raw-\xff-name"
        try:
            open(os.path.join(os.fsencode(self.tmp.name), raw), "w").close()
        except OSError as exc:
            if exc.errno == errno.EILSEQ:
                self.skipTest("Filesystem requires valid UTF-8 names")
            raise
        self.assertIn(raw, [name for _, name in records(files("list", self.tmp.name).stdout)])

    def test_list_failures_send_no_frame(self):
        missing = files("list", self.tmp.name + "/missing")
        not_dir = files("list", self.tmp.name + "/plain")
        self.assertEqual((missing.returncode, missing.stdout), (1, b""))
        self.assertEqual((not_dir.returncode, not_dir.stdout), (1, b""))
        self.assertNotEqual(missing.stderr, not_dir.stderr)

    def test_search_literal_case_insensitive_with_pruning(self):
        found = [name for _, name in records(files("search", self.tmp.name, "rEPoRt", "visible").stdout)]
        self.assertEqual(found, [b"Mixed Folder/Report"])
        found = sorted(name for _, name in records(files("search", self.tmp.name, "REPORT", "hidden").stdout))
        self.assertEqual(found, [b".hidden/Report", b"Mixed Folder/Report"])
        self.assertEqual(len(records(files("search", self.tmp.name, "xed foldeR/re", "visible").stdout)), 1)
        self.assertEqual(records(files("search", self.tmp.name, "[*?", "visible").stdout), [])
        everything = records(files("search", self.tmp.name, "", "visible").stdout)
        self.assertNotIn(b"dir link/Report", [name for _, name in everything], "Links are not followed")

    @unittest.skipIf(os.geteuid() == 0, "root reads every directory")
    def test_search_fails_on_an_unreadable_folder(self):
        blocked = self.root / "blocked"
        blocked.mkdir(mode=0)
        try:
            self.assertEqual(files("search", self.tmp.name, "", "hidden").returncode, 1)
        finally:
            blocked.chmod(0o700)

    def test_info_mtimes_peek(self):
        meta, target = files("info", str(self.root / "broken")).stdout.split(b"\0")
        self.assertEqual((meta.split()[0][:1], target), (b"l", b"absent"))
        self.assertTrue(files("info", str(self.root / "plain")).stdout.endswith(b" 0\0"))
        lines = files("mtimes", self.tmp.name, self.tmp.name + "/gone").stdout.split(b"\n")
        self.assertTrue(lines[0].isdigit())
        self.assertEqual(lines[1:], [b"-", b""])
        names = files("peek", self.tmp.name).stdout.split(b"\n")[:-1]
        self.assertEqual(names[:3], [b".git/", b".hidden/", b"Mixed Folder/"])
        self.assertIn(b"dir link", names, "ls -p marks only real directories")
        self.assertEqual(files("peek", self.tmp.name + "/missing").stdout, b"")

    def test_detailed_info(self):
        import grp
        import pwd
        from rexbackend.files import listing

        entry = self.root / "plain"
        entry.chmod(0o640)
        st = entry.lstat()
        raw = files("info", str(entry), "--details").stdout
        meta, target, mode, owner, group, accessed, changed, created = raw.split(b"\0")
        self.assertEqual(meta, listing.row(st, False))
        self.assertEqual((target, mode), (b"", b"0640"))
        self.assertEqual(owner, listing.account_name(pwd.getpwuid, st.st_uid))
        self.assertEqual(group, listing.account_name(grp.getgrgid, st.st_gid))
        self.assertEqual(int(accessed), st.st_atime_ns // 1000000000)
        self.assertEqual(int(changed), st.st_ctime_ns // 1000000000)
        self.assertEqual(int(created) if created else None, int(st.st_birthtime) if hasattr(st, "st_birthtime") else None)
        self.assertEqual(files("info", str(self.root / "broken"), "--details").stdout.split(b"\0")[1], b"absent")
        self.assertEqual(listing.account_name(mock.Mock(side_effect=KeyError), 123), b"")

    def test_recursive_count(self):
        empty = self.root / "empty"
        empty.mkdir()
        self.assertEqual(files("count", str(empty)).stdout, b"0 complete\n")
        (self.root / "file link").symlink_to("plain")
        (self.root / "Mixed Folder" / "loop").symlink_to("..")
        (self.root / "Mixed Folder" / "nested").mkdir()
        (self.root / "Mixed Folder" / "nested" / "more").touch()
        # Include dot directories, not links or the FIFO.
        self.assertEqual(files("count", self.tmp.name, timeout=10).stdout, b"5 complete\n")
        for name in ("dir link", "dir link/", "plain", "broken", "gone"):
            result = files("count", os.path.join(self.tmp.name, name))
            self.assertEqual((result.returncode, result.stdout), (1, b""))

    @unittest.skipIf(os.geteuid() == 0, "root reads every directory")
    def test_unreadable_count_is_never_reported_as_empty(self):
        parent = self.root / "parent"
        parent.mkdir()
        blocked = parent / "blocked"
        blocked.mkdir(mode=0)
        try:
            self.assertEqual(files("count", str(parent)).stdout, b"0 incomplete\n")
            self.assertEqual(files("count", self.tmp.name).stdout, b"4 incomplete\n")
            self.assertEqual(files("count", str(blocked)).returncode, 1)
        finally:
            blocked.chmod(0o700)

    def test_hexdump_and_cat(self):
        self.assertEqual(files("hexdump", str(self.root / "plain"), "2").stdout, b"6162")
        self.assertEqual(files("cat", str(self.root / "plain")).stdout, b"abc")
        self.assertEqual(files("cat", self.tmp.name).returncode, 1)

    def test_locate_and_anchor(self):
        env = dict(os.environ, HOME=self.tmp.name)
        real = os.path.realpath(self.tmp.name).encode()
        self.assertEqual(files("locate", "~/Mixed Folder", env=env).stdout, real + b"/Mixed Folder")
        self.assertEqual(files("locate", "/nowhere/at/all", env=env).stdout, real)
        self.assertEqual(files("locate", "", env=env).stdout, real)
        self.assertEqual(files("anchor", "home", env=env).stdout, self.tmp.name.encode())


if __name__ == "__main__":
    unittest.main()
