"""Archives for archive.lua: a private scratch directory, packing and unpacking.

The system tar does the work so archives keep the host's usual format,
extended attributes and macOS conventions.
"""
import os
import platform
import secrets
import shutil

from .common import Failure, fail_os, out
from .ops import ALPHABET


def stage(template):
    """A 0700 directory .rex-archive.XXXXXXXX in template or TMPDIR; prints its path."""
    base = os.fsencode(template or os.environ.get("TMPDIR") or "/tmp").rstrip(b"/") or b"/"
    for _ in range(100):
        path = os.path.join(base, b".rex-archive." + "".join(secrets.choice(ALPHABET) for _ in range(8)).encode())
        try:
            os.mkdir(path, 0o700)
        except FileExistsError:
            continue
        except OSError as exc:
            raise fail_os(exc, path)
        out().write(path + b"\n")
        return
    raise Failure("Cannot create an archive scratch directory")


def pack(directory, output, names):
    """tar -czf output names…, run inside directory. The scratch directory may
    sit inside a selected folder: refuse before tar reads its own archive."""
    os.environ.pop("TAR_OPTIONS", None)
    os.chdir(os.fsencode(directory))
    items = [os.fsencode(name) for name in names]
    target = os.path.realpath(os.path.dirname(os.fsencode(output)))
    while True:
        for item in items:
            try:
                inside = not os.path.islink(item) and os.path.samefile(item, target)
            except OSError:
                inside = False
            if inside:
                raise Failure("Archive scratch directory is inside the selection")
        if target == b"/":
            break
        target = os.path.dirname(target)
    if platform.system() == "Darwin":
        os.environ["COPYFILE_DISABLE"] = "1"
        argv = ["/usr/bin/tar", "--no-mac-metadata", "--xattrs", "-czf", output] + names
    else:
        argv = ["tar", "-czf", output] + names
    os.execvp(argv[0], argv)


def unpack(archive, directory):
    """Extract archive (tar, compressed tar, or zip where bsdtar exists) into directory."""
    os.environ.pop("TAR_OPTIONS", None)
    os.umask(0o077)
    if platform.system() == "Darwin":
        os.environ["COPYFILE_DISABLE"] = "1"
        argv = ["/usr/bin/tar", "-xf", archive, "-C", directory, "--options", "!mac-ext", "--no-mac-metadata",
                "--xattrs", "--no-same-owner", "--no-same-permissions"]
    else:
        tar = "bsdtar" if shutil.which("bsdtar") else "tar"
        argv = [tar, "-xf", archive, "-C", directory, "--no-same-owner", "--no-same-permissions"]
    os.execvp(argv[0], argv)


def main(args):
    action, rest = (args[0], args[1:]) if args else ("", [])
    try:
        if action == "stage":
            stage(rest[0] if rest else "")
        elif action == "pack":
            pack(rest[0], rest[1], rest[2:])
        elif action == "members":
            os.environ.pop("TAR_OPTIONS", None)
            tar = shutil.which("bsdtar") or "tar"
            os.execvp(tar, [tar, "-tf", rest[0]])
        elif action == "unpack":
            unpack(rest[0], rest[1])
        else:
            raise Failure("Usage: files archive <stage|pack|members|unpack> <args…>")
    except OSError as exc:
        raise fail_os(exc)
    return 0
