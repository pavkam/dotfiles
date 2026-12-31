"""File operation steps: publication, staging, fingerprints, chmod, removal."""
import errno
import importlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest import mock

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))

ops = importlib.import_module("rexbackend.files.ops")
Failure = importlib.import_module("rexbackend.files.common").Failure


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

    def test_pipe_says_plainly_why_it_broke_off(self):
        ssh = ["ssh", "-oBatchMode=yes", "--", "me@box", "tar"]
        here = ["python3", "backend"]
        echo = "tar: This does not look like a tar archive\ntar: Exiting with failure status due to previous errors\n"
        eof = "tar: Unexpected EOF in archive\ntar: Error is not recoverable: exiting now\n"
        lost = "The connection to me@box was lost"
        # The words of tar on macOS 27, found by cutting a real stream at many places.
        delayed = "tar: Error exit delayed from previous errors.\n"
        cut = ": Truncated tar archive: Unknown error: -1\n"
        short = ": Truncated input file (needed 509 bytes, only 357 available): Unknown error: -1\n"
        full = "tar: ./a b/c: Cannot write: No space left on device"
        denied = "tar: ./secret: Cannot open: Permission denied"
        cases = {
            "cut": ([(ssh, 255, ""), (here, 2, echo)], lost),
            "cut in a file": ([(ssh, 255, ""), (here, 2, eof)], lost),
            "cut with ssh's words": ([(ssh, 255, "client_loop: send disconnect: Broken pipe\r\n"), (here, 2, eof)], lost),
            "closed": ([(ssh, 255, "Connection to box closed by remote host.\r\n"), (here, 2, eof)], lost),
            "cut while sending": ([(here, 2, "tar: -: Cannot write: Broken pipe\n" + eof), (ssh, 255, "")], lost),
            "macOS": ([(ssh, 255, ""), (here, 1, "tar: Error opening archive: Unrecognized archive format\n")], lost),
            "macOS, before the first name": ([(ssh, 255, ""), (here, 1, "tar: (null)\n" + delayed)], lost),
            "macOS, in the first header": ([(ssh, 255, ""), (here, 1, "tar: Damaged tar archive\n" + delayed)], lost),
            "macOS, in a file": ([(ssh, 255, ""), (here, 1, "./src/big" + cut + delayed)], lost),
            "macOS, in a small file": ([(ssh, 255, ""), (here, 1, "./src/small" + short + delayed)], lost),
            "macOS, only that line": ([(ssh, 255, ""), (here, 1, "./src/big" + cut)], lost),
            "macOS, a name with these words": ([(ssh, 255, ""), (here, 1, "./a: Truncated tar archive: b c" + cut)], lost),
            "macOS, far end": ([(here, 1, "tar: Write error\n"), (ssh, 255, "./src/big" + cut + delayed)], lost),
            "macOS, no space before a cut": ([(ssh, 255, ""), (here, 1, "./x: Write failed: No space left on device\n"
                                               + "./x" + cut + delayed)],
                                             "./x: Write failed: No space left on device; the connection to me@box was lost"),
            "macOS, no permission for a name with these words": (
                [(ssh, 255, ""), (here, 1, "./a: Truncated tar archive: Can't create 'a': Permission denied\n" + delayed)],
                "./a: Truncated tar archive: Can't create 'a': Permission denied; the connection to me@box was lost"),
            "macOS, a damaged archive": ([(ssh, 0, ""), (here, 1, "./src/big" + cut + delayed)],
                                         "./src/big: Truncated tar archive: Unknown error: -1"),
            "macOS, a damaged header": ([(ssh, 0, ""), (here, 1, "tar: Damaged tar archive\n" + delayed)],
                                        "tar: Damaged tar archive"),
            "hung": ([(ssh, 255, "Timeout, server box not responding.\r\n"), (here, 2, echo)], lost),
            "a warning is no reason": ([(ssh, 255, "Warning: Permanently added 'box' to the list.\n"), (here, 2, echo)], lost),
            "refused": ([(ssh, 255, "ssh: connect to host box port 22: Connection refused\r\n"), (here, 2, echo)],
                        "The connection to me@box failed: connect to host box port 22: Connection refused"),
            "no key": ([(ssh, 255, "me@box: Permission denied (publickey).\r\n"), (here, 2, echo)],
                       "The connection to me@box failed: me@box: Permission denied (publickey)."),
            "unknown words": ([(ssh, 255, "Bad packet length 7.\n"), (here, 2, echo)], lost + " (Bad packet length 7.)"),
            "no space here": ([(ssh, 2, "tar: -: Cannot write: Broken pipe\n"), (here, 2, full + "\n" + echo)], full),
            "no space there": ([(here, 2, "tar: -: Wrote only 4096 of 10240 bytes\n"), (ssh, 2, full + "\n" + echo)], full),
            "no space, and ssh ended": ([(ssh, 255, ""), (here, 2, full + "\n" + echo)],
                                        full + "; the connection to me@box was lost"),
            "far error, then a cut": ([(ssh, 255, denied + "\n"), (here, 2, eof)],
                                      denied + "; the connection to me@box was lost"),
            "no permission": ([(ssh, 2, denied + "\ntar: Exiting with failure status due to previous errors\n"),
                               (here, 0, "")], denied),
            "two files": ([(here, 2, denied + "\n" + full + "\n"), (here, 0, "")], denied + "; " + full),
            "a name like an echo": ([(here, 2, "tar: ./Write error: Cannot open: Permission denied\n"), (here, 0, "")],
                                    "tar: ./Write error: Cannot open: Permission denied"),
            "only echoes": ([(here, 0, ""), (here, 2, echo)],
                            "tar: This does not look like a tar archive; "
                            "tar: Exiting with failure status due to previous errors"),
            "silent": ([(here, 3, ""), (here, 0, "")], "python3 failed (exit 3)"),
        }
        for name, (ends, reason) in cases.items():
            with self.subTest(name):
                self.assertEqual(ops.pipe_reason(ends), reason)

    def test_pipe_reports_a_lost_ssh(self):
        fake = self.root / "ssh"
        fake.write_text("#!/bin/sh\nexit 255\n")
        fake.chmod(0o755)
        (self.root / "in").mkdir()
        unpack = [sys.executable, "-B", str(BACKEND), "files", "op", "tar-unpack", str(self.root / "in")]
        done = files("op", "pipe", "3", str(fake), "--", "box", *unpack)
        self.assertEqual((done.returncode, done.stderr), (1, b"The connection to box was lost\n"))
        # The stream breaks off in the middle of a file.
        (self.root / "big").write_bytes(b"x" * 200000)
        fake.write_text("#!/bin/sh\ntar -cf - -C '%s' ./big | head -c 90000\nexit 255\n" % self.tmp.name)
        done = files("op", "pipe", "3", str(fake), "--", "box", *unpack)
        self.assertEqual((done.returncode, done.stderr), (1, b"The connection to box was lost\n"))
        name = os.fsdecode(b"odd\xff")
        done = files("op", "pipe", "3", "sh", "-c", "printf 'tar: odd\\377: gone\\n' >&2; exit 2", "cat")
        self.assertEqual(os.fsdecode(done.stderr), "tar: %s: gone\n" % name)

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

    def token(self, path):
        reply = files("op", "identify", str(path)).stdout.split(b"\0")
        self.assertEqual((reply[0], reply[3]), (b"identities", b"end 1"))
        return reply[1].decode()

    def delete(self, path, token, stage=".rex-files.abcdefghij"):
        return files("op", "delete", str(path), str(path.parent), token, stage)

    def names(self):
        return sorted(os.listdir(self.root))

    def test_identify_names_state_missing_and_error(self):
        (self.root / "f").write_text("abc")
        (self.root / "link").symlink_to("f")
        (self.root / "bad\n\u00e9").mkdir()
        paths = [str(self.root / name) for name in ("f", "link", "none", "f/below", "bad\n\u00e9")]
        parts = files("op", "identify", *paths).stdout.split(b"\0")
        self.assertEqual((parts[0], parts[-2], parts[-1]), (b"identities", b"end 5", b""))
        found = dict(zip(paths, zip(parts[1:-2:2], parts[2:-2:2])))
        st = os.lstat(paths[0])
        self.assertEqual(found[paths[0]][0].decode(), ":".join(map(str, (
            st.st_dev, st.st_ino, 0o100000, 0o777 & st.st_mode, 3, st.st_mtime_ns, st.st_ctime_ns))))
        self.assertTrue(found[paths[0]][1].startswith(b"-rw"))
        self.assertTrue(found[paths[1]][1].startswith(b"l"))
        self.assertEqual(found[paths[2]], (b"missing", b""))
        self.assertEqual(found[paths[3]][0], b"error")
        self.assertTrue(found[paths[4]][1].startswith(b"d"))

    def test_delete_takes_only_the_confirmed_item(self):
        (self.root / "f").write_text("one")
        (self.root / "keep").write_text("kept")
        (self.root / "link").symlink_to("keep")
        self.tree(self.root / "dir")
        for name in ("f", "link", "dir"):
            done = self.delete(self.root / name, self.token(self.root / name))
            self.assertEqual((done.returncode, done.stderr), (0, b""), name)
        self.assertEqual(self.names(), ["keep"])

    def test_delete_refuses_what_changed(self):
        path = self.root / "f"
        path.write_text("one")
        old = self.token(path)
        path.write_text("other")
        self.assertIn(b"Changed since the question", self.delete(path, old).stderr)
        path.unlink()
        path.write_text("new")  # often on the same inode
        self.assertIn(b"Changed", self.delete(path, old).stderr)
        self.assertEqual(path.read_text(), "new")
        folder = self.root / "d"
        folder.mkdir()
        old = self.token(folder)
        (folder / "late").touch()
        self.assertIn(b"Changed", self.delete(folder, old).stderr)
        self.assertEqual(self.names(), ["d", "f"])
        self.assertTrue((folder / "late").exists())
        now = self.token(path)
        for wrong in ("", "1:2:3", "-:" * 6 + "-", ":".join(now.split(":")[:2])):
            self.assertIn(b"Invalid identity", self.delete(path, wrong).stderr, wrong)
            commit = files("op", "replace-commit", wrong, str(self.root / "x"), self.tmp.name, "f")
            self.assertIn(b"Invalid identity", commit.stderr, wrong)
        self.assertTrue(path.exists())

    def test_hard_links_of_one_selection(self):
        (self.root / "a").write_text("x")
        os.link(self.root / "a", self.root / "b")
        first, second = self.token(self.root / "a"), self.token(self.root / "b")
        self.assertEqual(self.delete(self.root / "a", first).returncode, 0)
        self.assertIn(b"Changed", self.delete(self.root / "b", second).stderr)
        again = second.rsplit(":", 1)[0] + ":-"
        self.assertEqual(self.delete(self.root / "b", again).returncode, 0)
        self.assertEqual(self.names(), [])

    def test_swapped_after_the_check(self):
        path, stage = self.root / "f", b".rex-files.abcdefghij"
        path.write_text("confirmed")
        expected, rename = ops.token(os.lstat(path)), os.rename

        def swap(*args, **kw):
            if not (self.root / "saved").exists():
                rename(path, self.root / "saved")
                path.write_text("rival")
            return rename(*args, **kw)
        with mock.patch("os.rename", side_effect=swap), self.assertRaisesRegex(Failure, "Changed"):
            ops.delete(os.fsencode(path), self.b, expected, stage)
        self.assertEqual((path.read_text(), self.names()), ("rival", ["f", "saved"]))

        # Somebody takes the name while the rival is aside: nothing is overwritten.
        path.unlink()
        (self.root / "saved").rename(path)
        expected = ops.token(os.lstat(path))

        def twice(*args, **kw):
            rename(path, self.root / "saved")
            path.write_text("rival")
            rename(*args, **kw)
            path.write_text("newest")
        with mock.patch("os.rename", side_effect=twice), \
                self.assertRaisesRegex(Failure, "Check for it at .*abcdefghij/f"):
            ops.delete(os.fsencode(path), self.b, expected, stage)
        self.assertEqual(path.read_text(), "newest")
        self.assertEqual((self.root / os.fsdecode(stage) / "f").read_text(), "rival")

    def test_folder_swapped_after_the_check(self):
        folder = self.root / "d"
        self.tree(folder)
        expected, clear = ops.token(os.lstat(folder)), ops.clear

        def swap(top):
            folder.rename(self.root / "moved")
            folder.mkdir()
            (folder / "rival").touch()
            return clear(top)
        with mock.patch.object(ops, "clear", side_effect=swap), \
                self.assertRaisesRegex(Failure, "Another item.*already deleted"):
            ops.delete(os.fsencode(folder), self.b, expected, b"")
        self.assertTrue((folder / "rival").exists())

    def test_folder_contents_stay_inside_the_handle(self):
        outside = self.root / "outside"
        outside.mkdir()
        (outside / "keep").touch()
        folder = self.root / "d"
        folder.mkdir()
        (folder / "link").symlink_to(outside)
        deep = folder
        for _ in range(300):  # deeper than any limit on open files needs
            deep = deep / "n"
            deep.mkdir()
            (deep / "f").touch()
        self.assertEqual(self.delete(folder, self.token(folder)).stderr, b"")
        self.assertEqual((self.names(), os.listdir(outside)), (["outside"], ["keep"]))

    def test_a_folder_that_cannot_be_emptied(self):
        folder = self.root / "d"
        (folder / "locked").mkdir(parents=True)
        (folder / "locked" / "f").touch()
        (folder / "locked").chmod(0o500)
        empty = self.root / "empty"
        empty.mkdir()
        empty.chmod(0o500)
        self.assertEqual(self.delete(empty, self.token(empty)).returncode, 0)
        if os.geteuid():
            self.assertIn(b"locked", self.delete(folder, self.token(folder)).stderr)
            self.assertTrue((folder / "locked" / "f").exists())

    def test_no_space_for_the_private_folder(self):
        path = self.root / "f"
        path.touch()
        full = OSError(errno.ENOSPC, "No space left on device")
        with mock.patch("os.mkdir", side_effect=full), self.assertRaisesRegex(Failure, "free space"):
            ops.delete(os.fsencode(path), self.b, ops.token(os.lstat(path)), b".rex-files.abcdefghij")
        self.assertTrue(path.exists())
        self.assertIn(b"Invalid", self.delete(path, self.token(path), "../elsewhere").stderr)

    def test_without_hard_links_nothing_is_put_back_over_a_name(self):
        path, rename, stage = self.root / "f", os.rename, self.root / ".rex-files.abcdefghij"
        path.write_text("confirmed")
        expected = ops.token(os.lstat(path))

        def swap(*args, **kw):
            path.write_text("rival!")
            return rename(*args, **kw)
        with mock.patch("os.rename", side_effect=swap) as renamed, \
                mock.patch("os.link", side_effect=OSError(errno.EPERM, "no hard links")), \
                self.assertRaisesRegex(Failure, "Changed.*Check for it at .*abcdefghij/f"):
            ops.delete(os.fsencode(path), self.b, expected, os.fsencode(stage.name))
        self.assertEqual(renamed.call_count, 1)
        self.assertEqual((stage / "f").read_text(), "rival!")
        self.assertFalse(path.exists())

    def test_a_moved_parent_never_leads_elsewhere(self):
        """The folder around the item moves, and another one takes its place."""
        stage, rename = b".rex-files.abcdefghij", os.rename
        for case in ("deleted", "restored", "taken"):
            with TemporaryDirectory(dir=self.tmp.name) as top:
                top = Path(top)
                (top / "p").mkdir()
                path, there = top / "p" / "f", top / "moved" / "f"
                path.write_text("confirmed")
                expected = ops.token(os.lstat(path))

                def move(*args, **kw):
                    if case != "deleted":
                        path.unlink()
                        path.write_text("rival")
                    rename(*args, **kw)
                    rename(top / "p", top / "moved")
                    if case == "taken":
                        there.write_text("newest")
                    (top / "p" / os.fsdecode(stage)).mkdir(parents=True)
                    path.write_text("other")
                    (path.parent / os.fsdecode(stage) / "f").write_text("other")
                with mock.patch("os.rename", side_effect=move):
                    if case == "deleted":
                        ops.delete(os.fsencode(path), os.fsencode(path.parent), expected, stage)
                    else:
                        with self.assertRaises(Failure) as failed:
                            ops.delete(os.fsencode(path), os.fsencode(path.parent), expected, stage)
                        self.assertIn("Changed", str(failed.exception))
                self.assertEqual(path.read_text(), "other", case)
                self.assertEqual((path.parent / os.fsdecode(stage) / "f").read_text(), "other", case)
                held = there.parent / os.fsdecode(stage) / "f"
                self.assertEqual(there.exists(), case != "deleted")
                self.assertEqual(held.exists(), case == "taken")
                if case == "taken":
                    self.assertEqual((there.read_text(), held.read_text()), ("newest", "rival"))
                    self.assertIn(os.path.realpath(held), str(failed.exception))
                elif case == "restored":
                    self.assertEqual(there.read_text(), "rival")

    def test_a_folder_swapped_inside_is_left_alone(self):
        folder = self.root / "d"
        (folder / "sub").mkdir(parents=True)
        (folder / "sub" / "f").touch()
        expected, opening = ops.token(os.lstat(folder)), os.open

        def swap(name, flags, **kw):
            if name == b"sub":
                (folder / "sub").rename(self.root / "saved")
                (folder / "sub").mkdir()
                (folder / "sub" / "rival").write_text("")
            return opening(name, flags, **kw)
        with mock.patch("os.open", side_effect=swap), self.assertRaisesRegex(Failure, "sub: Another item"):
            ops.delete(os.fsencode(folder), self.b, expected, b"")
        self.assertTrue((folder / "sub" / "rival").exists())
        self.assertTrue((self.root / "saved" / "f").exists())

    def test_a_failed_deletion_says_what_is_gone(self):
        folder = self.root / "d"
        self.tree(folder)
        expected, unlink = ops.token(os.lstat(folder)), os.unlink

        def second(name, **kw):
            if name == b"link":
                raise PermissionError(errno.EPERM, "Operation not permitted")
            return unlink(name, **kw)
        with mock.patch("os.unlink", side_effect=second), self.assertRaises(Failure) as failed:
            ops.delete(os.fsencode(folder), self.b, expected, b"")
        self.assertTrue(str(failed.exception).startswith("link: Operation not permitted"))
        self.assertEqual("already deleted" in str(failed.exception), not (folder / "sub").exists())
        self.assertTrue((folder / "link").is_symlink())

    def test_delete_keeps_the_mount_check(self):
        path = self.root / "f"
        path.touch()
        table = self.root / "mountinfo"
        table.write_text("12 1 0:1 / %s rw - tmpfs tmpfs rw\n" % os.path.realpath(path))
        done = files("op", "--mountinfo=%s" % table, "delete", str(path), self.tmp.name, self.token(path),
                     ".rex-files.abcdefghij")
        self.assertIn(b"mount point", done.stderr)
        self.assertTrue(path.exists())

    def test_temp_with_a_chosen_name(self):
        name = ".rex-files.abcdefghij"
        self.assertEqual(files("op", "temp", self.tmp.name, "x", "new", name).stdout.decode(), name + "\n")
        self.assertEqual(files("op", "temp", self.tmp.name, "x", "new", name).returncode, 1)
        self.assertEqual(files("op", "temp", self.tmp.name, "x", "new", "x").returncode, 1)

    def test_other_writes_refuse_a_changed_item(self):
        path, stage = self.root / "f", self.root / "s"
        path.write_text("one")
        path.chmod(0o644)
        stage.mkdir()
        old = self.token(path)
        path.write_text("two!")
        move = ("op", "rename-publish", str(path), self.tmp.name, str(stage), "f", "g", self.tmp.name)
        for args in (("op", "chmod", str(path), "600", self.tmp.name, old), move + (old,),
                     ("op", "inspect", str(path), "marker", self.tmp.name, "", old),
                     ("op", "replace-commit", old, str(stage / "f"), self.tmp.name, "f"),
                     ("op", "detach", str(path), str(stage / "f"), old, self.tmp.name)):
            self.assertIn(b"hanged", files(*args).stderr, args[1])
            for name in ("out", "back"):
                shutil.rmtree(stage / name, ignore_errors=True)
            if args[-1] == old:
                for wrong in ("", ":".join(old.split(":")[:2]), "missing"):
                    self.assertIn(b"Invalid identity", files(*args[:-1], wrong).stderr, args[1])
                    for name in ("out", "back"):
                        shutil.rmtree(stage / name, ignore_errors=True)
            for name in ("out", "back"):
                shutil.rmtree(stage / name, ignore_errors=True)
        self.assertEqual((path.read_text(), path.stat().st_mode & 0o777), ("two!", 0o644))
        os.link(path, self.root / "g2")
        first, second = self.token(path), self.token(self.root / "g2")
        self.assertEqual(files("op", "chmod", str(path), "600", self.tmp.name, first).returncode, 0)
        fields = second.split(":")
        fields[3] = fields[6] = "-"
        done = files("op", "chmod", str(self.root / "g2"), "600", self.tmp.name, ":".join(fields))
        self.assertEqual(done.returncode, 0)
        self.assertEqual(files(*(move + (self.token(path),))).stderr, b"")
        self.assertEqual((self.root / "g").read_text(), "two!")

    def test_a_move_puts_a_swapped_item_back(self):
        path, rename = self.root / "f", os.rename
        for step in ("rename-publish", "detach"):
            path.write_text("confirmed")
            stage = self.root / step
            stage.mkdir()
            expected = ops.token(os.lstat(path))
            swapped = []

            def swap(*args, **kw):
                if not swapped:
                    swapped.append(path.unlink())
                    path.write_text("rival!")
                return rename(*args, **kw)
            with mock.patch("os.rename", side_effect=swap), self.assertRaisesRegex(Failure, "hanged"):
                if step == "detach":
                    ops.detach(os.fsencode(path), os.fsencode(stage / "f"), expected, self.b)
                else:
                    ops.rename_publish(os.fsencode(path), self.b, os.fsencode(stage), b"f", b"g", self.b, expected)
            self.assertEqual(path.read_text(), "rival!", step)
            self.assertFalse((self.root / "g").exists())


if __name__ == "__main__":
    unittest.main()
