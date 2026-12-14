"""Zero-setup master discovery for cross-host Tasks boards.

One host is the master. It carries a private marker,
${XDG_STATE_HOME:-~/.local/state}/rex/tasks/master.json, written once by
mark_master(). Every other host probes the ssh:// hosts in its own Rex host
list for that marker and caches the answer, so nobody writes host names into
shared files or routes by hand.
"""
import os
import re
import time

from . import jsonx, system

TTL, MISS_TTL, PROBE_TIMEOUT, BUDGET = 3600, 1800, 5, 2.5
MARKER_SCRIPT = 'cat "${XDG_STATE_HOME:-$HOME/.local/state}/rex/tasks/master.json" 2>/dev/null'


def state_dir():
    return (os.environ.get("XDG_STATE_HOME") or os.environ["HOME"] + "/.local/state") + "/rex/tasks"


def marker_path():
    return state_dir() + "/master.json"


def route_path():
    return state_dir() + "/route.json"


def decode(text):
    try:
        value = jsonx.decode(text or b"")
    except (jsonx.Error, ValueError):
        return None
    return value if isinstance(value, dict) else None


def _remove(path):
    try:
        os.remove(path)
    except OSError:
        pass


def mark_master(on=True):
    """Marks this host as the master, or clears the mark with on=False."""
    if on is False:
        _remove(marker_path())
        _remove(route_path())
        return {"master": False}
    system.mkdir(state_dir())
    host = re.match(r"[^.\s]*", system.hostname() or "localhost").group() or "localhost"
    marker = {"master": True, "host": host, "since": system.utc_seconds()}
    system.atomic(marker_path(), jsonx.encode(marker))
    _remove(route_path())
    return marker


def is_marked():
    marker = decode(system.read(marker_path()))
    return bool(marker) and marker.get("master") is True


def ssh_destination(endpoint):
    """"ssh://user@host/…" to "user@host"; with a port it stays ssh://user@host:port."""
    if not isinstance(endpoint, str):
        return None
    match = re.match(r"ssh://([^/]+)", endpoint)
    if not match or not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.@:\[\]\-]*", match.group(1)):
        return None
    rest = match.group(1)
    if ":" in rest or "[" in rest:
        return "ssh://" + rest
    return rest


def candidates(listing=None):
    """The ssh:// hosts in this machine's Rex host list: [{label, dest}]."""
    if listing is None:
        listing, _ = system.run(["rex", "hosts", "list", "--json"], None, 10)
    data = decode(listing) or {}
    found, seen = [], set()
    for entry in data.get("hosts") or []:
        host = entry.get("host") or entry if isinstance(entry, dict) else {}
        for endpoint in host.get("endpoints") or []:
            dest = ssh_destination(endpoint)
            if dest and dest not in seen:
                seen.add(dest)
                found.append({"label": host.get("label") or dest, "dest": dest})
    return found


def probe(dest):
    out, _ = system.run(["ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=%d" % PROBE_TIMEOUT,
                         "-o", "StrictHostKeyChecking=yes", "--", dest, MARKER_SCRIPT], None, PROBE_TIMEOUT + 5)
    marker = decode(out)
    return marker if marker and marker.get("master") is True else None


def probe_all(found):
    """The destinations among found that carry the marker, within BUDGET seconds."""
    if not found:
        return set()
    jobs = [(["ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=2", "-o", "StrictHostKeyChecking=yes",
              "--", candidate["dest"], MARKER_SCRIPT], None, BUDGET) for candidate in found]
    hits = set()
    for candidate, (ok, _, out, _) in zip(found, system.run_all(jobs)):
        if ok and (b'"master":true' in out or b'"master": true' in out):
            hits.add(candidate["dest"])
    return hits


def fingerprint(found):
    return ",".join(sorted(c["label"] + "=" + c["dest"] for c in found))


def refresh(now=None, found=None):
    """Probes now and caches the answer. Several marked hosts: the first label
    in sort order wins and conflict lists them all."""
    now = int(time.time()) if now is None else now
    found = candidates() if found is None else found
    hits = probe_all(found)
    marked = sorted((c for c in found if c["dest"] in hits), key=lambda c: c["label"])
    result = reason = None
    if marked:
        result = {"dest": marked[0]["dest"], "label": marked[0]["label"], "via": "hosts"}
        if len(marked) > 1:
            result["conflict"] = [c["label"] for c in marked]
    else:
        reason = "No Rex host carries the Tasks master marker"
    try:
        system.mkdir(state_dir())
        cache = {"checked": now, "hosts": fingerprint(found)}
        if result:
            cache["master"] = result
        if reason:
            cache["none"] = reason
        system.atomic(route_path(), jsonx.encode(cache))
    except OSError:
        pass
    return result, reason


def refresh_later():
    """Refreshes the cache in a detached process, so the caller never waits."""
    from .reminders import entry
    system.detach(entry() + ["tasks", "--refresh-master"])


def discover_master(now=None):
    """({dest, label, via[, conflict]}, None) for the master, or (None, reason).
    A cached master answers at once and is refreshed in the background after
    TTL; a miss is cached until MISS_TTL or the host list changes."""
    now = int(time.time()) if now is None else now
    if is_marked():
        return {"dest": "self", "label": "this host", "via": "marker"}, None
    cached = decode(system.read(route_path()))
    if cached and isinstance(cached.get("checked"), (int, float)) and not isinstance(cached.get("checked"), bool):
        age = now - cached["checked"]
        if cached.get("master"):
            if age >= TTL:
                refresh_later()
            return cached["master"], None
        if cached.get("none") and age < MISS_TTL:
            found = candidates()
            if fingerprint(found) == cached.get("hosts"):
                return None, cached["none"]
            return refresh(now, found)
    return refresh(now)


def forget():
    _remove(route_path())


def reprobe(now=None):
    """After forwarding to the cached master fails: forget it and probe again."""
    forget()
    return discover_master(now)[0]
