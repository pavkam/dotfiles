"""Processes and files for the store: commands run from argument lists, never
through a shell; files are replaced atomically; locks are flock(2), the same
lock flock(1) and lockf(1) take, so older clients share a board safely."""
import contextlib
import errno
import fcntl
import hashlib
import os
import re
import shutil
import socket
import subprocess
import tempfile
import time


class CommandError(Exception):
    pass


def read(path):
    try:
        with open(path, "rb") as handle:
            return handle.read()
    except FileNotFoundError:
        return None
    except IsADirectoryError:
        return None


def read_text(path):
    data = read(path)
    return None if data is None else data.decode("utf-8")


def _message(result, argv):
    text = (result.stderr or b"").decode("utf-8", "replace").rstrip()
    return text or "Command failed (%s): %s" % (result.returncode, argv[0])


def run_result(argv, data=None, timeout=None):
    """(ok, code, stdout, stderr) for argv; a timeout ends its process group."""
    if isinstance(data, str):
        data = data.encode("utf-8")
    try:
        process = subprocess.Popen(argv, stdin=subprocess.PIPE if data is not None else subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    except OSError as error:
        return False, 127, b"", str(error).encode()
    try:
        out, err = process.communicate(data, timeout=timeout)
    except subprocess.TimeoutExpired:
        _kill(process)
        out, err = process.communicate()
        return False, None, out, (err or b"") + b"\nTimed out"
    return process.returncode == 0, process.returncode, out, err


def _kill(process):
    for sig in (15, 9):
        try:
            os.killpg(process.pid, sig)
        except OSError:
            pass
        try:
            process.wait(timeout=1)
            return
        except subprocess.TimeoutExpired:
            continue


def run(argv, data=None, timeout=None):
    """stdout text of argv, or (None, message)."""
    ok, code, out, err = run_result(argv, data, timeout)
    if not ok:
        text = err.decode("utf-8", "replace").rstrip()
        return None, text or "Command failed (%s): %s" % (code, argv[0])
    return out.decode("utf-8", "replace"), None


def run_all(items):
    """Several commands at once: items are (argv, data, timeout). Results in order."""
    started = []
    for argv, data, timeout in items:
        try:
            process = subprocess.Popen(argv, stdin=subprocess.PIPE if data is not None else subprocess.DEVNULL,
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
        except OSError:
            process = None
        started.append((process, data, timeout))
    results = []
    begun = time.monotonic()
    for process, data, timeout in started:
        if process is None:
            results.append((False, 127, b"", b""))
            continue
        remaining = None if timeout is None else max(0.01, timeout - (time.monotonic() - begun))
        try:
            out, err = process.communicate(data.encode() if isinstance(data, str) else data, timeout=remaining)
            results.append((process.returncode == 0, process.returncode, out, err))
        except subprocess.TimeoutExpired:
            _kill(process)
            process.communicate()
            results.append((False, None, b"", b"Timed out"))
    return results


def detach(argv, umask=0o077):
    """Starts argv in its own session, detached from this process."""
    previous = os.umask(umask)
    try:
        subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         start_new_session=True, close_fds=True)
    finally:
        os.umask(previous)
    return True


def hostname():
    return socket.gethostname()


def sysname():
    return os.uname().sysname


def lstat(path):
    try:
        return os.lstat(path)
    except OSError:
        return None


def which(name):
    return shutil.which(name)


def is_dir(path):
    return os.path.isdir(path)


def is_link(path):
    return os.path.islink(path)


def mkdir(path, mode=0o777):
    os.makedirs(path, mode=mode, exist_ok=True)
    return True


def file_digest(path):
    data = read(path)
    if data is None:
        return None
    return hashlib.sha256(data).hexdigest()


def sha256(text):
    if isinstance(text, str):
        text = text.encode("utf-8")
    return hashlib.sha256(text).hexdigest()


def wait_change(directory, seconds):
    """Blocks until something in directory changes or seconds pass, with one
    inotifywait process. False without waiting when it is unavailable."""
    if seconds < 1 or not which("inotifywait"):
        return False
    run_result(["inotifywait", "-qq", "-t", str(int(seconds)), "-e", "close_write", "-e", "moved_to",
                "-e", "create", "-e", "delete", "--", directory], timeout=seconds + 5)
    return True


def atomic(path, data):
    """Replaces path with data: a flushed temporary file beside it renamed over
    it, then the directory flushed, so a crash leaves the old or new copy."""
    if isinstance(data, str):
        data = data.encode("utf-8")
    directory = os.path.dirname(path)
    if not directory:
        raise ValueError("Expected a file path")
    try:
        fd, temporary = tempfile.mkstemp(prefix=".write-", dir=directory)
    except OSError as error:
        raise OSError("Cannot create a temporary file in %s: %s" % (directory, error.strerror))
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.rename(temporary, path)
        fsync(directory)
    except BaseException:
        with contextlib.suppress(OSError):
            os.remove(temporary)
        raise


def fsync(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)
    return True


def realpath(path):
    try:
        resolved = os.path.realpath(path, strict=True)
    except TypeError:  # Python before 3.10
        if not os.path.exists(path):
            return None
        resolved = os.path.realpath(path)
    except OSError:
        return None
    return resolved


def listdir(directory):
    return os.listdir(directory)


@contextlib.contextmanager
def locked(path, wait=12):
    """An exclusive flock(2) on path (created owner-only), waiting up to wait seconds."""
    previous = os.umask(0o077)
    try:
        fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    finally:
        os.umask(previous)
    try:
        deadline = time.monotonic() + wait
        pause = 0.005
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except OSError as error:
                if error.errno not in (errno.EWOULDBLOCK, errno.EAGAIN, errno.EACCES):
                    raise
                if time.monotonic() >= deadline:
                    raise RuntimeError("Could not acquire Tasks lock: " + path)
                time.sleep(pause)
                pause = min(0.1, pause * 2)
        yield
    finally:
        os.close(fd)


def lock(path, fn, wait=12):
    with locked(path, wait):
        return fn()


def expand(path):
    if path == "~" or path.startswith("~/"):
        return os.environ["HOME"] + path[1:]
    return path


_UUID = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")


def uuid(text):
    return isinstance(text, str) and _UUID.fullmatch(text) is not None


def block(value):
    return isinstance(value, str) and value.startswith("block:") and uuid(value[6:])


def utc_stamp():
    """The wall clock cut to milliseconds: 2024-01-02T03:04:05.678Z."""
    now = time.time_ns()
    seconds, nanos = divmod(now, 1_000_000_000)
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(seconds)) + ".%03dZ" % (nanos // 1_000_000)


def utc_seconds():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
