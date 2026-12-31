"""Browser: the Rex URL picker's address history, listeners and tunnels.

  browser <add|pin|unpin|remove|clear|search|list|normalize|address|stamp>   value on stdin, JSON reply
  browser listening [<ports from the last scan>]               servers listening here (text)
  browser close-tunnel <local port> <argv…>                    runs argv once no browser tab
                                                               shows localhost:<local port>
"""

from contextlib import closing
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import socket
import sqlite3
import subprocess
import sys
import time
from urllib.parse import urlsplit


def normalize(value):
    value = value.strip()
    if not value or re.search(r"[\s\x00-\x1f\x7f\\]", value):
        raise ValueError("Enter a web address without spaces")
    if value.isascii() and value.isdigit():
        value = "localhost:" + value
    explicit = re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*://", value)
    parts = urlsplit(value if explicit else "//" + value)
    if parts.username is not None:
        raise ValueError("Remove credentials from the URL")
    host = parts.hostname
    if not host or parts.scheme not in ("", "http", "https") or parts.netloc.endswith(":"):
        raise ValueError("Enter an HTTP or HTTPS address")
    if parts.port == 0:
        raise ValueError("Enter a port from 1 to 65535")
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        if not re.fullmatch(r"[\w.-]+", host) or host.startswith((".", "-")) or ".." in host:
            raise ValueError("Check the hostname") from None
        local = host == "localhost" or host.endswith((".localhost", ".local"))
    else:
        local = address.is_loopback or address.is_private
        if address.version == 6:
            host = "[" + host + "]"
    scheme = parts.scheme or ("http" if local else "https")
    netloc = host + (f":{parts.port}" if parts.port else "")
    return parts._replace(scheme=scheme, netloc=netloc).geturl()


def means_this_machine(host):
    """Whether the browser would open the host on the machine it runs on, however it is written."""
    host = host.lower().rstrip(".")
    if host == "localhost" or host.endswith(".localhost"):
        return True
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        try:
            # Browsers also read 0, 127.1 and 0x7f000001 as IPv4 addresses.
            address = ipaddress.IPv4Address(socket.inet_aton(host))
        except OSError:
            return False
    address = getattr(address, "ipv4_mapped", None) or address
    return address.is_loopback or address.is_unspecified


def address(value):
    url = normalize(value)
    return {"url": url, "this_machine": means_this_machine(urlsplit(url).hostname)}


def history(path, operation, value=""):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with closing(sqlite3.connect(path, timeout=2)) as db, db:
        db.execute("PRAGMA secure_delete = ON")
        db.execute("CREATE TABLE IF NOT EXISTS urls (url TEXT UNIQUE, pinned INTEGER DEFAULT 0)")
        if operation == "add":
            url = urlsplit(normalize(value))._replace(query="", fragment="").geturl()
            # Row IDs preserve recency even when two panes submit in the same second.
            db.execute("""INSERT OR REPLACE INTO urls (url, pinned)
                          VALUES (?, COALESCE((SELECT pinned FROM urls WHERE url = ?), 0))""", (url, url))
        elif operation in ("pin", "unpin"):
            # The wanted state, so a repeat after a lost reply changes nothing.
            db.execute("UPDATE urls SET pinned = ? WHERE url = ?", (operation == "pin", value))
        elif operation == "remove":
            db.execute("DELETE FROM urls WHERE url = ?", (value,))
        elif operation == "clear":
            db.execute("DELETE FROM urls WHERE pinned = 0")
        elif operation == "search":
            rows = db.execute("""SELECT url, pinned FROM urls WHERE instr(lower(url), lower(?)) > 0
                                 ORDER BY pinned DESC, rowid DESC""", (value,))
            return {"items": [{"url": url, "pinned": bool(pin)} for url, pin in rows]}
        elif operation != "list":
            raise ValueError("Unknown history operation")
        if operation in ("add", "pin", "unpin"):
            db.execute("""DELETE FROM urls WHERE rowid IN
                          (SELECT rowid FROM urls WHERE pinned = 0 ORDER BY rowid DESC LIMIT -1 OFFSET 50)""")
        return [{"url": url, "pinned": bool(pin)} for url, pin in
                db.execute("SELECT url, pinned FROM urls ORDER BY pinned DESC, rowid DESC")]


def stamp(path):
    """The store's mtime and size: a cheap change check for open pickers, without SQLite."""
    try:
        info = path.stat()
    except FileNotFoundError:
        return {"mtime": 0, "size": 0}
    return {"mtime": info.st_mtime_ns, "size": info.st_size}


def run(argv):
    return subprocess.run(argv, capture_output=True, text=True, timeout=6, env=dict(os.environ, LC_ALL="C"))


def output(argv):
    try:
        return run(argv).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def sockets(argv):
    """What the tool lists. An empty answer means that nothing listens, so a failure is an error."""
    try:
        done = run(argv)
    except subprocess.TimeoutExpired:
        raise ValueError(f"{argv[0]} did not answer in time") from None
    problem = done.stderr.strip()
    # lsof also exits with 1 when it finds nothing.
    if done.returncode and (problem or argv[0] != "lsof"):
        raise ValueError(f"{argv[0]}: {problem.splitlines()[0] if problem else f'exit {done.returncode}'}")
    return done.stdout


def listening(last):
    """ss (Linux) or lsof (macOS) output for the picker's parser, in sections.

    A cheap pass first: when the listening ports match the last scan's, it
    answers @@same and skips the owner lookup."""
    if shutil.which("ss"):
        plain = sockets(["ss", "-H", "-ltn"])
        found = [line.split() for line in plain.splitlines()]
        ports = "".join(fields[3] + " " for fields in sorted(found, key=lambda f: f[3:4]) if len(fields) > 3)
        if last and ports == last:
            return "@@same\n"
        # Without the owners the ports are still worth showing.
        owners = (output(["ss", "-H", "-ltnp"]) or plain).rstrip("\n")
        parts = ["@@ports " + ports, "@@ss", owners]
        # Thread names ("MainThread") hide the program: list each owner's command line too.
        pids = sorted(set(re.findall(r"pid=(\d+)", owners)), key=int)
        if pids:
            parts += ["@@ps", output(["ps", "-o", "pid=,args=", "-p", ",".join(pids)]).rstrip("\n")]
        return "\n".join(parts) + "\n"
    if shutil.which("lsof"):
        return "@@lsof\n" + sockets(["lsof", "-nP", "-w", "+c", "0", "-iTCP", "-sTCP:LISTEN", "-F0pcn"])
    raise ValueError("ss or lsof is not installed")


def tab_open(port):
    """Whether a browser tab shows localhost:<port>. None without a real answer."""
    try:
        done = run(["terminal-browser", "ls", "--json"])
    except (OSError, subprocess.SubprocessError):
        return None
    return None if done.returncode else re.search(rf"localhost:{int(port)}(?!\d)", done.stdout) is not None


def close_tunnel(port, argv):
    time.sleep(30)
    failures = 0
    while True:
        shown = tab_open(port)
        failures = failures + 1 if shown is None else 0
        # A forward in use outlives a failed look. Without any browser it goes after a minute.
        if shown is False or failures == 6:
            break
        time.sleep(10)
    os.execvp(argv[0], argv)


def main(args):
    if args[:1] == ["listening"]:
        try:
            sys.stdout.write(listening(args[1] if len(args) > 1 else ""))
        except (ValueError, OSError) as exc:
            sys.stderr.write(str(exc) + "\n")
            return 1
        return 0
    if args[:1] == ["close-tunnel"] and len(args) > 2:
        close_tunnel(args[1], args[2:])
        return 0
    os.umask(0o077)
    if len(args) != 1:
        sys.stderr.write("Usage: browser <operation>\n")
        return 2
    op = args[0]
    text = sys.stdin.read()
    try:
        state = Path(os.getenv("XDG_STATE_HOME") or Path.home() / ".local/state")
        store = state / "rex/browser.sqlite3"
        if op == "stamp":
            result = stamp(store)
        else:
            plain = {"normalize": normalize, "address": address}.get(op)
            result = plain(text) if plain else history(store, op, text)
        print(json.dumps(result))
    except (ValueError, OSError, sqlite3.Error) as exc:
        sys.stderr.write(str(exc) + "\n")
        return 1
    return 0
