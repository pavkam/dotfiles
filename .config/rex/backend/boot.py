# Runs a shipped Rex backend on this machine. Sent as python3 -c with every
# remote request: python3 -c <this> <sha> <plugin> <args…> runs
# ~/.cache/rex/backend/<sha>.pyz, or exits 75 so the caller uploads it with
# python3 -c <this> <sha> --install (base64 on stdin, SHA checked).
# python3 -c <this> <sha> --check exits 0 when the blob is here, else 75.
import base64, hashlib, os, sys, time
sha = sys.argv[1]
home = os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache")
folder = os.path.join(home, "rex", "backend")
blob = os.path.join(folder, sha + ".pyz")
if sys.argv[2:3] == ["--install"]:
    data = base64.b64decode(sys.stdin.buffer.read())
    if hashlib.sha256(data).hexdigest() != sha:
        sys.exit("Rex backend upload does not match its SHA-256")
    os.makedirs(folder, mode=0o700, exist_ok=True)
    temporary = "%s.%d.tmp" % (blob, os.getpid())
    with open(temporary, "wb") as handle:
        handle.write(data)
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(temporary, blob)
    for name in os.listdir(folder):
        old = os.path.join(folder, name)
        if name.endswith(".pyz") and old != blob and time.time() - os.path.getmtime(old) > 30 * 86400:
            os.remove(old)
    sys.exit(0)
if not os.path.isfile(blob):
    sys.stderr.write("rex-backend-missing\n")
    sys.exit(75)
if sys.argv[2:3] == ["--check"]:
    sys.exit(0)
os.execv(sys.executable, [sys.executable, blob] + sys.argv[2:])
