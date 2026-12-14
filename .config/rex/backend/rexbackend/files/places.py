"""Bookmarks for places.lua: one file per address, so two managers can
update the list independently. They live on the viewer's own host.

  files places read <dir>                       every saved address, one per line
  files places set <dir> <address> save|forget
"""
import hashlib
import os
import tempfile

from .common import Failure, out


def read(directory):
    lines = []
    try:
        names = sorted(os.listdir(directory))
    except FileNotFoundError:
        names = []
    for name in names:
        path = os.path.join(directory, name)
        if name.startswith("place-") and os.path.isfile(path):
            with open(path, "rb") as handle:
                lines.append(handle.read())
    out().write(b"".join(lines))


def save(directory, address, keep):
    os.umask(0o077)
    os.makedirs(directory, exist_ok=True)
    key = hashlib.sha256(os.fsencode(address)).hexdigest()
    path = os.path.join(directory, "place-" + key)
    if not keep:
        try:
            os.remove(path)
        except FileNotFoundError:
            pass
        return
    fd, temporary = tempfile.mkstemp(prefix=".place.", dir=directory)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(os.fsencode(address) + b"\n")
        os.replace(temporary, path)
    except BaseException:
        os.remove(temporary)
        raise


def main(args):
    if args[:1] == ["read"] and len(args) == 2:
        read(args[1])
    elif args[:1] == ["set"] and len(args) == 4 and args[3] in ("save", "forget"):
        save(args[1], args[2], args[3] == "save")
    else:
        raise Failure("Usage: files places <read <dir>|set <dir> <address> save|forget>")
    return 0
