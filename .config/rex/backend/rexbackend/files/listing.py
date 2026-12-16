"""Listings and metadata for the Files viewer, in the wire format location.lua decodes.

A listing is framed so the viewer can tell a complete reply from a cut one:

  files\0 (<mode> <size> <mtime> <uid> <gid> <dir>\0<relative path>\0)* end <count> <bytes>\0

<bytes> counts every record byte between the header and the footer. Paths
travel as raw bytes; the viewer escapes them only for display.
"""
import itertools
import os
import stat

from .common import Failure, fail_os, out


def row(st, is_dir):
    return b"%s %d %d %d %d %d" % (stat.filemode(st.st_mode).encode(), st.st_size,
                                   st.st_mtime_ns // 1000000000, st.st_uid, st.st_gid, 1 if is_dir else 0)


def is_directory(entry):
    try:
        return entry.is_dir()
    except OSError:
        return False


def entries(root):
    """(relative, lstat, is_dir) for root's children; vanished entries are skipped."""
    with os.scandir(root) as listing:
        for entry in listing:
            try:
                st = entry.stat(follow_symlinks=False)
            except FileNotFoundError:
                continue
            yield entry.name, st, is_directory(entry)


def matches(root, needle, show_hidden):
    """Pre-order walk like find -P: prune .git (or every dot name), match the
    relative path case-insensitively (ASCII, as find -ipath in the C locale)."""
    stack = [(root, b"")]
    while stack:
        directory, prefix = stack.pop()
        try:
            found = list(entries(directory))
        except FileNotFoundError:
            if directory is root:
                raise
            continue
        children = []
        for name, st, is_dir in found:
            if name == b".git" or (not show_hidden and name.startswith(b".")):
                continue
            relative = prefix + name
            if needle in relative.lower():
                yield relative, st, is_dir
            if stat.S_ISDIR(st.st_mode):
                children.append((os.path.join(directory, name), relative + b"/"))
        stack.extend(reversed(children))


def scan(root, rows):
    # Read the first row before the header, so an unreadable root fails
    # without a partial reply.
    rows = iter(rows)
    first = next(rows, None)
    stream = out()
    stream.write(b"files\0")
    count = size = 0
    for relative, st, is_dir in itertools.chain([first] if first else [], rows):
        record = row(st, is_dir) + b"\0" + relative + b"\0"
        stream.write(record)
        count, size = count + 1, size + len(record)
    stream.write(b"end %d %d\0" % (count, size))


def listing(path):
    root = os.fsencode(path)
    try:
        scan(root, entries(root))
    except OSError as exc:
        raise fail_os(exc, root)


def search(path, query, show_hidden):
    root = os.fsencode(path)
    try:
        scan(root, matches(root, os.fsencode(query).lower(), show_hidden))
    except OSError as exc:
        raise fail_os(exc)


def count_files(path):
    """Count regular entries, including dotfiles. Never send the tree to the viewer."""
    # Check again on open in case a pending directory became a symlink.
    def children(directory):
        fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            with os.scandir(fd) as entries:
                yield from entries
        finally:
            os.close(fd)

    root = path.rstrip("/") or path
    pending, total, complete = [root], 0, True
    while pending:
        directory = pending.pop()
        try:
            for entry in children(directory):
                try:
                    if entry.is_file(follow_symlinks=False):
                        total += 1
                    elif entry.is_dir(follow_symlinks=False):
                        pending.append(os.path.join(directory, entry.name))
                except OSError:
                    complete = False
        except OSError as exc:
            if directory == root:
                raise fail_os(exc, root)
            complete = False
    out().write(b"%d %s\n" % (total, b"complete" if complete else b"incomplete"))


def account_name(lookup, number):
    try:
        return os.fsencode(lookup(number)[0])
    except (KeyError, OSError, OverflowError):
        return b""


def info(path, *, details=False):
    name = os.fsencode(path)
    try:
        st = os.lstat(name)
        data = row(st, os.path.isdir(name)) + b"\0"
        if stat.S_ISLNK(st.st_mode):
            data += os.readlink(name)
    except OSError as exc:
        raise fail_os(exc, name)
    if details:
        # Resolve identities on the file's host, once per Properties pane.
        # Ordinary listings and the short info response do no account lookups.
        import grp
        import pwd

        birth = getattr(st, "st_birthtime", None)
        data = b"\0".join((
            data, ("%04o" % stat.S_IMODE(st.st_mode)).encode(),
            account_name(pwd.getpwuid, st.st_uid), account_name(grp.getgrgid, st.st_gid),
            str(st.st_atime_ns // 1000000000).encode(), str(st.st_ctime_ns // 1000000000).encode(),
            b"" if birth is None else str(int(birth)).encode(),
        ))
    out().write(data)


def mtimes(paths):
    """One line per path: its own mtime in seconds, or - when it is gone."""
    lines = []
    for path in paths:
        try:
            lines.append(b"%d" % (os.lstat(os.fsencode(path)).st_mtime_ns // 1000000000))
        except OSError:
            lines.append(b"-")
    out().write(b"".join(line + b"\n" for line in lines))


def peek(path, limit=200):
    """ls -1Ap | head: sorted names, directories with a slash. Errors read as empty."""
    names = []
    try:
        with os.scandir(os.fsencode(path)) as listing:
            for entry in listing:
                try:
                    folder = entry.is_dir(follow_symlinks=False)
                except OSError:
                    folder = False
                names.append(entry.name + (b"/" if folder else b""))
    except OSError:
        pass
    names.sort()
    out().write(b"".join(name + b"\n" for name in names[:limit]))


def regular(path):
    name = os.fsencode(path)
    if not os.path.isfile(name):
        raise Failure("Not a regular file: " + path)
    return name


def hexdump(path, limit):
    """The first limit bytes as hex, so binary data crosses the UTF-8 transport."""
    name = regular(path)
    try:
        with open(name, "rb") as handle:
            data = handle.read(limit)
    except OSError as exc:
        raise fail_os(exc, name)
    out().write(data.hex().encode())


def cat(path):
    name = regular(path)
    stream = out()
    try:
        with open(name, "rb") as handle:
            while True:
                chunk = handle.read(1 << 16)
                if not chunk:
                    break
                stream.write(chunk)
    except OSError as exc:
        raise fail_os(exc, name)


def locate(cwd):
    """A shell's directory as a physical path: ~ expands, an unusable one is HOME."""
    home = os.environ.get("HOME") or os.path.expanduser("~")
    if cwd == "~":
        cwd = home
    elif cwd.startswith("~/"):
        cwd = os.path.join(home, cwd[2:])
    try:
        os.chdir(os.fsencode(cwd or home))
    except OSError:
        os.chdir(home)
    out().write(os.getcwdb())


def anchor(which):
    """The base for a relative address: HOME, or this process's directory."""
    if which == "home":
        value = os.environb.get(b"HOME") or os.fsencode(os.path.expanduser("~"))
    else:
        value = os.environb.get(b"PWD") or os.getcwdb()
    out().write(value)
