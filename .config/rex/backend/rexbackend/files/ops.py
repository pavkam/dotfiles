"""File operations for operations.lua: each step of a copy, move, replace or
remove runs here, on the host that owns the path. operations.lua orchestrates
the steps across hosts and decides what to roll back.

Paths are bytes end to end. Nothing follows a symbolic link unless a step
says so: a link is copied, moved, hashed and removed as itself.
"""
import errno
import fcntl
import hashlib
import os
import platform
import re
import secrets
import stat
import string
import subprocess
import tempfile

from .common import Failure, describe, fail_os, out
from .listing import row

ALPHABET = string.ascii_letters + string.digits
# Tests point this at a model of the mount table (files op --mountinfo=<path> …).
MOUNTINFO = "/proc/self/mountinfo"
CHANGED = "Changed since the question, so it was left alone. Start again to see it as it is now"
FOLDER = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


def b(path):
    return os.fsencode(path)


def lexists(path):
    return os.path.lexists(path)


def identity(path):
    st = os.lstat(path)
    return "%d:%d" % (st.st_dev, st.st_ino)


def token(st):
    """What the viewer confirms: the item itself and its state at that moment.
    An inode number alone proves little, a new file often gets the old one."""
    return ":".join(str(field) for field in (
        st.st_dev, st.st_ino, stat.S_IFMT(st.st_mode), stat.S_IMODE(st.st_mode),
        st.st_size, st.st_mtime_ns, st.st_ctime_ns))


def matches(st, expected, moved=False):
    """Whether st is still the confirmed item. A caller writes "-" for the
    permissions or the ctime when it changed them itself, through another hard
    link of the same operation. Moving an item changes its ctime, and moving a
    folder may change more than that."""
    fields = expected.split(":")
    if len(fields) != 7 or "-" in fields[:3] + fields[4:6]:
        raise Failure("Invalid identity")
    count = 7
    if moved:
        count = 4 if stat.S_ISDIR(st.st_mode) else 6
    return all(want in ("-", have) for want, have in zip(fields[:count], token(st).split(":")))


def confirm(st, expected, moved=False):
    """Without an identity there is nothing to compare. An empty one is an error."""
    if expected is not None and not matches(st, expected, moved):
        raise Failure(CHANGED)


def identify(paths):
    """The current state of each path, for the question before a write:

      identities\0 (<token>\0<listing row>\0)* end <count>\0

    "missing" and "error" take the place of a token, the reason that of a row."""
    reply = [b"identities\0"]
    for path in paths:
        try:
            st = os.lstat(path)
            found = token(st).encode(), row(st, os.path.isdir(path))
        except FileNotFoundError:
            found = b"missing", b""
        except OSError as exc:
            found = b"error", str(fail_os(exc)).encode("utf-8", "surrogateescape")
        reply.append(b"\0".join(found) + b"\0")
    reply.append(b"end %d\0" % len(paths))
    return b"".join(reply)


def walk(top):
    """(path, lstat) for top and everything below it, parents first, without
    following links. A directory is read only after its entry was yielded, so
    a caller can make it readable first."""
    stack = [top]
    while stack:
        path = stack.pop()
        try:
            st = os.lstat(path)
        except FileNotFoundError:
            if path is top:
                raise
            continue
        yield path, st
        if stat.S_ISDIR(st.st_mode):
            with os.scandir(path) as listing:
                names = [entry.name for entry in listing]
            stack.extend(os.path.join(path, name) for name in reversed(names))


def delete_tree(top):
    """find -P top -depth -delete."""
    stack = [(top, False)]
    while stack:
        path, emptied = stack.pop()
        if emptied:
            os.rmdir(path)
            continue
        if stat.S_ISDIR(os.lstat(path).st_mode):
            stack.append((path, True))
            with os.scandir(path) as listing:
                stack.extend((os.path.join(path, entry.name), False) for entry in listing)
        else:
            os.unlink(path)


def unescape_mount(field):
    return re.sub(rb"\\([0-7]{3})", lambda m: bytes([int(m.group(1), 8)]), field)


def check_volume(tree, parent):
    """Refuse a tree that holds a mount point. Linux bind mounts can share the
    enclosing device number, so mountinfo is the authority where it exists."""
    base = os.path.realpath(parent).rstrip(b"/")
    mount_tree = base + b"/" + os.path.basename(tree)
    try:
        table = open(MOUNTINFO, "rb")
    except OSError:
        table = None
    if table:
        with table:
            for line in table:
                fields = line.split(b" ")
                if len(fields) > 4:
                    path = unescape_mount(fields[4])
                    if path == mount_tree or path.startswith(mount_tree + b"/"):
                        raise Failure("Tree contains a mount point")
        return
    root_dev = os.stat(os.path.join(parent, b".")).st_dev
    if os.lstat(tree).st_dev != root_dev:
        raise Failure("Refusing a mount point")
    for _, st in walk(tree):
        if st.st_dev != root_dev:
            raise Failure("Tree contains a mount point")


def present(path):
    if not lexists(path):
        raise Failure("Source no longer exists")
    if not os.path.islink(path) and os.path.samefile(path, b"/"):
        raise Failure("Refusing filesystem root")


def check_types(path):
    for _, st in walk(path):
        if not (stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode)):
            raise Failure("Cannot transfer a special file")


def publish(payload, parent, beside=None, exclusive=False):
    """Give payload its final name in parent without replacing anything there.
    Prefer an exclusive hard link; volumes such as exFAT have none and fall
    back to a checked rename. A directory reserves its name with mkdir.
    With beside, an open handle of parent, payload is relative to it and
    parent is not looked up again. exclusive refuses the checked rename, which
    could replace what takes the name right after the check."""
    dest = os.path.basename(payload) if beside is not None else os.path.join(parent, os.path.basename(payload))

    def look(path):
        try:
            return os.stat(path, dir_fd=beside, follow_symlinks=False)
        except FileNotFoundError:
            return None
    st = look(payload)
    if st is not None and not stat.S_ISDIR(st.st_mode):
        try:
            os.link(payload, dest, src_dir_fd=beside, dst_dir_fd=beside, follow_symlinks=False)
            return
        except OSError:
            if exclusive:
                raise
        if look(dest):
            raise Failure("Destination already exists")
        os.rename(payload, dest, src_dir_fd=beside, dst_dir_fd=beside)
    elif st is not None:
        os.mkdir(dest, 0o700, dir_fd=beside)
        try:
            os.rename(payload, dest, src_dir_fd=beside, dst_dir_fd=beside)
        except OSError:
            os.rmdir(dest, dir_fd=beside)
            raise
    else:
        raise Failure("Missing or unsupported transfer payload")


def stage_name(name):
    if not re.fullmatch(rb"\.rex-files\.[A-Za-z0-9]{10}", name):
        raise Failure("Invalid staging directory")
    return name


def temp(parent, name, refuse_existing, chosen=None):
    """A private staging directory beside the destination; prints its name.
    A name chosen by the caller is known even when this reply gets lost."""
    if refuse_existing and lexists(os.path.join(parent, name)):
        raise Failure("Destination already exists")
    if chosen:
        os.mkdir(os.path.join(parent, stage_name(chosen)), 0o700)
        return chosen + b"\n"
    for _ in range(100):
        stage = b".rex-files." + "".join(secrets.choice(ALPHABET) for _ in range(10)).encode()
        try:
            os.mkdir(os.path.join(parent, stage), 0o700)
        except FileExistsError:
            continue
        return stage + b"\n"
    raise Failure("Cannot create a staging directory")


def inspect(path, marker, parent, volume, expected=None):
    present(path)
    confirm(os.lstat(path), expected)
    if volume:
        check_volume(path, parent)
    for found, _ in walk(path):
        if os.path.basename(found) == marker:
            raise Failure("Source contains the destination directory")
    return identity(path).encode() + b"\n"


def same_device(first, second):
    return b"yes\n" if os.lstat(first).st_dev == os.lstat(second).st_dev else b"no\n"


def same_item(one, two):
    return (one.st_dev, one.st_ino) == (two.st_dev, two.st_ino)


def whereabouts(beside, parent):
    """The present path of an open folder, which may have moved since."""
    try:
        if same_item(os.stat(parent), os.fstat(beside)):
            return parent
    except OSError:
        pass
    try:
        if hasattr(fcntl, "F_GETPATH"):
            return fcntl.fcntl(beside, fcntl.F_GETPATH, bytes(1024)).rstrip(b"\0")
        return os.readlink(b"/proc/self/fd/%d" % beside)
    except OSError:
        return b"(moved from " + parent + b")"


def restore(held, parent, why, beside=None):
    """Put an item that was moved aside back under its name. If something else
    took the name, or the volume has no hard links to do it safely, the item
    stays where it is and the message says why and where."""
    try:
        publish(held, parent, beside, exclusive=True)
    except (OSError, Failure):
        place = held if beside is None else os.path.join(whereabouts(beside, parent), held)
        raise Failure("%s. Its name is taken or cannot be used. Check for it at %s" % (why, describe(place)))
    try:
        os.unlink(held, dir_fd=beside)  # the second hard link that publish leaves
    except OSError:
        pass  # moved, not linked


def rename_publish(src, parent, stage, src_name, dst_name, src_parent, expected=None):
    """A same-volume move keeps the original inode. If its new name is taken,
    put it back; if that fails too, it stays in the private stage."""
    os.mkdir(os.path.join(stage, b"out"))
    os.mkdir(os.path.join(stage, b"back"))
    confirm(os.lstat(src), expected)
    target = os.path.join(stage, b"out", dst_name)
    os.rename(src, target)
    if expected is not None and not matches(os.lstat(target), expected, moved=True):
        back = os.path.join(stage, b"back", src_name)
        os.rename(target, back)
        restore(back, src_parent, "Changed since the question")
        raise Failure(CHANGED)
    try:
        publish(target, parent)
        return b""
    except (OSError, Failure):
        pass
    back = os.path.join(stage, b"back", src_name)
    os.rename(target, back)
    publish(back, src_parent)
    return b"restored\n"


def tar_argv(args):
    """tar with the same options on both ends. TAR_OPTIONS could drop files.
    macOS keeps a real ._name as a file and carries extended attributes."""
    os.environ.pop("TAR_OPTIONS", None)
    if platform.system() == "Darwin":
        os.environ["COPYFILE_DISABLE"] = "1"
        if args[:1] == ["-cf"]:
            return ["/usr/bin/tar", "--no-mac-metadata", "--xattrs"] + args
        return ["/usr/bin/tar"] + args + ["--options", "!mac-ext", "--no-mac-metadata", "--xattrs"]
    return ["tar"] + args


def pack_argv(parent, name):
    return tar_argv(["-cf", "-", "-C", parent, "./" + name])


def unpack_argv(directory):
    return tar_argv(["-xkpf", "-", "-C", directory])


# What tar says when its other end is gone or after an error it has already named.
TAR_ECHO = re.compile(r"(bsd)?tar: (" + "|".join((
    r"This does not look like a tar archive", r"Exiting with failure status due to previous errors",
    r"Error exit delayed from previous errors\.?", r"Error is not recoverable: exiting now",
    r"Unexpected EOF in archive", r"Skipping to next header", r"Truncated (tar archive|input file).*",
    r"Error opening archive: (Unrecognized archive format|Truncated .*)", r"Write error",
    r"-: Cannot write: Broken pipe", r"-: Wrote only \d+ of \d+ bytes")) + ")")
# What tar on macOS says about a stream that ends too early. A damaged archive reads the same, so this
# is left out only when ssh has ended. The words stand at the end, since a path before them can hold any.
TAR_CUT = re.compile(r"tar: (\(null\)|Damaged tar archive)|.+: Truncated (tar archive|input file "
                     r"\(needed \d+ bytes, only \d+ available\))(: Unknown error: -?\d+)?")
SSH_FAILED = re.compile(r"ssh: |.*Permission denied \(|Host key verification failed|.*Too many authentication failures")
SSH_CUT = re.compile(r"closed by|reset by|broken pipe|not responding|disconnect|^connection to .* closed", re.I)


def connection_reason(argv, lines):
    """Why ssh itself ended (exit 255), in one sentence that names the host."""
    where = "the connection to " + argv[argv.index("--") + 1] if "--" in argv else "the SSH connection"
    lines = [line for line in lines if not line.startswith(("Warning: ", "** "))]
    failed = [line for line in lines if SSH_FAILED.match(line)]
    if failed:
        return where + " failed: " + (failed[-1][5:] if failed[-1].startswith("ssh: ") else failed[-1])
    if not lines or any(SSH_CUT.search(line) for line in lines):
        return where + " was lost"
    return "%s was lost (%s)" % (where, lines[-1])


def pipe_reason(ends):
    """One line from what both ends of a stream said. ends: (argv, exit code,
    stderr). An error with a cause of its own stays word for word."""
    causes, echoes, connections = [], [], []
    ended = [os.path.basename(argv[0]) == "ssh" and code == 255 for argv, code, _ in ends]
    for (argv, code, text), lost in zip(ends, ended):
        name = os.path.basename(argv[0])
        lines = [line.strip() for line in re.split(r"[\r\n]+", text) if line.strip()]
        silent = not lines
        if any(ended):
            lines = [line for line in lines if not TAR_CUT.fullmatch(line)]
        if lost:
            # The far tar speaks through the same stderr.
            connections.append(connection_reason(argv, [line for line in lines if not line.startswith("tar: ")]))
            lines = [line for line in lines if line.startswith("tar: ")]
        elif code != 0 and silent:
            lines = ["%s failed (exit %d)" % (name, code)]
        for line in lines:
            (echoes if TAR_ECHO.fullmatch(line) else causes).append(line)
    if connections and not causes:
        connections[0] = connections[0][0].upper() + connections[0][1:]
    return "; ".join(causes + connections or echoes)


def pipe(first, second):
    """first | second, failing when either fails (bash -o pipefail)."""
    with tempfile.TemporaryFile() as err1, tempfile.TemporaryFile() as err2:
        producer = subprocess.Popen(first, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=err1)
        try:
            consumer = subprocess.Popen(second, stdin=producer.stdout, stdout=subprocess.DEVNULL, stderr=err2)
        except OSError:
            producer.kill()
            producer.wait()
            raise
        finally:
            producer.stdout.close()
        codes = (producer.wait(), consumer.wait())
        if codes == (0, 0):
            return
        ends = []
        for code, handle, argv in ((codes[0], err1, first), (codes[1], err2, second)):
            handle.seek(0)
            ends.append((argv, code, handle.read().decode("utf-8", "surrogateescape")))
        raise Failure(pipe_reason(ends))


def file_digest(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest().encode()


def fingerprint(directory, name):
    """One digest of a tree: names, types, permission bits, file contents and
    literal link targets. Inode numbers and readdir order do not count, so
    both ends of a move agree across operating systems."""
    root = os.path.join(directory, name)
    lines = []
    for path, st in walk(root):
        relative = path[len(root):]
        mode = b"" if stat.S_ISLNK(st.st_mode) else b"%o" % stat.S_IMODE(st.st_mode)
        if stat.S_ISLNK(st.st_mode):
            kind, data = b"link", os.readlink(path) + b"."
        elif stat.S_ISREG(st.st_mode):
            kind, data = b"file", file_digest(path)
            fork = path + b"/..namedfork/rsrc"
            try:
                if os.path.getsize(fork) > 0:
                    data += b":" + file_digest(fork)
            except OSError:
                pass
        elif stat.S_ISDIR(st.st_mode):
            kind, data = b"dir", b""
        else:
            raise Failure("File type changed during move")
        lines.append(hashlib.sha256(b"\0".join((relative, kind, mode, data)) + b"\0").hexdigest())
    lines.sort()
    return hashlib.sha256("".join(line + "\n" for line in lines).encode()).hexdigest().encode() + b"\n"


def detach(path, held, expected, parent):
    # A move without a confirmed identity passes just device and inode, and compares again itself.
    short = expected.count(":") == 1
    same = identity(path) == expected if short else matches(os.lstat(path), expected)
    if not same:
        raise Failure("Source changed during copy")
    check_volume(path, parent)
    os.rename(path, held)
    if not short and not matches(os.lstat(held), expected, moved=True):
        restore(held, parent, "Source changed during copy")
        raise Failure("Source changed during copy")


def check_file(path):
    if not (os.path.isfile(path) or os.path.islink(path)):
        raise Failure("Choose an existing file or symbolic link")


def snapshot(path):
    check_file(path)
    st = os.lstat(path)
    return b"%d:%d:%d:%d:%d" % (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def replace_commit(previous, payload, parent, name):
    dest = os.path.join(parent, name)
    if previous.count(b":") != 4:  # not a snapshot
        check_file(dest)
        confirm(os.lstat(dest), previous.decode())
    elif snapshot(dest) != previous:
        raise Failure("Destination changed during copy")
    if not (os.path.isfile(payload) or os.path.islink(payload)):
        raise Failure("Source type changed during copy")
    os.rename(payload, os.path.join(parent, os.path.basename(payload)))


def touch(path, parent):
    os.close(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o666))
    publish(path, parent)


def symlink(target, path, parent):
    os.symlink(target, path)
    publish(path, parent)


def remove(path, parent):
    present(path)
    check_volume(path, parent)
    delete_tree(path)


def partly(text, done):
    return Failure(text + (". Part of the folder is already deleted" if done else ""))


def remove_empty(name, beside, opened):
    """rmdir a name that still belongs to the folder that was opened there."""
    if not same_item(os.stat(name, dir_fd=beside, follow_symlinks=False), opened):
        raise Failure("Another item took this name during the deletion. It was left alone")
    os.rmdir(name, dir_fd=beside)


def clear(top):
    """Delete everything below the open folder top. Each folder is opened from
    the one above, never by its path, so nothing swapped in is ever entered.
    Only one folder stays open, however deep the tree is."""
    device = os.fstat(top).st_dev
    here, above, done = os.dup(top), [], 0

    def names(fd):
        with os.scandir(fd) as listing:
            return [os.fsencode(entry.name) for entry in listing]

    def failed(exc, name=b""):
        place = b"/".join([level[0] for level in above] + ([name] if name else []))
        text = str(exc) if isinstance(exc, Failure) else exc.strerror or str(exc)
        if place:
            text = "%s: %s" % (describe(place), text)
        return partly(text, done)

    name, left = b"", []
    try:
        left = names(here)
        while True:
            if left:
                name = left.pop()
                try:
                    seen = os.stat(name, dir_fd=here, follow_symlinks=False)
                    if not stat.S_ISDIR(seen.st_mode):
                        os.unlink(name, dir_fd=here)
                        done += 1
                        continue
                    child = os.open(name, FOLDER, dir_fd=here)
                except FileNotFoundError:
                    continue  # already gone
                try:
                    opened = os.fstat(child)
                    if opened.st_dev != device:
                        raise Failure("Tree contains a mount point")
                    if not same_item(opened, seen):
                        raise Failure("Another item took this name during the deletion. It was left alone")
                    inside = names(child)
                except BaseException:
                    os.close(child)
                    raise
                if not inside:
                    os.close(child)
                    remove_empty(name, here, opened)
                    done += 1
                    continue
                above.append((name, opened, os.fstat(here), left))
                os.close(here)
                here, left, name = child, inside, b""
            elif above:
                name, (folder, opened, parent, rest) = b"", above[-1]
                up = os.open(b"..", FOLDER, dir_fd=here)
                os.close(here)
                here = up
                if not same_item(os.fstat(here), parent):
                    raise Failure("Moved during the deletion")
                remove_empty(folder, here, opened)
                above.pop()
                left, done = rest, done + 1
            else:
                return done
    except (OSError, Failure) as exc:
        raise failed(exc, name)
    finally:
        os.close(here)


def delete_folder(name, beside, expected):
    """Delete the folder that was confirmed where it is. What a failure leaves
    is still under its own name."""
    top = os.open(name, FOLDER, dir_fd=beside)
    try:
        confirm(os.fstat(top), expected)
        done = clear(top)
        try:
            remove_empty(name, beside, os.fstat(top))
        except OSError as exc:
            raise partly(exc.strerror or str(exc), done)
        except Failure as exc:
            raise partly(str(exc), done)
    finally:
        os.close(top)


def delete_item(name, beside, parent, expected, stage):
    """Delete a file or link: move it aside, look again and only then delete.
    The private folder goes last. Without it and without the item, the
    deletion is complete, also when the reply was lost."""
    try:
        os.mkdir(stage, 0o700, dir_fd=beside)
    except OSError as exc:
        if exc.errno in (errno.ENOSPC, errno.EDQUOT):
            raise Failure("Nothing was deleted. Files needs a little free space for a safe deletion")
        raise
    held, aside = os.path.join(stage, name), False
    try:
        os.rename(name, held, src_dir_fd=beside, dst_dir_fd=beside)
        aside = True
        confirm(os.stat(held, dir_fd=beside, follow_symlinks=False), expected, moved=True)
        os.unlink(held, dir_fd=beside)
    except (OSError, Failure) as exc:
        if aside:
            why = "Changed since the question" if str(exc) == CHANGED else "Not deleted: " + str(
                fail_os(exc, name) if isinstance(exc, OSError) else exc)
            restore(held, parent, why, beside)
        os.rmdir(stage, dir_fd=beside)
        raise
    try:
        os.rmdir(stage, dir_fd=beside)
    except OSError:
        place = os.path.join(whereabouts(beside, parent), stage)
        raise Failure("Deleted. A private folder remains at " + describe(place))


def delete(path, parent, expected, stage):
    """Delete the item that was confirmed, or refuse and leave it alone."""
    present(path)
    check_volume(path, parent)
    name = os.path.basename(path)
    beside = os.open(parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        st = os.stat(name, dir_fd=beside, follow_symlinks=False)
        confirm(st, expected)
        if stat.S_ISDIR(st.st_mode):
            delete_folder(name, beside, expected)
        else:
            delete_item(name, beside, parent, expected, stage_name(stage))
    finally:
        os.close(beside)


def unlock(path):
    """Make every directory of a private tree writable so it can be removed.
    Only directory modes change, never a hard-linked file's."""
    for found, st in walk(path):
        if stat.S_ISDIR(st.st_mode):
            os.chmod(found, stat.S_IMODE(st.st_mode) | 0o700)


def discard(path, parent):
    check_volume(path, parent)
    unlock(path)
    delete_tree(path)


SFTP_SERVERS = (b"/usr/lib/openssh/sftp-server", b"/usr/libexec/openssh/sftp-server", b"/usr/lib/ssh/sftp-server")


def chmod_sftp(parent, name, mode):
    """OpenSSH's lsetstat changes an entry without following or entering it."""
    if b"\r" in name or b"\n" in name:
        raise Failure("Cannot safely set permissions on this entry with the host's chmod")
    literal = name.replace(b"\\", b"\\\\").replace(b'"', b'\\"')
    batch = b"chmod -h " + mode + b' "./' + literal + b'"\n'
    for server in SFTP_SERVERS:
        if os.access(server, os.X_OK):
            done = subprocess.run(["sftp", "-D", server, "-b", "-"], input=batch, cwd=parent,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            if done.returncode != 0:
                raise Failure(done.stderr.decode("utf-8", "replace").strip() or "sftp failed")
            return
    raise Failure("No no-follow chmod or local OpenSSH SFTP server is available for this entry")


def chmod(path, mode, parent, expected=None):
    """Set exact permission bits on the selected inode, never through a link,
    even if somebody replaces the name meanwhile."""
    present(path)
    st = os.lstat(path)
    confirm(st, expected)
    if stat.S_ISLNK(st.st_mode):
        raise Failure("Cannot change permissions on a symbolic link")
    bits = int(mode, 8)
    selected = (st.st_dev, st.st_ino)

    def same(other):
        return (other.st_dev, other.st_ino) == selected and not stat.S_ISLNK(other.st_mode)

    if os.chmod in os.supports_follow_symlinks:
        os.chmod(path, bits, follow_symlinks=False)
        return
    o_path = getattr(os, "O_PATH", 0)
    if o_path and os.path.isdir("/proc/self/fd"):
        # An O_PATH descriptor pins the inode without reading it, so a locked
        # file or directory works; /proc names that inode for chmod.
        fd = os.open(path, o_path | os.O_NOFOLLOW)
        try:
            if not same(os.fstat(fd)):
                raise Failure("File changed before setting permissions")
            confirm(os.fstat(fd), expected)
            os.chmod("/proc/self/fd/%d" % fd, bits)
        finally:
            os.close(fd)
        return
    if stat.S_ISDIR(st.st_mode):
        try:
            os.chdir(path)
        except OSError:
            return chmod_sftp(parent, os.path.basename(path), mode.encode())
        if not same(os.lstat(b".")):
            raise Failure("Directory changed")
        os.chmod(b".", bits)
        return
    hold = tempfile.mkdtemp(prefix=".rex-files.", dir=parent)
    item = os.path.join(os.fsencode(hold), b"item")
    try:
        try:
            os.link(path, item, follow_symlinks=False)
        except OSError:
            return chmod_sftp(parent, os.path.basename(path), mode.encode())
        if not same(os.lstat(item)):
            raise Failure("File changed before setting permissions")
        os.chmod(item, bits)
    finally:
        if lexists(item):
            os.unlink(item)
        os.rmdir(hold)


def main(args):
    """files op <step> <args…>; replies on stdout, failures raise."""
    global MOUNTINFO
    while args and args[0].startswith("--mountinfo="):
        MOUNTINFO = args[0].split("=", 1)[1]
        args = args[1:]
    step, rest = args[0], args[1:]
    p = [b(arg) for arg in rest]
    reply = b""

    def expected(index):
        return rest[index] if len(rest) > index else None
    try:
        if step == "temp":
            reply = temp(p[0], p[1], rest[2] == "new", p[3] if len(p) > 3 else None)
        elif step == "identify":
            reply = identify(p)
        elif step == "inspect":
            reply = inspect(p[0], p[1], p[2], rest[3:4] == ["volume"], expected(4))
        elif step == "check-types":
            check_types(p[0])
        elif step == "same-device":
            reply = same_device(p[0], p[1])
        elif step == "rename-publish":
            reply = rename_publish(*p[:6], expected=expected(6))
        elif step == "publish":
            publish(p[0], p[1])
        elif step == "fingerprint":
            reply = fingerprint(p[0], p[1])
        elif step == "detach":
            detach(p[0], p[1], rest[2], p[3])
        elif step == "identity":
            reply = identity(p[0]).encode() + b"\n"
        elif step == "check-file":
            check_file(p[0])
        elif step == "snapshot":
            reply = snapshot(p[0]) + b"\n"
        elif step == "shared":
            reply = b"shared\n" if os.path.isdir(p[0]) else b""
        elif step == "replace-commit":
            replace_commit(p[0], p[1], p[2], p[3])
        elif step == "touch":
            touch(p[0], p[1])
        elif step == "symlink":
            symlink(p[0], p[1], p[2])
        elif step == "chmod":
            if not re.fullmatch(r"[0-7]{3,4}", rest[1]):
                raise Failure("Enter three or four octal digits (0–7)")
            chmod(p[0], rest[1], p[2], expected(3))
        elif step == "delete":
            delete(p[0], p[1], rest[2], p[3])
        elif step == "remove":
            remove(p[0], p[1])
        elif step == "discard":
            discard(p[0], p[1])
        elif step == "unlock":
            unlock(p[0])
        elif step == "tar-pack":
            argv = pack_argv(rest[0], rest[1])
            os.execvp(argv[0], argv)
        elif step == "tar-unpack":
            argv = unpack_argv(rest[0])
            os.execvp(argv[0], argv)
        elif step == "copy-local":
            # Both ends on this host: tar | tar here, as one request.
            pipe(pack_argv(rest[0], rest[1]), unpack_argv(rest[2]))
        elif step == "pipe":
            # pipe <n> <first argv (n words)> <second argv>: joins two hosts'
            # backends from the machine that reaches both.
            count = int(rest[0])
            pipe(rest[1:1 + count], rest[1 + count:])
        else:
            raise Failure("Unknown files op: " + step)
    except OSError as exc:
        raise fail_os(exc)
    out().write(reply)
    return 0
