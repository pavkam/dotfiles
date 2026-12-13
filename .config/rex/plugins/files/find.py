"""Find matching paths beneath the Files viewer's current root."""
from itertools import islice
import json
import os
import sys


def matches(root, query, show_hidden):
    needle = query.casefold()
    def visible(name):
        return name != ".git" and (show_hidden or not name.startswith("."))

    def unavailable(error):
        if error.filename == root:
            raise error

    for directory, folders, files in os.walk(root, onerror=unavailable):
        folders[:] = sorted(name for name in folders if visible(name))
        for names, is_file in ((folders, False), (sorted(name for name in files if visible(name)), True)):
            for name in names:
                path = os.path.join(directory, name)
                relative = os.path.relpath(path, root)
                if needle in relative.casefold():
                    yield dict(id=path, path=path, name=name, label=relative, file=is_file, symlink=os.path.islink(path))


def page(root, query, offset, show_hidden=True):
    size = 100
    items = list(islice(matches(root, query, show_hidden), offset, offset + size + 1))
    result = {"items": items[:size]}
    if len(items) > size:
        result["next_cursor"] = offset + size
    return result


if __name__ == "__main__":
    try:
        print(json.dumps(page(sys.argv[1], sys.argv[2], int(sys.argv[3]), "--hide-hidden" not in sys.argv[4:])))
    except OSError as exc:
        sys.exit(str(exc))
