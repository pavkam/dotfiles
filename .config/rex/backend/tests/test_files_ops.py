"""File operation steps: publication, staging, fingerprints, chmod, removal."""
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest import mock

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))

from rexbackend.files import ops
from rexbackend.files.common import Failure


def files(*args, **kw):
    return subprocess.run([sys.executable, "-B", str(BACKEND), "files"] + list(args), capture_output=True, **kw)


class OpsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.b = os.fsencode(self.tmp.name)

    def tearDown(self):
        files("op", "unlock", self.tmp.name)
        self.tmp.cleanup()

    def test_publish_never_replaces(self):
        stage = self.root / "stage"
        stage.mkdir()
        (stage / "a").write_text("new")
        ops.publish(os.fsencode(stage / "a"), self.b)
        self.assertEqual((self.root / "a").read_text(), "new")
        (stage / "a").unlink()  # a hard link of the published file
        (stage / "a").write_text("other")
        with self.assertRaises((OSError, Failure)):
            ops.publish(os.fsencode(stage / "a"), self.b)
        self.assertEqual((self.root / "a").read_text(), "new")
        (stage / "d").mkdir()
        (stage / "d" / "x").touch()
        ops.publish(os.fsencode(stage / "d"), self.b)
        self.assertTrue((self.root / "d" / "x").exists())
        (stage / "d").mkdir()
        with self.assertRaises(OSError):
            ops.publish(os.fsencode(stage / "d"), self.b)
        with self.assertRaises(Failure):
            ops.publish(os.fsencode(stage / "missing"), self.b)

    def test_publish_without_hard_links(self):
        stage = self.root / "stage"
        stage.mkdir()
        (stage / "f").write_text("moved")
        with mock.patch("os.link", side_effect=OSError("no hard links")):
            ops.publish(os.fsencode(stage / "f"), self.b)
            self.assertFalse((stage / "f").exists())
            self.assertEqual((self.root / "f").read_text(), "moved")
            (stage / "f").write_text("rival loses")
            with self.assertRaisesRegex(Failure, "already exists"):
                ops.publish(os.fsencode(stage / "f"), self.b)
        self.assertEqual((self.root / "f").read_text(), "moved")

    def test_temp_names_and_refusal(self):
        name = files("op", "temp", self.tmp.name, "x", "new").stdout
        self.assertRegex(name.decode(), r"^\.rex-files\.[A-Za-z0-9]{10}\n$")
        self.assertEqual(os.stat(self.root / name.decode().strip()).st_mode & 0o777, 0o700)
        (self.root / "x").touch()
        refused = files("op", "temp", self.tmp.name, "x", "new")
        self.assertEqual((refused.returncode, refused.stderr.strip()), (1, b"Destination already exists"))
        self.assertEqual(files("op", "temp", self.tmp.name, "x", "hold").returncode, 0)

    def tree(self, top):
        (top / "sub").mkdir(parents=True)
        (top / "sub" / "data").write_bytes(b"\0\xff")
        (top / "link").symlink_to("missing\n")
        (top / "sub" / "data").chmod(0o640)

    def test_fingerprint_ignores_the_root_name_only(self):
        self.tree(self.root / "one")
        self.tree(self.root / "two")
        first = files("op", "fingerprint", self.tmp.name, "one").stdout
        self.assertRegex(first.decode(), r"^[0-9a-f]{64}\n$")
        self.assertEqual(first, files("op", "fingerprint", self.tmp.name, "two").stdout)
        (self.root / "two" / "sub" / "data").chmod(0o600)
        self.assertNotEqual(first, files("op", "fingerprint", self.tmp.name, "two").stdout)

    def test_copy_local_and_pipe(self):
        self.tree(self.root / "src")
        (self.root / "in").mkdir()
        done = files("op", "copy-local", self.tmp.name, "src", str(self.root / "in"))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(os.readlink(self.root / "in" / "src" / "link"), "missing\n")
        failed = files("op", "pipe", "3", "sh", "-c", "echo broken >&2; exit 9", "cat")
        self.assertEqual((failed.returncode, failed.stderr.strip()), (1, b"broken"))
        self.assertEqual(files("op", "pipe", "1", "true", "cat").returncode, 0)

    def test_check_types_and_inspect(self):
        self.tree(self.root / "src")
        self.assertEqual(files("op", "check-types", str(self.root / "src")).returncode, 0)
        os.mkfifo(self.root / "src" / "fifo")
        self.assertIn(b"special file", files("op", "check-types", str(self.root / "src")).stderr)
        reply = files("op", "inspect", str(self.root / "src"), "marker", self.tmp.name, "")
        st = os.lstat(self.root / "src")
        self.assertEqual(reply.stdout, b"%d:%d\n" % (st.st_dev, st.st_ino))
        (self.root / "src" / "sub" / "marker").mkdir()
        self.assertIn(b"destination directory",
                      files("op", "inspect", str(self.root / "src"), "marker", self.tmp.name, "").stderr)
        self.assertIn(b"root", files("op", "inspect", "/", "marker", "/", "").stderr)

    def test_mount_points_are_refused(self):
        guarded = self.root / "guard\t me"
        guarded.mkdir()
        (guarded / "keep").touch()
        physical = os.path.realpath(guarded).replace("\t", "\\011").replace(" ", "\\040")
        table = self.root / "mountinfo"
        table.write_text("12 1 0:1 / %s/keep rw - tmpfs tmpfs rw\n" % physical)
        refused = files("op", "--mountinfo=%s" % table, "remove", str(guarded), self.tmp.name)
        self.assertIn(b"mount point", refused.stderr)
        self.assertTrue((guarded / "keep").exists())
        table.write_text("")
        self.assertEqual(files("op", "--mountinfo=%s" % table, "remove", str(guarded), self.tmp.name).returncode, 0)
        self.assertFalse(guarded.exists())

    def test_chmod_sets_exact_bits_and_never_follows_links(self):
        target = self.root / "f"
        target.write_text("x")
        folder = self.root / "locked"
        folder.mkdir()
        for path, mode in ((target, "000"), (target, "0640"), (folder, "000"), (folder, "1750"), (folder, "700")):
            done = files("op", "chmod", str(path), mode, self.tmp.name)
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual(os.lstat(path).st_mode & 0o7777, int(mode, 8))
        (self.root / "link").symlink_to("f")
        self.assertIn(b"symbolic link", files("op", "chmod", str(self.root / "link"), "777", self.tmp.name).stderr)
        self.assertEqual(os.lstat(target).st_mode & 0o777, 0o640)
        self.assertEqual(files("op", "chmod", str(target), "788", self.tmp.name).returncode, 1)

    def test_snapshot_replace_and_same_volume_move(self):
        (self.root / "dst").write_text("old")
        before = files("op", "snapshot", str(self.root / "dst")).stdout.strip()
        (self.root / "payload").write_text("new")
        os.mkdir(self.root / "stage")
        os.rename(self.root / "payload", self.root / "stage" / "dst")
        done = files("op", "replace-commit", before, str(self.root / "stage" / "dst"), self.tmp.name, "dst")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((self.root / "dst").read_text(), "new")
        (self.root / "stage" / "dst").write_text("late")
        self.assertIn(b"changed", files("op", "replace-commit", before, str(self.root / "stage" / "dst"),
                                         self.tmp.name, "dst").stderr)
        (self.root / "taken").write_text("keep")
        (self.root / "s2").mkdir()
        reply = files("op", "rename-publish", str(self.root / "dst"), self.tmp.name, str(self.root / "s2"),
                      "dst", "taken", self.tmp.name)
        self.assertEqual(reply.stdout, b"restored\n")
        self.assertEqual(((self.root / "dst").read_text(), (self.root / "taken").read_text()), ("new", "keep"))

    def test_touch_symlink_remove(self):
        (self.root / "s").mkdir()
        self.assertEqual(files("op", "touch", str(self.root / "s" / "t"), self.tmp.name).returncode, 0)
        self.assertEqual((self.root / "t").read_bytes(), b"")
        self.assertEqual(files("op", "symlink", "t", str(self.root / "s" / "l"), self.tmp.name).returncode, 0)
        self.assertEqual(os.readlink(self.root / "l"), "t")
        self.tree(self.root / "gone")
        (self.root / "gone" / "sub").chmod(0o500)
        files("op", "unlock", str(self.root / "gone"))
        self.assertEqual(files("op", "remove", str(self.root / "gone"), self.tmp.name).returncode, 0)
        self.assertFalse(os.path.lexists(self.root / "gone"))


if __name__ == "__main__":
    unittest.main()
