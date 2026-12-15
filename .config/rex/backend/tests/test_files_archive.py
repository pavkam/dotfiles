"""Archive scratch, packing and unpacking, and bookmarks."""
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


class ArchiveTests(unittest.TestCase):
    def test_stage_pack_unpack(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "a dir").mkdir()
            (root / "a dir" / "-binary").write_bytes(b"hello\0archive\xff")
            (root / "link").symlink_to("a dir/-binary")
            stage = files("archive", "stage", tmp).stdout
            self.assertRegex(stage.decode(), r"/\.rex-archive\.[A-Za-z0-9]{8}\n$")
            stage = Path(stage.decode().strip())
            self.assertEqual(stage.stat().st_mode & 0o777, 0o700)
            archive = str(stage / "files.tar.gz")
            done = files("archive", "pack", tmp, archive, "./a dir", "./link")
            self.assertEqual(done.returncode, 0, done.stderr)
            members = files("archive", "members", archive, env=dict(os.environ, TAR_OPTIONS="--exclude=-binary"))
            self.assertEqual(members.returncode, 0, members.stderr)
            self.assertIn(b"a dir/-binary", members.stdout)
            self.assertIn(b"link", members.stdout)
            inside = files("archive", "pack", tmp, str(root / "a dir" / "x.tar.gz"), "./a dir")
            self.assertIn(b"inside the selection", inside.stderr)
            (root / "out").mkdir()
            done = files("archive", "unpack", archive, str(root / "out"), env=dict(os.environ, TAR_OPTIONS="--exclude=-binary"))
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual((root / "out" / "a dir" / "-binary").read_bytes(), b"hello\0archive\xff")
            self.assertTrue((root / "out" / "link").is_symlink())
            (root / "bad").write_text("invalid archive")
            (root / "out2").mkdir()
            self.assertNotEqual(files("archive", "unpack", str(root / "bad"), str(root / "out2")).returncode, 0)


class PlacesTests(unittest.TestCase):
    def test_save_read_forget(self):
        with TemporaryDirectory() as tmp:
            places = os.path.join(tmp, "rex", "places")
            self.assertEqual(files("places", "read", places).stdout, b"")
            for address in ("ssh://box/srv", "/home/me/x"):
                self.assertEqual(files("places", "set", places, address, "save").returncode, 0)
            files("places", "set", places, "/home/me/x", "save")
            self.assertEqual(sorted(files("places", "read", places).stdout.split()), [b"/home/me/x", b"ssh://box/srv"])
            self.assertEqual(os.stat(places).st_mode & 0o777, 0o700)
            files("places", "set", places, "ssh://box/srv", "forget")
            self.assertEqual(files("places", "read", places).stdout, b"/home/me/x\n")


if __name__ == "__main__":
    unittest.main()
