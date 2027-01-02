"""On-demand machine inventory. A capacity sample never changes a route or an agent's registration."""
import asyncio
import json
import math
import platform
import shutil
import time

from .._capacity import METRICS, PROBE, Failed, probe_local
from . import MeshError, name, setting, text
from . import fleet
from .offers import read_summary, summary_of

CACHE_SECONDS = 20
HARNESSES = ("claude", "codex")
RULES = ("details", "spawn", "allow_projects", "deny_projects")


def project_key(label):
    key = label.lower()
    return key[:-4] if key.endswith(".git") else key


def rules(data):
    """Only these public fields leave the computer. Treat project names case-insensitively."""
    if not isinstance(data, dict) or type(data.get("spawn", True)) is not bool:
        raise MeshError("Invalid machine settings.")
    public = {"details": text(data.get("details", ""), "machine details", 256, empty=True),
              "spawn": data.get("spawn", True)}
    for field in ("allow_projects", "deny_projects"):
        projects = data.get(field, [])
        if not isinstance(projects, list) or len(projects) > 64:
            raise MeshError("Invalid project list.")
        public[field] = sorted({project_key(name(p, "project")) for p in projects})
    return public


def policy(*, local=False):
    """The destination checks its own configuration again before launch, independent of any cached sample."""
    try:
        data = json.loads(setting("MESH_MACHINE", "{}", strict=True))
        # remote_spawn only limits launches from other computers. Peers see the result as spawn.
        if isinstance(data, dict) and "remote_spawn" in data:
            remote = data.pop("remote_spawn")
            if type(remote) is not bool or "spawn" in data:
                raise MeshError("Invalid remote spawn setting.")
            data["spawn"] = local or remote
        if not isinstance(data, dict) or set(data).difference(RULES):
            raise MeshError("Unknown machine settings.")
        return rules(data)
    except (MeshError, ValueError, RecursionError):
        return {**rules({"spawn": False}), "error": "Invalid mesh.machine in config.yaml (or MESH_MACHINE). Spawning is disabled."}


def project_allowed(machine, project):
    allowed = machine.get("allow_projects", [])
    key = project_key(project)
    return not machine.get("error") and (not allowed or key in allowed) and key not in machine.get("deny_projects", [])


def permits(machine, project):
    return bool(machine.get("spawn") and project_allowed(machine, project))


def sample():
    """Run off the event loop. Keep the platform and policy visible even when a counter is unavailable."""
    system = platform.system().lower()
    result = {"os": "macos" if system == "darwin" else system or "unknown", "arch": platform.machine() or "unknown",
              "harnesses": [h for h in HARNESSES if shutil.which(h)], **policy()}
    try:
        stats = probe_local(METRICS, time.monotonic() + PROBE)
        result.update(cores=stats["cores"], load_1m=stats["load_1m"],
                      cpu_free_pct=round(100 - stats["cpu_pct"], 1),
                      mem_free_bytes=max(0, stats["mem_total_bytes"] - stats["mem_used_bytes"]),
                      mem_total_bytes=stats["mem_total_bytes"], disk_free_bytes=stats["disk_free_bytes"],
                      disk_total_bytes=stats["disk_total_bytes"])
    except (Failed, OSError):
        result.setdefault("error", "Capacity unavailable.")
    return {**result, "updated": int(time.time())}


def checked(data):
    """Accept only known, bounded data. A partial reply cannot turn into permission to launch."""
    if not isinstance(data, dict) or not set(RULES).issubset(data):
        raise MeshError("Missing machine settings.")
    row = {**rules(data), "os": name(data["os"], "platform"), "arch": name(data["arch"], "architecture")}
    installed = data["harnesses"]
    if not isinstance(installed, list) or any(h not in HARNESSES for h in installed):
        raise MeshError("Invalid harnesses.")
    row["harnesses"] = [h for h in HARNESSES if h in installed]
    row["interfaces"] = read_summary(data.get("interfaces"))
    if "error" in data:
        row["error"] = text(data["error"], "machine error", 256)
    for field in ("updated", "cores", "cpu_free_pct", "load_1m", "mem_free_bytes", "mem_total_bytes",
                  "disk_free_bytes", "disk_total_bytes"):
        if field not in data and field != "updated" and "error" in row:
            continue
        value = data[field]
        maximum = 100 if field == "cpu_free_pct" else 1e18
        if type(value) not in (int, float) or not 0 <= value <= maximum or not math.isfinite(value):
            raise MeshError("Invalid capacity.")
        row[field] = value
    return row


class Machines:
    """One bounded sample per host per interval, shared by CLI, peer requests and every open Mesh viewer."""
    def __init__(self, directory):
        self.directory = directory
        self.cache = {}
        self.tasks = {}

    def targets(self):
        net = self.directory.network
        return {net.learned.get(key, key): target for key, (target, _) in net.diallers.items()}

    async def fetch(self, host):
        try:
            if host == self.directory.host:
                row = await asyncio.get_running_loop().run_in_executor(None, sample)
                # What this computer lets others call, and nothing of how.
                await self.directory.offers.ensure(wait=5)
                row["interfaces"] = self.directory.offers.summary()
            else:
                row = checked(await self.directory.network.call(host, {"op": "machine"}))
        except (MeshError, KeyError, TypeError, ValueError, OSError, OverflowError):
            row = {"spawn": False, "error": "Machine details unavailable."}
        finally:
            self.tasks.pop(host, None)
        self.cache[host] = (time.monotonic(), row)
        return row

    def remember(self, host, facts):
        self.cache[host] = (time.monotonic(), checked(facts))

    def current(self, host, *, fetch=True):
        if host not in self.directory.network.table:
            self.cache.pop(host, None)
            return {"spawn": False, "error": "Not linked."}
        if host in self.cache:
            at, row = self.cache[host]
            if time.monotonic() - at < CACHE_SECONDS:
                return row
        if fetch and host not in self.tasks:
            self.tasks[host] = asyncio.create_task(self.fetch(host))
        return None

    async def get(self, host):
        return self.current(host) or await asyncio.shield(self.tasks[host])

    def registered(self, host, row):
        """What a computer offers, as the registry has it: fresher than its sample, and known when it is offline."""
        known = self.directory.network.offers.get(host)
        if known and host != self.directory.host and isinstance(row, dict) and "error" not in row:
            return {**row, "interfaces": summary_of(known["interfaces"])}
        return row

    def for_viewer(self, host, row):
        """Local views may enable local starts. Never change the cached sample sent to peers."""
        row = self.registered(host, row)
        if host == self.directory.host and row.get("spawn") is False and "error" not in row:
            return {**row, "spawn": policy(local=True)["spawn"]}
        return row

    def display(self, host):
        """Keep the selected row while a fresh sample is in flight. Only the pane may use an expired sample."""
        row = self.current(host, fetch=host == self.directory.host)
        if row is not None:
            return self.for_viewer(host, row)
        if host in self.cache:
            return self.for_viewer(host, self.cache[host][1])
        return {"error": "Checking capacity…"}

    async def listing(self, project=None):
        net = self.directory.network
        targets = self.targets()
        hosts = sorted(set(net.table) | set(targets), key=lambda h: (h != self.directory.host, h))
        facts = await asyncio.gather(*(self.get(host) for host in hosts))
        rows = []
        for host, info in zip(hosts, facts):
            path, members = net.table.get(host, ((), ()))
            row = {"host": host, "local": host == self.directory.host, "online": bool(path), "path": list(path),
                   "agents": sum(not fleet.is_system(m) for m in members),
                   **(self.for_viewer(host, info) if path else {"spawn": False, "error": "Not linked."})}
            if host in targets:
                row["rex_host"] = targets[host]
            if project:
                row["project_allowed"] = project_allowed(row, project)
            rows.append(row)
        return rows
