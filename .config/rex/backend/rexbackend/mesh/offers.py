"""What computers offer (docs/mesh-interfaces.md): this computer's catalog, and what the others publish.

The catalog of this computer is read from config.yaml and the schemas of its tools, and again whenever one changed. It
is announced to the mesh with a revision, and every computer keeps the announcements it hears: the registry. Nothing
here runs a method. A call is a message, and calls.py sends and serves it.
"""
import asyncio
import calendar
import json
import logging
import re
import time

from . import UNKNOWN, MeshError, Refused, Unreachable, text
from . import interfaces, notice
from .interfaces import Catalog, caller_key

# The most that a computer may publish to the mesh, and the most that one announcement holds.
MAX_CATALOG = 512 * 1024
ANNOUNCEMENT = 256 * 1024
RETRY = 5
DURATION = re.compile(r"(\d+(?:\.\d+)?)([smhd])")
UNITS = {"s": 1, "m": 60, "h": 3600, "d": 86400}
ABSENT = "That computer does not offer interfaces yet. It runs an older Mesh."


def read_summary(value):
    """What another computer says it offers in its machine sample: names, descriptions and counts, bounded."""
    found = []
    for item in value if isinstance(value, list) else ():
        if len(found) == interfaces.MAX_ENTRIES:
            break
        try:
            methods = item["methods"]
            if isinstance(methods, bool) or not isinstance(methods, int) or not 0 <= methods <= interfaces.MAX_METHODS:
                continue
            if not isinstance(item["name"], str) or not interfaces.NAME.fullmatch(item["name"]):
                continue
            found.append({"name": item["name"], "description": text(item.get("description", ""), "description", 256, empty=True),
                          "methods": methods})
        except (MeshError, KeyError, TypeError, AttributeError):
            continue
    return found


def read_catalog(reply):
    """The interfaces that a computer published, checked before they reach an agent or a screen."""
    items = reply.get("interfaces") if isinstance(reply, dict) else None
    if not isinstance(items, list) or len(json.dumps(items)) > MAX_CATALOG:
        raise MeshError("That computer sent an invalid catalog.")
    found = []
    for item in items[:interfaces.MAX_ENTRIES]:
        if not isinstance(item, dict) or not isinstance(item.get("name"), str) or not interfaces.NAME.fullmatch(item["name"]):
            continue
        methods = [m for m in item.get("methods", ())[:interfaces.MAX_METHODS]
                   if isinstance(m, dict) and isinstance(m.get("name"), str) and interfaces.NAME.fullmatch(m["name"])] \
            if isinstance(item.get("methods"), list) else []
        try:
            description = text(item.get("description", ""), "description", 256, empty=True)
        except MeshError:
            description = ""
        found.append({**item, "description": description, "methods": methods})
    return found


def announcement(value):
    """What a computer announces about its interfaces: a revision and the complete list, at most 256 KiB. The revision
    only grows, so a newer announcement replaces an older one and a late or repeated one changes nothing."""
    revision = value.get("revision") if isinstance(value, dict) else None
    if isinstance(revision, bool) or not isinstance(revision, int) or not 1 <= revision < 2 ** 53:
        raise MeshError("Invalid revision of the interfaces.")
    items = read_catalog(value)
    size = len(json.dumps(items, ensure_ascii=False, allow_nan=False))
    if size > ANNOUNCEMENT:
        raise MeshError("The interfaces are larger than 256 KiB.")
    return {"revision": revision, "interfaces": items, "size": size}


def summary_of(items):
    """Name, description and number of methods of each interface, for a row of the pane."""
    return [{"name": i["name"], "description": i["description"], "methods": len(i["methods"])} for i in items]


def moment(value):
    """A time for --since: how long ago (90s, 15m, 2h, 7d) or a UTC date such as 2027-01-02 or 2027-01-02T10:30:00Z."""
    if not isinstance(value, str):
        raise Refused("Use --since with a duration such as 2h, or a UTC time such as 2027-01-02T10:30:00Z.")
    found = DURATION.fullmatch(value)
    if found:
        return time.time() - float(found.group(1)) * UNITS[found.group(2)]
    for pattern in ("%Y-%m-%dT%H:%M:%SZ", "%Y-%m-%dT%H:%MZ", "%Y-%m-%d"):
        try:
            return calendar.timegm(time.strptime(value, pattern))
        except ValueError:
            continue
    raise Refused("Use --since with a duration such as 2h, or a UTC time such as 2027-01-02T10:30:00Z.")


class Offers:
    """The catalog is read in a worker thread, because reading it runs the tools (`TOOL --schema`). Commands that need
    it wait for ensure(), and the rest of the daemon asks for the current one, which never blocks. Whatever another
    catalog says of itself reaches this computer as an announcement (see Network), and the registry is those."""

    def __init__(self, directory):
        self.directory = directory
        self.current = None
        self.failed = 0
        self.task = None
        # What this computer announced last, and under which revision.
        self.signature = None
        self.revision = 0

    def catalog(self):
        """The catalog as it was last read. It is empty until the first ensure() has finished."""
        return self.current or Catalog({}, [], None, (None, {}, []))

    def stale(self):
        return self.current is None or not self.current.fresh()

    def refresh(self):
        """The one reading that is under way, started when none is. Cheap to ask for: the daemon calls it often."""
        if self.task is None or self.task.done():
            self.task = asyncio.ensure_future(self.read())
        return self.task

    async def ensure(self, wait=None):
        """The current catalog, read again when the config or a tool changed. Waits for the reading, for at most
        `wait` seconds when that is given, and then goes on with the catalog it has."""
        if not self.stale() or (self.current is not None and time.monotonic() < self.failed):
            return self.catalog()
        try:
            await asyncio.wait_for(asyncio.shield(self.refresh()), wait)
        except asyncio.TimeoutError:
            pass
        return self.catalog()

    def touch(self):
        """Start a new reading when the catalog is stale, and do not wait for it."""
        if self.stale() and not (self.current is not None and time.monotonic() < self.failed):
            self.refresh()

    async def read(self):
        try:
            self.current = await asyncio.to_thread(interfaces.load)
        except Exception:
            # Never let a tool or a file take the daemon's commands down. The old catalog keeps serving.
            logging.exception("Could not read the mesh interfaces")
            self.failed = time.monotonic() + RETRY
            if self.current is None:
                self.current = Catalog({}, [{"entry": "mesh.interfaces", "error": "could not be read. See the mesh log."}],
                                       None, (None, {}, []))
        self.publish()

    def publish(self):
        """Announce the interfaces to the mesh when they are not the ones announced last: registering, a change and
        unregistering are all the same, a new complete list with a higher revision."""
        directory, catalog = self.directory, self.catalog()
        public = catalog.public(remote=True)
        signature = json.dumps(public, sort_keys=True, ensure_ascii=False)
        if signature == self.signature:
            return
        if catalog.interfaces:
            # Calls to this computer are messages to its system member.
            directory.register_system(notice.member(directory.host))
        self.signature = signature
        self.revision = max(self.revision + 1, int(time.time() * 1000))
        try:
            directory.network.announce(self.revision, public)
        except MeshError as error:
            logging.warning("Could not announce the interfaces: %s", error)
        # The sample of this computer names what it offers. Make the next one say what it offers now.
        directory.machines.cache.pop(directory.host, None)

    async def reload(self):
        """Ask every tool again, also those that did not change, and wait for it."""
        if self.task is not None and not self.task.done():
            await asyncio.shield(self.task)
        with interfaces._lock:
            interfaces._cache.clear()
        self.current = None
        self.directory.machines.cache.pop(self.directory.host, None)
        return await self.ensure()

    def announced(self):
        """The announcement of this computer, as a peer asks for it."""
        return {"revision": self.revision, "interfaces": self.catalog().public(remote=True)}

    def registry(self):
        """Every interface offered on the mesh, by computer: {host: {"online", "revision", "interfaces"}}. A computer
        whose route is gone stays, offline."""
        network = self.directory.network
        found = {host: {"online": host in network.table, "revision": ann["revision"], "interfaces": ann["interfaces"]}
                 for host, ann in network.offers.items() if host != self.directory.host}
        found[self.directory.host] = {"online": True, "revision": self.revision,
                                      "interfaces": self.catalog().public(remote=True)}
        return found

    def method_timeout(self, host, interface, method):
        """How long a method may run, as its computer announced it. None when the registry has no such method."""
        found = self.registry().get(host)
        for item in found["interfaces"] if found else ():
            if item["name"] == interface:
                for one in item["methods"]:
                    if one.get("name") == method and isinstance(one.get("timeout"), (int, float)):
                        return one["timeout"]
        return None

    def summary(self):
        """What other computers may see of this one: only interfaces that somebody other than the local user may call."""
        return self.catalog().summary(remote=True)

    def status(self):
        """What mesh status adds: the interfaces on offer and the mistakes, under errors as well for the text view.
        It reports what the last reading found."""
        catalog = self.catalog()
        if not catalog.interfaces and not catalog.errors:
            return {}
        out = {"interfaces": {"offered": catalog.names(), "errors": [dict(e) for e in catalog.errors]}}
        if catalog.errors:
            out["problems"] = {"interfaces": self.problems()}
        return out

    def problems(self):
        """What is wrong with this computer's own interfaces, one text each, as `settings check` words it."""
        return [f"mesh.interfaces {item['entry']}: {item['error']}" for item in self.catalog().errors]

    def allowed(self, caller, shown):
        """What this caller may call, of the interfaces shown. The user of this computer sees everything."""
        if interfaces.is_human(caller):
            return shown
        return [item for item in shown if self.catalog().allows(caller, item["name"], self.directory.host) is True]

    async def refresh_from(self, host):
        """Ask one computer for its announcement, and keep it. An answer that fails leaves the registry as it is."""
        try:
            reply = await self.directory.network.call(host, {"op": "interfaces"})
        except Unreachable:
            raise
        except MeshError as error:
            raise MeshError(ABSENT if str(error) == UNKNOWN else str(error)) from None
        found = announcement(reply)
        self.directory.network.accept_offer(host, found)
        return found

    def here(self, caller):
        catalog = self.catalog()
        row = {"host": self.directory.host, "local": True, "online": True,
               "interfaces": self.allowed(caller, catalog.summary(remote=False))}
        if catalog.errors:
            row["errors"] = [dict(e) for e in catalog.errors]
        return row

    async def listing(self, args, caller):
        """The computers and the interfaces they offer, from this computer's own registry and without a round trip.
        --refresh asks each computer first, --reload reads this computer's tools again."""
        directory = self.directory
        if args.get("reload"):
            await self.reload()
        else:
            await self.ensure()
        chosen = args.get("host")
        if chosen is not None:
            chosen = directory.host_key(chosen)
        if args.get("refresh"):
            hosts = [chosen] if chosen else list(directory.network.table)
            results = await asyncio.gather(*(self.refresh_from(h) for h in hosts if h != directory.host),
                                           return_exceptions=True)
            failed = {h: str(r) for h, r in zip([h for h in hosts if h != directory.host], results) if isinstance(r, Exception)}
        else:
            failed = {}
        known = self.registry()
        rows = []
        for host in sorted({*known, *directory.network.table}, key=lambda h: (h != directory.host, h)):
            if chosen and host != chosen:
                continue
            if host == directory.host:
                rows.append(self.here(caller))
                continue
            online = host in directory.network.table
            rows.append({"host": host, "local": False, "online": online,
                         "interfaces": summary_of(known[host]["interfaces"]) if host in known else [],
                         **({"error": failed[host]} if host in failed else {})})
        if chosen and not rows:
            raise MeshError(f"No computer {chosen} is known. Check mesh machines.")
        return rows

    async def detail(self, args, caller):
        """The methods of one interface with their parameters. The user of this computer also sees how they run."""
        directory = self.directory
        await self.ensure()
        host = directory.host_key(args["host"])
        wanted = args["name"]
        if not isinstance(wanted, str):
            raise MeshError("Name an interface. See mesh interfaces.")
        if host == directory.host:
            catalog = self.catalog()
            shown = catalog.describe_local() if interfaces.is_human(caller) else self.allowed(caller, catalog.public(remote=False))
        else:
            known = self.registry().get(host)
            if not known:
                raise MeshError(f"No computer {host} is known. Check mesh machines.")
            shown = known["interfaces"]
        found = next((item for item in shown if item["name"] == wanted), None)
        if not found:
            raise Refused(f"{host} offers no interface {wanted[:40]}. See mesh interfaces {host}.")
        online = host in directory.network.table
        return {"host": host, "online": online, **found}

    def audit(self, args, caller):
        """The calls this computer received. An agent reads its own calls only."""
        filters = {}
        for key in ("caller", "interface"):
            if args.get(key) is not None:
                filters[key] = text(args[key], key, 128)
        if args.get("since") is not None:
            filters["since"] = moment(args["since"])
        if not interfaces.is_human(caller):
            filters["caller"] = caller_key(caller)
        return self.directory.invoker.calls(filters)
