"""Images attached to an item as artifacts. The bytes live on the board's host, outside its journaled documents:

    .tasks/.attachments/<sha256 first 16 hex>-<name>     content addressed, so the same bytes share one file
    .tasks/.attachments/.incoming-<upload>               parts of a big image on their way in (attachment_part)
    .tasks/.attachments/.gitignore                       keeps a committed board from carrying them

The artifact is an ordinary one: kind "image" and the location "attachment:<stored file name>". The file is written under
the board lock before the artifact, and removed after the change that leaves it unreferenced was published (Board.swept).
"""
import base64
import hashlib
import os
import re
import secrets
import stat as stat_module
import struct
import time

from . import system
from .values import fail, is_int

DIR = ".attachments"
LOCATION = "attachment:"
MAX_IMAGE = 20 * 2 ** 20
MAX_BOARD = 200 * 2 ** 20
# One part of a big image. Rex accepts 1 MiB of arguments and an old mesh link 1 MiB per frame, and base64 adds a third.
PART = 384 * 1024
MAX_PART = 1024 * 1024
STAGED = 8
STALE = 3600
OPS = ("attach_image", "attachment_part", "attachment")

# extension, MIME type
FORMATS = {"png": "image/png", "jpg": "image/jpeg", "gif": "image/gif", "webp": "image/webp", "bmp": "image/bmp",
           "tiff": "image/tiff", "heic": "image/heic"}
STORED = re.compile(r"[0-9a-f]{16}-[A-Za-z0-9._-]{1,60}")
UPLOAD = re.compile(r"[A-Za-z0-9-]{16,80}")
HEIC = (b"heic", b"heix", b"hevc", b"hevx", b"heim", b"heis", b"hevm", b"hevs", b"mif1", b"msf1")
SOF = set(range(0xC0, 0xD0)) - {0xC4, 0xC8, 0xCC}


def base(board):
    return board + "/" + DIR


def sniff(data):
    """The extension of an image by its bytes, or a refusal. The name the image had says nothing."""
    head = data[:16]
    if head.startswith(b"\x89PNG\r\n\x1a\n"):
        return "png"
    if head.startswith(b"\xff\xd8\xff"):
        return "jpg"
    if head.startswith((b"GIF87a", b"GIF89a")):
        return "gif"
    if head[:4] == b"RIFF" and head[8:12] == b"WEBP":
        return "webp"
    if head[:4] in (b"II*\x00", b"MM\x00*"):
        return "tiff"
    if head[4:8] == b"ftyp" and data[8:12] in HEIC:
        return "heic"
    if head[:2] == b"BM" and len(data) >= 26 and struct.unpack("<I", data[14:18])[0] in (12, 40, 52, 56, 64, 108, 124):
        return "bmp"
    text = data[:2048].lstrip(b"\xef\xbb\xbf \t\r\n").lower()
    if text.startswith(b"<svg") or (text.startswith((b"<?xml", b"<!doctype svg")) and b"<svg" in data[:4096].lower()):
        fail("An SVG is not accepted, because it can hold scripts. Attach a PNG or JPEG of it")
    fail("Not an image. The board accepts PNG, JPEG, GIF, WebP, BMP, TIFF and HEIC")


def dimensions(data, extension):
    """(width, height) from the header of a PNG, GIF or JPEG, else None."""
    try:
        if extension == "png" and data[12:16] == b"IHDR":
            return struct.unpack(">II", data[16:24])
        if extension == "gif":
            return struct.unpack("<HH", data[6:10])
        if extension == "jpg":
            position = 2
            while position + 4 <= len(data):
                if data[position] != 0xFF:
                    return None
                marker = data[position + 1]
                if marker == 0xFF:
                    position += 1
                    continue
                if marker in SOF:
                    height, width = struct.unpack(">HH", data[position + 5:position + 9])
                    return width, height
                if marker in (0xD8, 0x01) or 0xD0 <= marker <= 0xD7:
                    position += 2
                    continue
                position += 2 + struct.unpack(">H", data[position + 2:position + 4])[0]
    except struct.error:
        pass
    return None


def safe_name(name, extension):
    """The name part of a stored file: at most 60 characters of [A-Za-z0-9._-], ending in the extension of the format."""
    stem = re.sub(r"\.[A-Za-z0-9]{1,5}$", "", re.sub(r"[^A-Za-z0-9._-]", "_", name.replace("\\", "/").rsplit("/", 1)[-1]))
    stem = re.sub(r"^\.+", "", stem)[:59 - len(extension)] or "image"
    return stem + "." + extension


def decode(value, key="data"):
    if not isinstance(value, str):
        fail(key + " must be the image as base64 text")
    if len(value) > (MAX_IMAGE + 2) // 3 * 4 + 4:
        fail("The image is larger than %d MiB" % (MAX_IMAGE // 2 ** 20))
    try:
        data = base64.b64decode(value, validate=True)
    except ValueError:
        fail(key + " is not valid base64")
    if len(data) > MAX_IMAGE:
        fail("The image is %.1f MiB, and the limit is %d MiB" % (len(data) / 2 ** 20, MAX_IMAGE // 2 ** 20))
    return data


def folder(board, create=False):
    """The attachments folder, or None when there is none and create is not set. A link is never followed."""
    path = base(board)
    found = system.lstat(path)
    if found is None:
        if not create:
            return None
        try:
            os.mkdir(path, 0o700)
        except FileExistsError:
            pass
        except OSError as error:
            fail("%s: %s" % (path, error.strerror))
        try:
            fd = os.open(path + "/.gitignore", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w") as handle:
                handle.write("*\n")
        except OSError:
            pass
        found = system.lstat(path)
    if found is None or not stat_module.S_ISDIR(found.st_mode):
        fail("Unsafe board path: " + DIR)
    return path


def regular(path):
    """lstat of a regular file, or None."""
    found = system.lstat(path)
    return found if found and stat_module.S_ISREG(found.st_mode) else None


def files(board):
    """(name, size) of every stored image."""
    path = folder(board)
    rows = []
    for name in os.listdir(path) if path else ():
        found = regular(path + "/" + name) if not name.startswith(".") else None
        if found:
            rows.append((name, found.st_size))
    return rows


def named(location):
    """The stored file name an artifact location means, or None."""
    if isinstance(location, str) and location.startswith(LOCATION) and STORED.fullmatch(location[len(LOCATION):]):
        return location[len(LOCATION):]
    return None


def mime(name):
    return FORMATS.get(name.rpartition(".")[2], "application/octet-stream")


def describe(board, row):
    """{name, size, mime} of the file an image artifact holds, or None for any other artifact."""
    name = named(row.get("location"))
    if name is None or row.get("kind") != "image":
        return None
    found = regular(base(board) + "/" + name)
    info = {"name": name, "size": found.st_size if found else 0, "mime": mime(name)}
    if not found:
        info["missing"] = True
    return info


def decorate(t, rows):
    for row in rows:
        info = describe(t.db.path, row)
        if info:
            row["attachment"] = info
    return rows


def referenced(state):
    return {named(a.get("location")) for a in state.get("artifacts") or []
            if a.get("removed") not in (1, True) and named(a.get("location"))}


def sweep(db, everything=False):
    """Remove the stored images that no live artifact names, after the change that dropped them is on disk. Only the ones
    this request touched, or with everything all of them (a compaction). Parts that nobody finished go when stale."""
    path = folder(db.path)
    names = set(db.swept)
    db.swept.clear()
    if path is None or not (names or everything):
        return
    keep = referenced(db.state)
    for name in os.listdir(path) if everything else names:
        if name.startswith(".") or name in keep or not STORED.fullmatch(name):
            continue
        if regular(path + "/" + name):
            try:
                os.remove(path + "/" + name)
            except OSError:
                pass


def stale(path):
    now = time.time()
    for name in os.listdir(path):
        found = regular(path + "/" + name) if name.startswith(".incoming-") else None
        if found and now - found.st_mtime > STALE:
            try:
                os.remove(path + "/" + name)
            except OSError:
                pass


def part(t, args):
    """One piece of an image that is too big for a single request. A piece may be sent again."""
    upload, offset = args.get("upload"), args.get("offset")
    if not isinstance(upload, str) or not UPLOAD.fullmatch(upload):
        fail("upload must be 16 to 80 letters, digits or hyphens")
    if not is_int(offset) or offset < 0:
        fail("offset must be a nonnegative number of bytes")
    chunk = decode(args.get("data"))
    if not chunk:
        fail("A part needs data")
    if len(chunk) > MAX_PART:
        fail("A part is at most %d KiB" % (MAX_PART // 1024))
    path = folder(t.db.path, True)
    stale(path)
    target = path + "/.incoming-" + upload
    found = system.lstat(target)
    if found and not stat_module.S_ISREG(found.st_mode):
        fail("Unsafe board path: " + DIR)
    size = found.st_size if found else 0
    if offset == size:
        if size + len(chunk) > MAX_IMAGE:
            fail("The image is larger than %d MiB" % (MAX_IMAGE // 2 ** 20))
        if not found and sum(n.startswith(".incoming-") for n in os.listdir(path)) >= STAGED:
            fail("Too many uploads are unfinished on this board. Try again in a few minutes")
        fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "ab") as handle:
            handle.write(chunk)
            handle.flush()
            os.fsync(handle.fileno())
        size += len(chunk)
    elif offset + len(chunk) <= size:
        with open(target, "rb") as handle:
            handle.seek(offset)
            if handle.read(len(chunk)) != chunk:
                fail("Part at %d differs from the one the board already has" % offset)
    else:
        fail("Parts must arrive in order: the board has %d bytes of this upload" % size)
    return {"upload": upload, "size": size}


def staged(t, upload):
    if not isinstance(upload, str) or not UPLOAD.fullmatch(upload):
        fail("upload must be 16 to 80 letters, digits or hyphens")
    path = (folder(t.db.path) or "") + "/.incoming-" + upload
    found = regular(path)
    if not found:
        fail("This upload is not on the board. Send the image again")
    with open(path, "rb") as handle:
        data = handle.read(MAX_IMAGE + 1)
    return data, path


def write(path, name, data):
    """Store data under its name. True when the file is new."""
    target = path + "/" + name
    found = system.lstat(target)
    if found:
        if not stat_module.S_ISREG(found.st_mode):
            fail("Unsafe board path: " + DIR + "/" + name)
        if found.st_size == len(data):
            return False
    system.atomic(target, data)
    return not found


def store(t, args):
    """Attach an image to an item: the file first, then the artifact. Without the artifact no file stays behind."""
    from . import coordination
    item = t.item(args.get("id"), coordination.SCOPES)
    if args.get("version") is not None and args["version"] != item.get("version"):
        fail("Version changed. Read the item and retry")
    original = args.get("name")
    if not isinstance(original, str) or original.strip() == "":
        fail("name must be the file name of the image")
    if (args.get("data") is None) == (args.get("upload") is None):
        fail("Give the image as data or as an upload, not both")
    leftover = None
    try:
        if args.get("upload") is not None:
            data, leftover = staged(t, args["upload"])
            if len(data) > MAX_IMAGE:
                fail("The image is larger than %d MiB" % (MAX_IMAGE // 2 ** 20))
        else:
            data = decode(args["data"])
        extension = sniff(data)
        digest = hashlib.sha256(data).hexdigest()[:16]
        path = folder(t.db.path, True)
        present = dict(files(t.db.path))
        # The same bytes are one file, whatever they were called the second time.
        stored = next((name for name in sorted(present) if name.startswith(digest + "-")),
                      digest + "-" + safe_name(original, extension))
        used = sum(present.values())
        if stored not in present and used + len(data) > MAX_BOARD:
            fail("This board already holds %.0f MiB of images, and the limit is %d MiB. Remove some with project detach"
                 % (used / 2 ** 20, MAX_BOARD // 2 ** 20))
        created = write(path, stored, data)
    finally:
        if leftover:
            try:
                os.remove(leftover)
            except OSError:
                pass
    title = args.get("title")
    if title is None:
        title = "".join(c for c in original.replace("\\", "/").rsplit("/", 1)[-1] if c.isprintable()).strip() or "image"
    request = {"id": item["id"], "location": LOCATION + stored, "kind": "image", "title": title,
               "description": args.get("description"), "version": args.get("version"), "_image": True}
    try:
        row = coordination.artifact(t, "attach", {k: v for k, v in request.items() if v is not None})
    except BaseException:
        if created:
            t.db.swept.add(stored)
            sweep(t.db)
        raise
    info = {"name": stored, "size": len(data), "mime": FORMATS[extension]}
    size = dimensions(data, extension)
    if size:
        info["width"], info["height"] = size
    return dict(row, attachment=info)


def fetch(t, args):
    """The bytes of an image artifact, all of them or a slice from offset."""
    from . import coordination
    number = args.get("artifact")
    if not is_int(number) or number <= 0:
        fail("artifact must be a positive integer")
    row, _ = coordination.find(coordination.rows(t.db, "artifacts"), "id", number)
    if row is not None and args.get("id") is not None and row.get("item") != args["id"]:
        row = None
    if row is None or coordination.removed(row):
        fail("No matching artifact")
    name = named(row.get("location"))
    if name is None or row.get("kind") != "image":
        fail("Artifact #%d is not an attached image" % number)
    path = base(t.db.path) + "/" + name
    found = regular(path)
    if not found:
        fail("The image file is not on this board. If the board's computer is unreachable, it is on that computer")
    offset, length = args.get("offset"), args.get("length")
    for key, value in (("offset", offset), ("length", length)):
        if value is not None and (not is_int(value) or value < (0 if key == "offset" else 1)):
            fail(key + " must be a number of bytes")
    with open(path, "rb") as handle:
        handle.seek(offset or 0)
        data = handle.read(MAX_IMAGE if length is None else min(length, MAX_IMAGE))
    result = {"name": name, "size": found.st_size, "mime": mime(name), "data": base64.b64encode(data).decode()}
    if offset is not None or length is not None:
        result["offset"] = offset or 0
    return result


def run(t, op, args):
    if op == "attachment_part":
        return part(t, args)
    if op == "attach_image":
        return store(t, args)
    return fetch(t, args)


# Moving a big image over a link that carries small requests. send(request) returns the reply of the board.

def needs_parts(request):
    return (request.get("op") == "attach_image" and isinstance(request.get("data"), str)
            and len(request["data"]) > PART // 3 * 4) or (
                request.get("op") == "attachment" and request.get("offset") is None and request.get("length") is None)


def parts(request, send):
    """The reply to an attach_image or attachment request, for a board that can only be asked for PART bytes at a time."""
    if request.get("op") == "attachment":
        first = send(dict(request, offset=0, length=PART))
        chunks, size = [first["data"]], first["size"]
        while len(chunks) * PART < size:
            chunks.append(send(dict(request, offset=len(chunks) * PART, length=PART))["data"])
        return {"name": first["name"], "size": size, "mime": first["mime"], "data": "".join(chunks)}
    data, upload = request["data"], secrets.token_hex(16)
    step = PART // 3 * 4
    for start in range(0, len(data), step):
        send({"op": "attachment_part", "upload": upload, "offset": start // 4 * 3, "data": data[start:start + step]})
    return send({k: v for k, v in dict(request, upload=upload).items() if k != "data"})
