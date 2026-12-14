"""Build the Rex backend zipapp for shipping: a reproducible archive named by
its SHA-256, plus a base64 copy for uploads.

    python3 build.py [--out DIR]   → prints "<sha> <path to .b64>"

The same sources always give the same SHA, so a host that already has it
never receives it again. Default DIR: $XDG_CACHE_HOME/rex/backend.
"""
import base64
import hashlib
import io
import os
import sys
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))


def sources():
    yield "__main__.py"
    # A shipped backend ships itself onward (a Tasks request to the master).
    yield "boot.py"
    for root, dirs, files in os.walk(os.path.join(HERE, "rexbackend")):
        dirs[:] = sorted(d for d in dirs if d != "__pycache__")
        for name in sorted(files):
            if name.endswith(".py"):
                yield os.path.relpath(os.path.join(root, name), HERE)


def archive():
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", zipfile.ZIP_DEFLATED) as zipped:
        for name in sorted(sources()):
            info = zipfile.ZipInfo(name.replace(os.sep, "/"), date_time=(1980, 1, 1, 0, 0, 0))
            info.external_attr = 0o644 << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            with open(os.path.join(HERE, name), "rb") as handle:
                zipped.writestr(info, handle.read())
    return buffer.getvalue()


def main(argv):
    out = argv[argv.index("--out") + 1] if "--out" in argv else os.path.join(
        os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache"), "rex", "backend")
    data = archive()
    sha = hashlib.sha256(data).hexdigest()
    os.makedirs(out, mode=0o700, exist_ok=True)
    encoded = os.path.join(out, sha + ".b64")
    if not os.path.isfile(encoded):
        with open(os.path.join(out, sha + ".pyz"), "wb") as handle:
            handle.write(data)
        temporary = "%s.%d.tmp" % (encoded, os.getpid())
        with open(temporary, "wb") as handle:
            handle.write(base64.b64encode(data))
        os.replace(temporary, encoded)
    print(sha, encoded)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
