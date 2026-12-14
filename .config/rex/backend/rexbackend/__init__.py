"""Backends for the Rex plugins, one module per plugin.

Each module has main(args) -> exit status. Requests and replies travel on
stdin and stdout; errors are a message on stderr and a non-zero status.
Only the standard library is used, so any python3 can run this.
"""
import importlib
import sys

PLUGINS = {
    "notes": "rexbackend.notes",
}


def main(argv):
    if not argv or argv[0] not in PLUGINS:
        sys.stderr.write("Usage: rexbackend <%s> <args…>\n" % "|".join(sorted(PLUGINS)))
        return 2
    return importlib.import_module(PLUGINS[argv[0]]).main(argv[1:])
