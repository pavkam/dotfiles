"""Find matching paths beneath the Files viewer's current root."""
from itertools import islice
import json
import os
import sys


def matches(root, query):
    needle = query.casefold()
    # Walk hidden directories too, without descending into Git metadata or symlinked trees.
    def unavailable(error):
        if error.filename == root:
            raise error

    for directory, folders, files in os.walk(root, onerror=unavailable):
        folders[:] = sorted(name for name in folders if name != ".git")
        for names, is_file in ((folders, False), (sorted(files), True)):
            for name in names:
                if name == ".git":
                    continue
                path = os.path.join(directory, name)
                relative = os.path.relpath(path, root)
                if needle in relative.casefold():
                    yield dict(id=path, path=path, name=name, label=relative, file=is_file, symlink=os.path.islink(path))


def page(root, query, offset):
    size = 100
    items = list(islice(matches(root, query), offset, offset + size + 1))
    result = {"items": items[:size]}
    if len(items) > size:
        result["next_cursor"] = offset + size
    return result


if __name__ == "__main__":
    try:
        print(json.dumps(page(sys.argv[1], sys.argv[2], int(sys.argv[3]))))
    except OSError as exc:
        sys.exit(str(exc))
