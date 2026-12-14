"""File operations for operations.lua: each step of a copy, move, replace or
remove runs here, on the host that owns the path. operations.lua orchestrates
the steps across hosts and decides what to roll back.

Paths are bytes end to end. Nothing follows a symbolic link unless a step
says so: a link is copied, moved, hashed and removed as itself.
"""
import hashlib
import os
import platform
import re
import secrets
import stat
import string
import subprocess
import tempfile

from .common import Failure, fail_os, out

ALPHABET = string.ascii_letters + string.digits
# Tests point this at a model of the mount table (files op --mountinfo=<path> …).
MOUNTINFO = "/proc/self/mountinfo"


def b(path):
    return os.fsencode(path)


def lexists(path):
    return os.path.lexists(path)


def identity(path):
    st = os.lstat(path)
    return "%d:%d" % (st.st_dev, st.st_ino)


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


def publish(payload, parent):
    """Give payload its final name in parent without replacing anything there.
    Prefer an exclusive hard link; volumes such as exFAT have none and fall
    back to a checked rename. A directory reserves its name with mkdir."""
    dest = os.path.join(parent, os.path.basename(payload))
    try:
        st = os.lstat(payload)
    except FileNotFoundError:
        st = None
    if st is not None and not stat.S_ISDIR(st.st_mode):
        try:
            os.link(payload, dest, follow_symlinks=False)
            return
        except OSError:
            pass
        if lexists(dest):
            raise Failure("Destination already exists")
        os.rename(payload, dest)
    elif st is not None:
        os.mkdir(dest, 0o700)
        try:
            os.rename(payload, dest)
        except OSError:
            os.rmdir(dest)
            raise
    else:
        raise Failure("Missing or unsupported transfer payload")


def temp(parent, name, refuse_existing):
    """A private staging directory beside the destination; prints its name."""
    if refuse_existing and lexists(os.path.join(parent, name)):
        raise Failure("Destination already exists")
    for _ in range(100):
        stage = b".rex-files." + "".join(secrets.choice(ALPHABET) for _ in range(10)).encode()
        try:
            os.mkdir(os.path.join(parent, stage), 0o700)
        except FileExistsError:
            continue
        return stage + b"\n"
    raise Failure("Cannot create a staging directory")


def inspect(path, marker, parent, volume):
    present(path)
    if volume:
        check_volume(path, parent)
    for found, _ in walk(path):
        if os.path.basename(found) == marker:
            raise Failure("Source contains the destination directory")
    return identity(path).encode() + b"\n"


def same_device(first, second):
    return b"yes\n" if os.lstat(first).st_dev == os.lstat(second).st_dev else b"no\n"


def rename_publish(src, parent, stage, src_name, dst_name, src_parent):
    """A same-volume move keeps the original inode. If its new name is taken,
    put it back; if that fails too, it stays in the private stage."""
    os.mkdir(os.path.join(stage, b"out"))
    os.mkdir(os.path.join(stage, b"back"))
    target = os.path.join(stage, b"out", dst_name)
    os.rename(src, target)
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
        messages = []
        for code, handle, argv in ((codes[0], err1, first), (codes[1], err2, second)):
            handle.seek(0)
            text = handle.read().decode("utf-8", "replace").strip()
            if code != 0 or text:
                messages.append(text or "%s failed (exit %d)" % (os.path.basename(argv[0]), code))
        raise Failure("\n".join(messages))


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
    if identity(path) != expected:
        raise Failure("Source changed during copy")
    check_volume(path, parent)
    os.rename(path, held)


def check_file(path):
    if not (os.path.isfile(path) or os.path.islink(path)):
        raise Failure("Choose an existing file or symbolic link")


def snapshot(path):
    check_file(path)
    st = os.lstat(path)
    return b"%d:%d:%d:%d:%d" % (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def replace_commit(previous, payload, parent, name):
    if snapshot(os.path.join(parent, name)) != previous:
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


def chmod(path, mode, parent):
    """Set exact permission bits on the selected inode, never through a link,
    even if somebody replaces the name meanwhile."""
    present(path)
    st = os.lstat(path)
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
    try:
        if step == "temp":
            reply = temp(p[0], p[1], rest[2] == "new")
        elif step == "inspect":
            reply = inspect(p[0], p[1], p[2], rest[3:4] == ["volume"])
        elif step == "check-types":
            check_types(p[0])
        elif step == "same-device":
            reply = same_device(p[0], p[1])
        elif step == "rename-publish":
            reply = rename_publish(*p[:6])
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
            chmod(p[0], rest[1], p[2])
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
