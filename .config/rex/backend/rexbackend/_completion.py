"""Read-only completion for Rex form fields. Also runs standalone on an SSH host."""
import glob
import heapq
import json
import os
import re
import shlex
import sys
from urllib.parse import quote_from_bytes, unquote_to_bytes


def aliases(directory):
    """Read literal Host names, never evaluate Match, ProxyCommand or SSH commands."""
    seen = set()

    def visit(path):
        path = os.path.realpath(path)
        if path in seen or len(seen) >= 64 or not os.path.isfile(path):
            return
        seen.add(path)
        try:
            with open(path, encoding="utf-8", errors="replace") as config:
                for line in config:
                    match = re.match(r"\s*(Host|Include)(?:\s*=\s*|\s+)(.*)", line, re.I)
                    if not match:
                        continue
                    try:
                        words = shlex.split(match[2], comments=True)
                    except ValueError:
                        continue
                    for word in words:
                        if match[1].lower() == "host":
                            if re.fullmatch(r"[\w.][\w.-]*", word, re.ASCII):
                                yield word
                        else:
                            for child in glob.iglob(os.path.join(directory, os.path.expanduser(word))):
                                yield from visit(child)
        except OSError:
            return

    yield from visit(os.path.join(directory, "config"))


def paths(base, text, directories):
    # Preserve the user's relative spelling. URI paths need escaping, plain paths do not.
    scheme = re.match(r"^(?:ssh://[^/]+|file://)", text)
    prefix = scheme[0] if scheme else ""
    path = text[len(prefix):]
    if path == "~" or path == "/~" and prefix.startswith("ssh:"):
        return [{"label": "~/", "value": text + "/"}]
    parent, _, leaf = path.rpartition("/")
    parent += "/" if "/" in path else ""
    if prefix:
        if not path.startswith("/"):
            return []
        if prefix.startswith("ssh:") and parent.startswith("/~/"):
            parent = parent[1:]
        parent, leaf = (os.fsdecode(unquote_to_bytes(part)) for part in (parent, leaf))
    if parent.startswith("~/") and (not prefix or prefix.startswith("ssh:")):
        parent = os.path.expanduser(parent)
    folder = os.path.normpath(os.path.join(base, parent))
    stem = text[:text.rfind("/") + 1]
    query = leaf.casefold()

    def candidates(entries):
        for entry in entries:
            name = entry.name
            if name.startswith(".") and not leaf.startswith("."):
                continue
            if not name.casefold().startswith(query) or not name.isprintable():
                continue
            try:
                directory = entry.is_dir()
            except OSError:
                continue
            if directories and not directory:
                continue
            suffix = "/" if directory else ""
            encoded = quote_from_bytes(os.fsencode(name)) if prefix else name
            if name == "~" and stem == prefix + "/" and prefix.startswith("ssh:"):
                encoded = "%7E"
            elif name == "~" and not stem:
                encoded = "./~"
            yield (not name.startswith(leaf), not directory, name.casefold(), name, suffix, encoded)

    with os.scandir(folder) as entries:
        rows = heapq.nsmallest(80, candidates(entries))
    return [{"label": name + suffix, "value": stem + encoded + suffix}
            for _, _, _, name, suffix, encoded in rows]


if __name__ == "__main__":
    if sys.argv[1] == "hosts":
        print(json.dumps(sorted(set(aliases(os.path.expanduser("~/.ssh"))))))
    else:
        try:
            print(json.dumps(paths(sys.argv[2], sys.argv[3], sys.argv[1] == "directories")))
        except (OSError, ValueError):
            sys.exit(1)
