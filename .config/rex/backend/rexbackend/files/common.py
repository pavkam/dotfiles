"""Shared pieces of the files package: failures and raw output."""
import os
import sys


class Failure(Exception):
    """A message for the viewer; the command exits 1 with it on stderr."""


def describe(path):
    return os.fsdecode(path) if isinstance(path, bytes) else str(path)


def fail_os(exc, path=None):
    name = exc.filename if exc.filename is not None else path
    reason = exc.strerror or str(exc)
    return Failure("%s: %s" % (describe(name), reason) if name is not None else reason)


def out():
    return sys.stdout.buffer


def err(message):
    data = message.encode("utf-8", "surrogateescape") if isinstance(message, str) else message
    sys.stderr.buffer.write(data.rstrip(b"\n") + b"\n")
    sys.stderr.buffer.flush()
