"""Images attached to projects, lanes and tasks: the stored bytes, the operations, and the housekeeping around them."""
import base64
import hashlib
import os
import struct
import sys
import time
import unittest
import zlib
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))
from rexbackend.tasks import attachments, clipboard, engine, files, human  # noqa: E402
from rexbackend.tasks.values import Failure  # noqa: E402

LEAD = "block:12345678-1234-1234-1234-000000000001"
OTHER = "block:12345678-1234-1234-1234-000000000002"


def png(width=3, height=2, extra=b""):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    rows = b"".join(b"\x00" + b"\xff\x00\x00" * width for _ in range(height))
    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(rows))
            + (chunk(b"tEXt", extra) if extra else b"") + chunk(b"IEND", b""))


def jpeg(width=7, height=5):
    frame = struct.pack(">BHHBB", 8, height, width, 1, 0)
    return b"\xff\xd8\xff\xe0\x00\x04ab" + b"\xff\xc0" + struct.pack(">H", len(frame) + 2) + frame + b"\xff\xd9"


SAMPLES = {
    "png": png(), "jpg": jpeg(), "gif": b"GIF89a" + struct.pack("<HH", 4, 3) + b"\x00" * 10,
    "webp": b"RIFF\x1a\x00\x00\x00WEBPVP8 " + b"\x00" * 16, "tiff": b"II*\x00" + b"\x00" * 20,
    "bmp": b"BM" + b"\x00" * 12 + struct.pack("<I", 40) + b"\x00" * 40,
    "heic": b"\x00\x00\x00\x18ftypheic" + b"\x00" * 20,
}


def b64(data):
    return base64.b64encode(data).decode()


class Rig(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = os.path.realpath(directory.name) + "/.tasks"
        self.project = self.api("create", kind="project", title="Shots")["id"]
        self.lane = self.api("create", kind="lane", title="Ui", parent=self.project)["id"]
        self.task = self.api("create", kind="task", title="Fix", parent=self.lane)["id"]

    def api(self, op, who=LEAD, **args):
        def run(db):
            return engine.new(db, who, "Agent", "pane").run(dict(op=op, **args))
        return files.transaction(self.path, engine.is_write(op), run)

    def image(self, item=None, data=None, name="shot.png", **args):
        return self.api("attach_image", id=item or self.task, name=name, data=b64(data or png()), **args)

    def stored(self):
        folder = self.path + "/.attachments"
        return sorted(n for n in os.listdir(folder) if not n.startswith(".")) if os.path.isdir(folder) else []

    def state(self):
        return files.transaction(self.path, False, lambda db: db.state)


class Attachments(Rig):
    def test_an_image_becomes_an_artifact_and_a_file(self):
        data = png(5, 4)
        row = self.image(data=data, name="My shot (1).png", description="The error")
        digest = hashlib.sha256(data).hexdigest()[:16]
        stored = digest + "-My_shot__1_.png"
        self.assertEqual((row["kind"], row["location"], row["title"], row["description"], row["item"]),
                         ("image", "attachment:" + stored, "My shot (1).png", "The error", self.task))
        self.assertEqual(row["attachment"], {"name": stored, "size": len(data), "mime": "image/png", "width": 5, "height": 4})
        self.assertEqual(self.stored(), [stored])
        self.assertEqual(Path(self.path, ".attachments", stored).read_bytes(), data)
        self.assertEqual(oct(os.stat(self.path + "/.attachments/" + stored).st_mode & 0o777), "0o600")
        self.assertEqual(Path(self.path, ".attachments/.gitignore").read_text(), "*\n")
        self.assertEqual(self.api("attach_image", id=self.task, name="x.png", data=b64(data), title="Mine")["title"], "Mine")

    def test_every_format_is_known_by_its_bytes_and_named_for_them(self):
        for extension, data in SAMPLES.items():
            row = self.image(data=data, name="picture.txt", title=extension)
            info = row["attachment"]
            self.assertTrue(info["name"].endswith("-picture." + extension), info)
            self.assertEqual(info["mime"], attachments.FORMATS[extension])
            self.assertEqual(("width" in info), extension in ("png", "jpg", "gif"))
        self.assertEqual(self.image(data=SAMPLES["jpg"], name="a.jpg", title="j")["attachment"]["width"], 7)
        self.assertEqual(self.image(data=SAMPLES["gif"], name="a.gif", title="g")["attachment"]["height"], 3)
        self.assertEqual(len(self.stored()), len(SAMPLES))

    def test_the_name_never_reaches_the_file_system_as_given(self):
        row = self.image(name="../../etc/pass wd\n$(x).PNG")
        self.assertRegex(row["attachment"]["name"], r"^[0-9a-f]{16}-[A-Za-z0-9._-]+$")
        self.assertEqual(self.image(data=png(2, 2), name="x" * 200 + ".png")["attachment"]["name"].partition("-")[2],
                         "x" * 56 + ".png")
        for name in ("...", "", "/"):
            if name:
                self.assertTrue(self.image(data=png(len(name) + 5), name=name)["attachment"]["name"].endswith("-image.png"))
        with self.assertRaisesRegex(Failure, "name must"):
            self.image(name="  ")
        with self.assertRaisesRegex(Failure, "name must"):
            self.api("attach_image", id=self.task, name=5, data=b64(png()))
        self.assertEqual(os.listdir(self.path + "/.."), [".tasks"])

    def test_the_same_bytes_are_one_file_and_one_artifact(self):
        first = self.image(name="a.png")
        again = self.image(name="a.png")
        renamed = self.image(name="b.png", title="Other name")
        self.assertEqual(again["id"], first["id"])
        self.assertEqual(again["attachment"]["name"], first["attachment"]["name"])
        self.assertEqual(renamed["attachment"]["name"], first["attachment"]["name"])
        self.assertEqual(renamed["id"], first["id"])
        self.assertEqual(len(self.stored()), 1)
        elsewhere = self.image(item=self.lane)
        self.assertNotEqual(elsewhere["id"], first["id"])
        self.assertEqual(len(self.stored()), 1)
        self.assertEqual(len(self.api("artifacts", id=self.task)["items"]), 1)
        self.assertEqual(len(self.api("artifacts", id=self.project)["items"]), 0)
        self.image(item=self.project, data=png(9, 9))
        self.assertEqual(len(self.api("artifacts", id=self.project)["items"]), 1)

    def test_only_images_are_accepted_and_by_content(self):
        cases = {"Not an image": [b"hello", b"%PDF-1.4 x", b"\x89PNG", b"PK\x03\x04" + b"\x00" * 30,
                                  b"BM" + b"\x00" * 30, b"RIFF\x00\x00\x00\x00WAVEfmt "],
                 "SVG is not accepted": [b'<svg xmlns="http://www.w3.org/2000/svg"><script>x</script></svg>',
                                        b'  <?xml version="1.0"?>\n<svg></svg>']}
        for message, samples in cases.items():
            for data in samples:
                with self.assertRaisesRegex(Failure, message, msg=data):
                    self.image(data=data, name="fake.png")
        with self.assertRaisesRegex(Failure, "base64"):
            self.api("attach_image", id=self.task, name="a.png", data="not base64!")
        with self.assertRaisesRegex(Failure, "Not an image"):
            self.api("attach_image", id=self.task, name="a.png", data="")
        for data in (5, None):
            with self.assertRaises(Failure):
                self.api("attach_image", id=self.task, name="a.png", data=data)
        with self.assertRaisesRegex(Failure, "data or as an upload"):
            self.api("attach_image", id=self.task, name="a.png")
        self.assertEqual((self.stored(), self.api("artifacts", id=self.task)["count"]), ([], 0))

    def test_sizes_are_limited(self):
        big = png(extra=b"x" * (attachments.MAX_IMAGE - len(png()) - 12 + 1))
        self.assertEqual(len(big), attachments.MAX_IMAGE + 1)
        with self.assertRaisesRegex(Failure, "limit is 20 MiB|larger than 20 MiB"):
            self.image(data=big)
        exact = png(extra=b"x" * (attachments.MAX_IMAGE - len(png()) - 12))
        self.assertEqual(len(exact), attachments.MAX_IMAGE)
        self.assertEqual(self.image(data=exact)["attachment"]["size"], attachments.MAX_IMAGE)
        self.assertEqual(len(self.stored()), 1)

    def test_a_board_holds_a_limited_amount(self):
        with patch.object(attachments, "MAX_BOARD", 3000):
            first = self.image(data=png(extra=b"a" * 1500))
            self.image(data=png(extra=b"b" * 1000))
            with self.assertRaisesRegex(Failure, "This board already holds .* MiB of images, and the limit is"):
                self.image(data=png(extra=b"c" * 1000))
            self.assertEqual(len(self.stored()), 2)
            self.assertEqual(len(self.api("artifacts", id=self.task)["items"]), 2)
            # What is there already costs nothing more.
            self.assertEqual(self.image(item=self.lane, data=png(extra=b"a" * 1500))["attachment"]["name"],
                             first["attachment"]["name"])
            self.api("detach", id=self.task, artifact=first["id"])
            self.assertEqual(len(self.stored()), 2)
            self.api("detach", id=self.lane, artifact=self.api("artifacts", id=self.lane)["items"][0]["id"])
            self.assertEqual(len(self.stored()), 1)

    def test_a_refused_request_leaves_no_file(self):
        version = self.api("get", id=self.task)["version"]
        with self.assertRaisesRegex(Failure, "Version changed"):
            self.image(version=version + 100)
        with self.assertRaisesRegex(Failure, "No matching item"):
            self.image(item=999)
        with self.assertRaisesRegex(Failure, "title must"):
            self.image(title="two\nlines")
        self.assertEqual(self.stored(), [])
        self.assertEqual(self.image(version=version)["attachment"]["size"], len(png()))

    def test_listings_carry_the_size_and_type_but_no_bytes(self):
        row = self.image()
        link = self.api("attach", id=self.task, location="commit:abc", kind="commit")
        shown = self.api("artifacts", id=self.task)["items"]
        self.assertEqual([r["id"] for r in shown], [row["id"], link["id"]])
        self.assertEqual(shown[0]["attachment"], {key: row["attachment"][key] for key in ("name", "size", "mime")})
        self.assertNotIn("attachment", shown[1])
        screen = self.api("screen", id=self.task, tab="artifacts")["items"]
        self.assertEqual(screen[0]["attachment"], shown[0]["attachment"])
        show = self.api("show", id=self.task)["pages"]["artifacts"]["items"]
        self.assertEqual(show[0]["attachment"]["name"], row["attachment"]["name"])
        self.assertNotIn("data", str(shown))
        found = self.api("search", id=self.task, tab="artifacts", query="shot.png")["items"]
        self.assertEqual([r["id"] for r in found], [row["id"]])
        history = self.api("history", id=self.task)["items"]
        self.assertEqual(history[0]["action"], "attached")
        self.assertNotIn(b64(png())[:40], str(self.state()))

    def test_a_missing_file_is_reported_not_hidden(self):
        row = self.image()
        os.remove(self.path + "/.attachments/" + row["attachment"]["name"])
        info = self.api("artifacts", id=self.task)["items"][0]["attachment"]
        self.assertEqual((info["size"], info["missing"]), (0, True))
        with self.assertRaisesRegex(Failure, "not on this board"):
            self.api("attachment", artifact=row["id"])

    def test_the_bytes_come_back_whole_or_in_slices(self):
        data = png(extra=os.urandom(3000))
        row = self.image(data=data)
        whole = self.api("attachment", artifact=row["id"], id=self.task)
        self.assertEqual((whole["name"], whole["size"], whole["mime"]), (row["attachment"]["name"], len(data), "image/png"))
        self.assertEqual(base64.b64decode(whole["data"]), data)
        self.assertNotIn("offset", whole)
        first = self.api("attachment", artifact=row["id"], offset=0, length=1000)
        last = self.api("attachment", artifact=row["id"], offset=1000, length=99999)
        self.assertEqual((first["offset"], last["offset"], first["size"]), (0, 1000, len(data)))
        self.assertEqual(base64.b64decode(first["data"]) + base64.b64decode(last["data"]), data)
        self.assertEqual(self.api("attachment", artifact=row["id"], offset=len(data) + 5)["data"], "")

    def test_only_a_live_image_artifact_can_be_read(self):
        row = self.image()
        link = self.api("attach", id=self.task, location="notes.txt")
        other = self.image(item=self.lane, data=png(8, 8))
        for args, message in (({"artifact": link["id"]}, "not an attached image"), ({"artifact": 99}, "No matching artifact"),
                              ({"artifact": row["id"], "id": self.lane}, "No matching artifact"),
                              ({"artifact": 0}, "positive"), ({"artifact": row["id"], "offset": -1}, "offset"),
                              ({"artifact": row["id"], "length": 0}, "length")):
            with self.assertRaisesRegex(Failure, message):
                self.api("attachment", **args)
        self.assertEqual(self.api("attachment", artifact=other["id"], id=self.lane)["size"], other["attachment"]["size"])
        self.api("detach", id=self.task, artifact=row["id"])
        with self.assertRaisesRegex(Failure, "No matching artifact"):
            self.api("attachment", artifact=row["id"])

    def test_an_image_location_cannot_be_forged(self):
        row = self.image()
        with self.assertRaisesRegex(Failure, "belong to attached images"):
            self.api("attach", id=self.lane, location=row["location"])
        for name in ("../../x", "abc", "0123456789abcdef-a/../b.png"):
            with self.assertRaises(Failure):
                self.api("attach", id=self.lane, location="attachment:" + name)
        link = self.api("attach", id=self.lane, location="https://example.com/a.png", kind="image")
        self.assertNotIn("attachment", self.api("artifacts", id=self.lane)["items"][0])
        with self.assertRaisesRegex(Failure, "not an attached image"):
            self.api("attachment", artifact=link["id"])
        with self.assertRaises(Failure):
            self.api("attach", id=self.lane, location="a", _image=True)

    def test_a_board_document_cannot_name_a_path(self):
        self.image()
        forged = {"id": 77, "item": self.task, "removed": 0, "kind": "image", "location": "attachment:../../.board.json"}
        files.transaction(self.path, True, lambda db: db.state["artifacts"].append(forged))
        with self.assertRaisesRegex(Failure, "not an attached image"):
            self.api("attachment", artifact=77)
        self.assertNotIn("attachment", [r for r in self.api("artifacts", id=self.task)["items"] if r["id"] == 77][0])

    def test_detaching_removes_a_file_nobody_else_names(self):
        row = self.image()
        shared = self.image(item=self.lane)
        self.assertEqual(len(self.stored()), 1)
        self.api("detach", id=self.task, artifact=row["id"])
        self.assertEqual(len(self.stored()), 1)
        self.assertEqual(self.api("attachment", artifact=shared["id"])["size"], len(png()))
        self.api("detach", id=self.lane, artifact=shared["id"])
        self.assertEqual(self.stored(), [])
        self.api("detach", id=self.lane, artifact=shared["id"])
        again = self.image()
        self.assertEqual(again["id"], row["id"])
        self.assertEqual(len(self.stored()), 1)
        self.assertEqual(self.api("attachment", artifact=again["id"])["size"], len(png()))

    def test_deleting_a_project_removes_its_images_and_only_those(self):
        kept = self.api("create", kind="project", title="Other")["id"]
        self.image(item=self.lane, data=png(2, 2))
        self.image(item=self.project, data=png(3, 3))
        shared = self.image(item=kept, data=png(3, 3))
        own = self.image(item=kept, data=png(6, 6))
        self.assertEqual(len(self.stored()), 3)
        self.api("delete", id=self.project)
        self.assertEqual(self.stored(), sorted([shared["attachment"]["name"], own["attachment"]["name"]]))
        self.api("delete", id=kept)
        self.assertEqual(self.stored(), [])

    def test_compaction_keeps_attached_images_and_removes_what_it_drops(self):
        row = self.image()
        gone = self.image(data=png(9, 9))
        self.api("detach", id=self.task, artifact=gone["id"])
        orphan = self.path + "/.attachments/" + "0" * 16 + "-orphan.png"
        Path(orphan).write_bytes(png())
        Path(self.path + "/.attachments/.incoming-" + "a" * 16).write_bytes(b"x")
        result = self.api("compact", id=self.project)
        self.assertEqual(result["compacted"]["removed"]["artifacts"], 1)
        self.assertEqual(self.stored(), [row["attachment"]["name"]])
        self.assertTrue(os.path.exists(self.path + "/.attachments/.incoming-" + "a" * 16))
        kept = self.api("artifacts", id=self.task)["items"]
        self.assertEqual([r["id"] for r in kept], [row["id"]])
        self.assertEqual(self.api("attachment", artifact=row["id"])["size"], len(png()))

    def test_a_dry_run_compaction_touches_no_file(self):
        row = self.image()
        Path(self.path + "/.attachments/" + "1" * 16 + "-orphan.png").write_bytes(png())
        self.api("compact", id=self.project, dry_run=True)
        self.assertEqual(len(self.stored()), 2)
        self.assertEqual(self.api("attachment", artifact=row["id"])["size"], len(png()))

    def test_merging_moves_the_references_and_keeps_the_files(self):
        target = self.api("create", kind="project", title="Target")["id"]
        row = self.image()
        self.api("merge_projects", id=target, **{"from": self.project})
        self.assertEqual(self.stored(), [row["attachment"]["name"]])
        moved = self.api("artifacts", id=self.task)["items"]
        self.assertEqual(moved[0]["attachment"]["size"], len(png()))
        lane = self.api("create", kind="lane", title="Second", parent=target)["id"]
        other = self.image(item=lane, data=png(8, 2))
        self.api("merge_lanes", id=lane, **{"from": self.lane})
        self.assertEqual(len(self.stored()), 2)
        self.assertEqual(self.api("attachment", artifact=other["id"])["size"], other["attachment"]["size"])
        self.assertEqual(self.api("attachment", artifact=row["id"])["size"], len(png()))

    def test_a_board_without_images_is_unchanged_and_the_folder_is_not_an_item(self):
        self.assertFalse(os.path.exists(self.path + "/.attachments"))
        self.image()
        projects = self.api("list", kind="project")
        self.assertEqual(projects["count"], 1)
        self.assertEqual(files.classify(".attachments"), ("dir", None))
        Path(self.path + "/.attachments/stray.txt").write_text("hand made")
        self.assertEqual(self.api("list", kind="project")["count"], 1)
        self.assertEqual(self.api("get", id=self.project)["id"], self.project)
        self.assertEqual(self.stored(), sorted(self.stored()))

    def test_a_linked_folder_is_refused(self):
        self.image()
        target = Path(self.path).parent / "elsewhere"
        target.mkdir()
        os.rename(self.path + "/.attachments", self.path + "/.moved")
        os.symlink(target, self.path + "/.attachments")
        with self.assertRaisesRegex(Failure, "Unsafe board path"):
            self.api("list", kind="project")
        with self.assertRaisesRegex(Failure, "Unsafe board path"):
            self.image(data=png(4, 4))
        self.assertEqual(os.listdir(target), [])

    def test_a_linked_file_is_never_followed(self):
        row = self.image()
        name = row["attachment"]["name"]
        outside = Path(self.path).parent / "secret.png"
        outside.write_bytes(png(1, 1))
        os.remove(self.path + "/.attachments/" + name)
        os.symlink(outside, self.path + "/.attachments/" + name)
        with self.assertRaisesRegex(Failure, "not on this board"):
            self.api("attachment", artifact=row["id"])
        with self.assertRaisesRegex(Failure, "Unsafe board path"):
            self.image()
        self.assertEqual(outside.read_bytes(), png(1, 1))

    def test_teams_apply_their_attach_rules_to_images(self):
        self.api("team", project=self.project, wip=1)
        with self.assertRaisesRegex(Failure, "Return work to in progress|lead|Ask the lead"):
            self.image(who=OTHER)
        self.assertEqual(self.stored(), [])
        with self.assertRaisesRegex(Failure, "Return work to in progress"):
            self.image()
        self.assertEqual(self.stored(), [])
        self.assertEqual(self.image(item=self.lane)["attachment"]["size"], len(png()))

    def test_only_a_writer_can_attach_and_anyone_can_read(self):
        with self.assertRaisesRegex(Failure, "originating Rex block"):
            self.api("attach_image", who="", id=self.task, name="a.png", data=b64(png()))
        row = self.image()
        self.assertEqual(self.api("attachment", who="", artifact=row["id"])["size"], len(png()))
        self.assertTrue(engine.is_write("attach_image") and engine.is_write("attachment_part"))
        self.assertFalse(engine.is_write("attachment"))
        with self.assertRaisesRegex(Failure, "Unknown field for attach_image"):
            self.api("attach_image", id=self.task, name="a.png", data=b64(png()), path="/etc/passwd")


class Parts(Rig):
    def part(self, upload, offset, data, **args):
        return self.api("attachment_part", upload=upload, offset=offset, data=b64(data), **args)

    def test_a_big_image_arrives_in_parts_and_then_is_attached(self):
        data = png(extra=os.urandom(5000))
        upload = "u" * 16
        cut = [data[:2000], data[2000:4500], data[4500:]]
        self.assertEqual(self.part(upload, 0, cut[0]), {"upload": upload, "size": 2000})
        self.assertEqual(self.part(upload, 0, cut[0])["size"], 2000)
        self.assertEqual(self.part(upload, 2000, cut[1])["size"], 4500)
        self.assertEqual(self.part(upload, 2000, cut[1][:100])["size"], 4500)
        self.assertEqual(self.part(upload, 4500, cut[2])["size"], len(data))
        row = self.api("attach_image", id=self.task, name="big.png", upload=upload, title="Big")
        self.assertEqual(row["attachment"]["size"], len(data))
        self.assertEqual(base64.b64decode(self.api("attachment", artifact=row["id"])["data"]), data)
        self.assertEqual(self.stored(), [row["attachment"]["name"]])
        self.assertFalse(os.path.exists(self.path + "/.attachments/.incoming-" + upload))
        with self.assertRaisesRegex(Failure, "not on the board"):
            self.api("attach_image", id=self.task, name="big.png", upload=upload)

    def test_parts_must_follow_each_other(self):
        upload = "v" * 16
        self.part(upload, 0, b"abc")
        with self.assertRaisesRegex(Failure, "in order: the board has 3 bytes"):
            self.part(upload, 5, b"x")
        with self.assertRaisesRegex(Failure, "differs"):
            self.part(upload, 0, b"xyz")
        for args, message in (({"upload": "short", "offset": 0}, "upload must"), ({"upload": upload, "offset": -1}, "offset"),
                              ({"upload": upload, "offset": "0"}, "offset")):
            with self.assertRaisesRegex(Failure, message):
                self.api("attachment_part", data=b64(b"a"), **args)
        with patch.object(attachments, "MAX_IMAGE", 10):
            with self.assertRaisesRegex(Failure, "larger than"):
                self.part(upload, 3, b"x" * 8)
        with patch.object(attachments, "MAX_PART", 4):
            with self.assertRaisesRegex(Failure, "A part is at most"):
                self.part(upload, 3, b"12345")

    def test_a_refused_upload_is_removed_and_the_number_of_uploads_is_limited(self):
        upload = "w" * 16
        self.part(upload, 0, b"this is not an image")
        with self.assertRaisesRegex(Failure, "Not an image"):
            self.api("attach_image", id=self.task, name="x.png", upload=upload)
        self.assertFalse(os.path.exists(self.path + "/.attachments/.incoming-" + upload))
        for number in range(attachments.STAGED):
            self.part("%016d" % number, 0, b"x")
        with self.assertRaisesRegex(Failure, "Too many uploads"):
            self.part("z" * 16, 0, b"x")
        self.part("%016d" % 0, 1, b"y")

    def test_unfinished_parts_go_after_an_hour(self):
        self.part("a" * 16, 0, b"x")
        stale = self.path + "/.attachments/.incoming-" + "a" * 16
        old = time.time() - attachments.STALE - 5
        os.utime(stale, (old, old))
        self.part("b" * 16, 0, b"x")
        self.assertFalse(os.path.exists(stale))

    def test_parts_are_not_board_content(self):
        self.part("c" * 16, 0, b"x")
        self.assertEqual(self.stored(), [])
        self.assertEqual(self.api("list", kind="project")["count"], 1)
        self.assertNotIn("attached", [e["action"] for e in self.api("history")["items"]])
        self.api("attachment_part", who=LEAD, upload="c" * 16, offset=1, data=b64(b"y"))

    def test_parts_reassemble_through_the_helpers(self):
        data = png(extra=os.urandom(3000))
        row = self.image(data=data)
        asked = []

        def send(request):
            asked.append(request["op"])
            return self.api(request["op"], **{k: v for k, v in request.items() if k != "op"})
        with patch.object(attachments, "PART", 1200):
            request = {"op": "attachment", "artifact": row["id"]}
            self.assertTrue(attachments.needs_parts(request))
            result = attachments.parts(request, send)
            self.assertEqual((base64.b64decode(result["data"]), result["size"]), (data, len(data)))
            self.assertEqual(asked, ["attachment"] * 3)
            asked.clear()
            other = png(extra=os.urandom(4000))
            request = {"op": "attach_image", "id": self.lane, "name": "o.png", "data": b64(other)}
            self.assertTrue(attachments.needs_parts(request))
            made = attachments.parts(request, send)
            self.assertEqual(asked, ["attachment_part"] * 4 + ["attach_image"])
            self.assertEqual(made["attachment"]["size"], len(other))
            self.assertFalse(attachments.needs_parts({"op": "attach_image", "data": "abcd"}))
            self.assertFalse(attachments.needs_parts({"op": "attachment", "artifact": 1, "offset": 0}))
            self.assertEqual(os.listdir(self.path + "/.attachments").count(".incoming-"), 0)


class Clipboard(unittest.TestCase):
    """The tools of each system are fakes, found through PATH."""

    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.bin = Path(directory.name)
        self.held = self.bin / "held"
        env = patch.dict(os.environ, PATH=str(self.bin), WAYLAND_DISPLAY="", DISPLAY="")
        env.start()
        self.addCleanup(env.stop)

    def tool(self, name, body):
        path = self.bin / name
        path.write_text("#!" + sys.executable + "\nimport sys\nfrom pathlib import Path\n"
                        "held = Path(%r)\nkind = (held.parent / 'kinds').read_text() if (held.parent / 'kinds').exists() else ''\n"
                        % str(self.held) + body)
        path.chmod(0o700)

    def test_the_types_a_clipboard_offers_are_chosen_from(self):
        self.assertEqual(clipboard.pick("text/plain\nimage/jpeg\nimage/png\n"), "image/png")
        self.assertEqual(clipboard.pick("text/plain\nimage/webp\nimage/jpeg"), "image/webp")
        self.assertIsNone(clipboard.pick("text/plain\nimage/svg+xml\nUTF8_STRING"))
        self.assertIsNone(clipboard.pick(""))

    def test_wayland_gives_the_png(self):
        self.tool("wl-paste", "if '--list-types' in sys.argv: sys.stdout.write(kind)\n"
                              "elif held.exists() and sys.argv[-1] in kind.split(): sys.stdout.buffer.write(held.read_bytes())\n"
                              "else: sys.exit(1)\n")
        os.environ["WAYLAND_DISPLAY"] = "wayland-0"
        with self.assertRaisesRegex(Failure, "holds no image"):
            clipboard.image()
        (self.bin / "kinds").write_text("text/plain\nimage/png\n")
        with self.assertRaisesRegex(Failure, "holds no image"):
            clipboard.image()
        self.held.write_bytes(png())
        self.assertEqual(clipboard.image(), png())
        (self.bin / "kinds").write_text("text/plain\nimage/jpeg\n")
        self.held.write_bytes(jpeg())
        self.assertEqual(clipboard.image(), jpeg())

    def test_x11_gives_the_png(self):
        self.tool("xclip", "if 'TARGETS' in sys.argv: sys.stdout.write(kind)\n"
                           "elif held.exists() and sys.argv[sys.argv.index('-t') + 1] in kind.split(): "
                           "sys.stdout.buffer.write(held.read_bytes())\nelse: sys.exit(1)\n")
        os.environ["DISPLAY"] = ":0"
        self.held.write_bytes(png(2, 2))
        (self.bin / "kinds").write_text("TARGETS\nimage/png\n")
        self.assertEqual(clipboard.image(), png(2, 2))

    def test_without_a_tool_or_a_display_it_says_what_to_install(self):
        with self.assertRaisesRegex(Failure, "wl-clipboard .* xclip"):
            clipboard.image()
        self.tool("xclip", "sys.exit(1)\n")
        with self.assertRaisesRegex(Failure, "wl-clipboard"):
            clipboard.image()
        os.environ["DISPLAY"] = ":0"
        with self.assertRaisesRegex(Failure, "holds no image"):
            clipboard.image()

    def test_a_mac_uses_pngpaste_and_then_the_pasteboard(self):
        with patch.object(sys, "platform", "darwin"):
            self.tool("osascript", "sys.stdout.write(held.read_text() if held.exists() else '')\n")
            with self.assertRaisesRegex(Failure, "holds no image"):
                clipboard.image()
            self.held.write_text(b64(png(4, 4)) + "\n")
            self.assertEqual(clipboard.image(), png(4, 4))
            self.tool("pngpaste", "sys.stdout.buffer.write(%r)\n" % png(7, 7))
            self.assertEqual(clipboard.image(), png(7, 7))
            self.tool("pngpaste", "sys.exit(1)\n")
            self.assertEqual(clipboard.image(), png(4, 4))
            self.tool("osascript", "sys.stderr.write('not allowed')\nsys.exit(1)\n")
            with self.assertRaisesRegex(Failure, "Cannot read the clipboard: not allowed"):
                clipboard.image()


class People(unittest.TestCase):
    def test_images_read_as_a_name_and_a_size(self):
        row = {"id": 4, "item": 9, "title": "Error", "kind": "image",
               "attachment": {"name": "0123456789abcdef-a.png", "size": 2048, "mime": "image/png", "width": 3, "height": 2}}
        self.assertEqual(human.size(10), "10 bytes")
        self.assertEqual(human.size(2048), "2.0 KiB")
        self.assertEqual(human.size(3 * 2 ** 20), "3.0 MiB")
        self.assertEqual(human.picture(row), "0123456789abcdef-a.png (2.0 KiB, 3x2)")
        text = human.view("attach", row)
        self.assertIn("attached", text)
        self.assertIn("0123456789abcdef-a.png (2.0 KiB, 3x2)", text)
        self.assertIn("2", human.view("attach", {"attached": [row, row]}).splitlines()[1])
        self.assertIn("/tmp/a.png", human.view("attachment", {"path": "/tmp/a.png", "size": 5, "mime": "image/png", "name": "a"}))


if __name__ == "__main__":
    unittest.main()
