"""Backends for the Rex plugins, one module per plugin.

Each module has main(args) -> exit status. Requests and replies travel on
stdin and stdout; errors are a message on stderr and a non-zero status.
Only the standard library is used, so any python3 can run this.

A plugin is any public module in this package: rexbackend/<plugin>.py.
"""
import importlib
import pkgutil
import re
import sys


def plugins():
    return sorted(name for _, name, _ in pkgutil.iter_modules(__path__) if not name.startswith("_"))


def main(argv):
    name = argv[0] if argv else ""
    if not re.fullmatch(r"[a-z][a-z0-9_]*", name) or name not in plugins():
        sys.stderr.write("Usage: rexbackend <%s> <args…>\n" % "|".join(plugins()))
        return 2
    return importlib.import_module("rexbackend." + name).main(argv[1:])
