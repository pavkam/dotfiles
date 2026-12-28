#!/usr/bin/env python3
"""CPU, memory, disk and availability of this computer and of every host in Rex.

  fleet status [--cpu] [--mem] [--disk] [--human]

Without --cpu, --mem or --disk it reports all three. It prints JSON; --human prints a table,
colored on a terminal. --json is accepted and ignored, and --human wins over it. Also a module:
collect() returns the report.

This computer is read directly. Each other host runs the same small shell script in
a Rex block that no window shows, and the block is closed as soon as it is read.
If this program is killed first, the block closes by itself after LINGER seconds.
Nothing is installed or changed on the hosts.

The exit status is 0 even when hosts are offline or failed. When the hosts cannot be
listed, the report has this computer and a top-level "error": "discovery", and the status
is 0 for JSON and 1 with --human. It is 130 when interrupted.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import math
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / ".config/rex/backend"))
from rexbackend import _output as output  # noqa: E402

METRICS = ("cpu", "mem", "disk")
# Seconds. A call under way at BUDGET can overrun it by 1, and closing its block takes up to CALL + 1,
# so the whole report stays within 35.
BUDGET = 26
CALL = 5
PROBE = 9
LINGER = 15
MAX_HOSTS = 32
MAX_OUTPUT = 1 << 18
# No real counter or byte count comes near this.
LARGEST = 1e18
PRESSURE = {1: "normal", 2: "warning", 4: "critical"}
STOP = threading.Event()
PROBLEMS = {"discovery": "the Rex hosts could not be listed",
            "too_many_hosts": "only the first %d hosts in Rex were asked" % MAX_HOSTS}

# Prints "MARK key number..." lines only, so nothing else from a host gets into a report.
# It takes no process names and writes nothing.
SCRIPT = r"""
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
m=__MARK__
os=$(uname -s)
if [ "$os" = Darwin ]; then
  echo "$m darwin 1"
__DARWIN__
elif [ "$os" = Linux ]; then
  echo "$m linux 1"
__LINUX__
fi
echo "$m done"
"""

DARWIN = {
    "cpu": r"""
  echo "$m cores $(sysctl -n hw.logicalcpu)"
  sysctl -n vm.loadavg | awk -v m="$m" '{ print m, "load", $2, $3 }'
  iostat -n 0 -w 1 -c 2 | awk -v m="$m" 'END { if (NF >= 6) print m, "cpu_idle", $(NF-3) }'
""",
    "mem": r"""
  echo "$m mem_total $(sysctl -n hw.memsize)"
  echo "$m pressure $(sysctl -n kern.memorystatus_vm_pressure_level)"
  sysctl -n vm.swapusage | awk -v m="$m" '$3 ~ /M$/ && $6 ~ /M$/ { print m, "swap_mb", $3 + 0, $6 + 0 }'
  vm_stat | awk -v m="$m" -F: '
    /page size of/ { split($0, a, "page size of "); print m, "page_size", a[2] + 0 }
    $1 == "Pages wired down" { print m, "wired", $2 + 0 }
    $1 == "Anonymous pages" { print m, "anonymous", $2 + 0 }
    $1 == "Pages purgeable" { print m, "purgeable", $2 + 0 }
    $1 == "Pages occupied by compressor" { print m, "compressed", $2 + 0 }'
""",
    "disk": r"""
  df -kP /System/Volumes/Data | awk -v m="$m" 'NR == 2 { print m, "disk_kb", $2, $4 }'
""",
}

LINUX = {
    "cpu": r"""
  echo "$m cores $(getconf _NPROCESSORS_ONLN)"
  awk -v m="$m" '{ print m, "load", $1, $2 }' /proc/loadavg
  awk -v m="$m" '$1 == "cpu" { print m, "stat_a", $2, $3, $4, $5, $6, $7, $8, $9 }' /proc/stat
  sleep 1
  awk -v m="$m" '$1 == "cpu" { print m, "stat_b", $2, $3, $4, $5, $6, $7, $8, $9 }' /proc/stat
""",
    "mem": r"""
  awk -v m="$m" '
    $1 == "MemTotal:" { print m, "mem_kb", $2 }
    $1 == "MemAvailable:" { print m, "available_kb", $2 }
    $1 == "SwapTotal:" { print m, "swap_total_kb", $2 }
    $1 == "SwapFree:" { print m, "swap_free_kb", $2 }' /proc/meminfo
""",
    "disk": r"""
  df -kP / | awk -v m="$m" 'NR == 2 { print m, "disk_kb", $2, $4 }'
""",
}


def script(metrics, mark):
    return (SCRIPT.replace("__MARK__", mark)
            .replace("__DARWIN__", "".join(DARWIN[name] for name in metrics) or "  :")
            .replace("__LINUX__", "".join(LINUX[name] for name in metrics) or "  :"))


def percent(part, whole):
    return round(min(100.0, max(0.0, 100.0 * part / whole)), 1)


def parse(output, mark, metrics):
    """The fields for the metrics asked for, or None unless every one of them came through."""
    values, line_format = {}, re.compile(re.escape(mark) + r" ([a-z_]+)((?: [0-9]+(?:\.[0-9]+)?)*)\s*$")
    for line in output[:MAX_OUTPUT].splitlines():
        found = line_format.match(line)
        if found:
            values[found.group(1)] = [float(number) for number in found.group(2).split()]
    # A long enough number reads as infinity, and sums of huge ones go wrong.
    if any(not math.isfinite(number) or number > LARGEST for numbers in values.values() for number in numbers):
        return None
    if "done" not in values:
        return None
    try:
        def one(key):
            return values[key][0]

        result = {}
        darwin = "darwin" in values
        if not darwin and "linux" not in values:
            return None
        if "cpu" in metrics:
            if darwin:
                busy = percent(100 - one("cpu_idle"), 100)
            else:
                before, after = values["stat_a"], values["stat_b"]
                total = sum(after) - sum(before)
                # Fields 4 and 5 are idle and waiting for I/O.
                busy = percent(total - (sum(after[3:5]) - sum(before[3:5])), total)
            load_1m, load_5m = values["load"]
            result.update(cores=int(one("cores")), cpu_pct=busy, load_1m=load_1m, load_5m=load_5m)
            if result["cores"] < 1:
                return None
        if "mem" in metrics:
            if darwin:
                total = one("mem_total")
                # Rex Activity's figure: app, wired and compressed memory.
                pages = max(0, one("anonymous") - one("purgeable")) + one("wired") + one("compressed")
                used = pages * one("page_size")
                swap_total, swap_used = (number * 1024 * 1024 for number in values["swap_mb"])
                pressure = PRESSURE.get(int(one("pressure")))
            else:
                total = one("mem_kb") * 1024
                used = total - one("available_kb") * 1024
                swap_total = one("swap_total_kb") * 1024
                swap_used = swap_total - one("swap_free_kb") * 1024
                pressure = None
            result.update(mem_used_pct=percent(used, total), mem_pressure=pressure,
                          mem_total_bytes=int(total), mem_used_bytes=int(used),
                          swap_total_bytes=int(swap_total), swap_used_bytes=int(swap_used))
        if "disk" in metrics:
            total, free = values["disk_kb"]
            # Total minus free, so that space other APFS volumes take counts as used.
            result.update(disk_used_pct=percent(total - free, total),
                          disk_free_bytes=int(free * 1024), disk_total_bytes=int(total * 1024))
        return result
    except (KeyError, IndexError, ValueError, ZeroDivisionError, OverflowError):
        return None


def run(argv, timeout):
    """(status, stdout, stderr), with status None when it took too long or did not start."""
    try:
        process = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   start_new_session=True)
    except OSError:
        return None, "", ""
    try:
        out, err = process.communicate(timeout=max(0.1, timeout))
    except subprocess.TimeoutExpired:
        # The whole group, or a child that holds the pipes keeps us waiting.
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except OSError:
            pass
        process.communicate()
        return None, "", ""
    return (process.returncode, out[:MAX_OUTPUT].decode("utf-8", "replace"),
            err[:MAX_OUTPUT].decode("utf-8", "replace"))


class Failed(Exception):
    def __init__(self, code, online=True):
        super().__init__(code)
        self.code, self.online = code, online


# Rex words a failure differently for a host's label, for an address and for a socket.
UNREACHABLE = re.compile(r'connecting to Rex server|host "[^\n]*" could not be reached|no Rex server is running at ')
# Taken out before looking for a refusal: a label, an address or a path can read like one.
ADDRESS = re.compile(r'"[^"\n]*"|\b[a-z]+://\S+|no Rex server is running at [^,\n]*')
# A status only where it is named as one, since 401 and 403 are also port numbers.
DENIED = re.compile(r"\b(?:got|status(?: code)?:?) 40[13]\b|\b40[13] (?:forbidden|unauthorized)|"
                    r"unauthorized|forbidden|permission denied", re.I)


class Rex:
    def __init__(self, program, deadline, host=None):
        self.program, self.deadline, self.host = program, deadline, host

    def call(self, *args, cleanup=False):
        """Closing a block gets its own time, also after the deadline or an interrupt."""
        if cleanup:
            left = CALL
        else:
            left = min(CALL, self.deadline - time.monotonic())
            if STOP.is_set() or left < 0.5:
                raise Failed("deadline")
        argv = [self.program, "--autostart=false", "--timeout", "%dms" % (left * 1000)]
        if self.host is not None:
            argv.append("--server=" + self.host)
        return run(argv + list(args), left + 1)

    def api(self, method, arguments=None, session=None):
        args = ["api", "call"] + (["-s", session] if session else []) + [method]
        status, out, err = self.call(*(args + ([json.dumps(arguments)] if arguments else [])))
        if status != 0:
            if DENIED.search(ADDRESS.sub(" ", err)):
                raise Failed("denied")
            if status is None or UNREACHABLE.search(err):
                raise Failed("unreachable", online=False)
            raise Failed("rex_error")
        try:
            reply = json.loads(out)
        except ValueError:
            raise Failed("rex_error") from None
        if not isinstance(reply, dict):
            raise Failed("rex_error")
        return reply


def probe_local(metrics, deadline):
    mark = "fleet-" + uuid.uuid4().hex
    status, out, _ = run(["/bin/sh", "-c", script(metrics, mark)], min(PROBE, deadline - time.monotonic()))
    if status is None:
        raise Failed("probe_timeout")
    fields = parse(out, mark, metrics)
    if fields is None:
        raise Failed("probe_failed")
    return fields


def probe_remote(rex, metrics):
    listed = rex.api("session.list").get("sessions")
    sessions = [entry.get("session_id") for entry in listed or [] if isinstance(entry, dict)]
    if not sessions or not isinstance(sessions[0], str):
        # Creating one would put a new session in front of the user.
        raise Failed("no_session")
    session, block, mark = sessions[0], None, "fleet-" + uuid.uuid4().hex
    try:
        # A detached block: no window shows it. It ends by itself if we never come back to close it.
        command = script(metrics, mark) + "exec sleep %d\n" % LINGER
        try:
            block = rex.api("session.new_block", {
                "session_id": session, "flavor": "com.superlogical.terminal.shell", "label": "fleet-probe",
                "options": {"shell": "none", "login": False, "command": ["/bin/sh", "-c", command],
                            "exit": {"on_completion": True, "quick_exit_threshold_ms": 0}},
            }, session=session).get("block_id")
        except Failed as failed:
            raise Failed("probe_failed" if failed.code != "denied" else "denied") from None
        if not isinstance(block, str):
            raise Failed("probe_failed")
        end = min(rex.deadline, time.monotonic() + PROBE)
        while time.monotonic() < end and not STOP.is_set():
            status, out, _ = rex.call("capture", "-s", session, "-b", block, "--trim", "--unwrap")
            if status == 0 and re.search("^" + mark + r" done\s*$", out, re.M):
                fields = parse(out, mark, metrics)
                if fields is None:
                    raise Failed("probe_failed")
                return fields
            STOP.wait(0.25)
        raise Failed("probe_timeout")
    finally:
        if isinstance(block, str):
            rex.call("block", "close", "-s", session, block, cleanup=True)


def host_report(name, local, probe):
    """One host's entry, or None for a label in Rex that leads back to this computer."""
    entry = {"name": name, "local": local, "online": True}
    try:
        fields = probe()
        if fields is None:
            return None
        entry.update(fields)
    except Failed as failed:
        entry.update(online=failed.online, error=failed.code)
    except Exception:  # One host must not take the report down, and its text stays out of it.
        entry.update(error="internal")
    return entry


def discover(rex):
    """The labels in rex hosts, and a warning when the list may be old."""
    status, out, _ = rex.call("hosts", "list", "--json")
    if status != 0:
        raise Failed("discovery")
    try:
        listing = json.loads(out)
        labels = [entry["host"]["label"] for entry in listing["hosts"] or []]
        stale = listing.get("home", {}).get("reached") is False
    except (ValueError, KeyError, TypeError, AttributeError):
        raise Failed("discovery") from None
    labels = list(dict.fromkeys(label for label in labels if isinstance(label, str) and 0 < len(label) <= 128))
    return labels, "home_unreachable" if stale else None


def find_rex():
    places = [os.path.expanduser("~/.local/bin/rex"), "/opt/homebrew/bin/rex", "/usr/local/bin/rex"]
    return shutil.which("rex") or next((path for path in places if os.access(path, os.X_OK)), None)


def collect(metrics=METRICS):
    metrics = [name for name in METRICS if name in metrics]
    deadline = time.monotonic() + BUDGET
    name = socket.gethostname().split(".")[0]
    report, labels, program = {}, [], find_rex()
    here = None
    try:
        if not program:
            raise Failed("discovery")
        labels, warning = discover(Rex(program, deadline))
        if warning:
            report["warning"] = warning
        if len(labels) > MAX_HOSTS:
            labels, report["error"] = labels[:MAX_HOSTS], "too_many_hosts"
    except Failed:
        report["error"] = "discovery"
    if labels:
        try:
            here = Rex(program, deadline).api("server.status").get("host_id")
        except Failed:
            pass  # Without a server here, no label can lead back to it.

    def remote(label):
        rex = Rex(program, deadline, label)

        def probe():
            # The stored list is shared between computers, so it can name the one we are on.
            there = rex.api("server.status").get("host_id")
            if here and there == here:
                return None
            return probe_remote(rex, metrics)

        return host_report(label, False, probe)

    with ThreadPoolExecutor(max_workers=8) as pool:
        this = pool.submit(host_report, name, True, lambda: probe_local(metrics, deadline))
        others = [pool.submit(remote, label) for label in labels]
        report["hosts"] = [entry for entry in [this.result()] + [other.result() for other in others] if entry]
    return report


def size(number):
    for unit in ("B", "K", "M", "G"):
        if number < 1024:
            return "%.0f%s" % (number, unit)
        number /= 1024.0
    return "%.1fT" % number


def load(number):
    return "%.*f" % (2 if number < 10 else 1 if number < 100 else 0, number)


def percent_role(value):
    return "error" if value >= 90 else "warn" if value >= 75 else "ok"


def table(report, metrics, stream=None):
    """The hosts as aligned columns, with colors where the stream takes them."""
    def state(h):
        return h.get("error") or ("online" if h["online"] else "offline")

    columns = [("HOST", lambda h: output.clean(h["name"]) or "?", lambda h: "value"),
               ("STATE", state, lambda h: "error" if h.get("error") else "ok" if h["online"] else "warn")]
    if "cpu" in metrics:
        columns += [("CPU", lambda h: "%.0f%%" % h["cpu_pct"], lambda h: percent_role(h["cpu_pct"])),
                    ("CORES", lambda h: str(h["cores"]), None),
                    ("LOAD 1m/5m", lambda h: "%s/%s" % (load(h["load_1m"]), load(h["load_5m"])), None)]
    if "mem" in metrics:
        columns += [("MEM", lambda h: "%.0f%%/%s" % (h["mem_used_pct"], size(h["mem_total_bytes"])),
                     lambda h: percent_role(h["mem_used_pct"])),
                    ("PRESSURE", lambda h: h["mem_pressure"] or "-",
                     lambda h: {"normal": "ok", "warning": "warn", "critical": "error"}.get(h["mem_pressure"], "muted")),
                    ("SWAP", lambda h: size(h["swap_used_bytes"]), None)]
    if "disk" in metrics:
        columns += [("DISK", lambda h: "%.0f%%" % h["disk_used_pct"], lambda h: percent_role(h["disk_used_pct"])),
                    ("FREE", lambda h: size(h["disk_free_bytes"]), None)]
    rows = [[(title, "label") for title, _, _ in columns]]
    for host in report["hosts"]:
        row = []
        for _, show, role in columns:
            try:
                text = show(host)
                row.append((text, "muted" if text == "-" else role(host) if role else "value"))
            except KeyError:
                row.append(("-", "muted"))
        rows.append(row)
    widths = [max(len(row[i][0]) for row in rows) for i in range(len(columns))]
    lines = []
    for row in rows:
        cells = [output.paint(text, role, stream=stream) + " " * (width - len(text))
                 for (text, role), width in zip(row, widths)]
        lines.append(" ".join(cells).rstrip())
    return "\n".join(lines)


def main(argv=None):
    parser = output.Parser(prog="fleet", description="The state of this computer and the hosts in Rex. "
                           "Prints JSON; --human prints a table.")
    output.add_flags(parser)
    commands = parser.add_subparsers(dest="command", metavar="COMMAND")
    commands.required = True
    status = commands.add_parser("status", help="CPU, memory, disk and availability",
                                 description="Report every metric, or only those named.")
    status.add_argument("--cpu", action="store_true", help="CPU use, cores and load")
    status.add_argument("--mem", action="store_true", help="memory, memory pressure and swap")
    status.add_argument("--disk", action="store_true", help="disk use and free space")
    output.add_flags(status)
    status.epilog = "A snapshot: CPU is sampled for one second. PRESSURE reports macOS memory pressure."
    args, human = output.parse(parser, argv)
    metrics = [name for name in METRICS if getattr(args, name)] or list(METRICS)

    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, lambda *_: STOP.set())
    report = collect(metrics)
    if STOP.is_set():
        return 130
    output.emit(report, human=human, text=table(report, metrics) if human else None)
    if not human:
        # Whoever reads the JSON finds the warning and the error in it, and still gets this computer.
        return 0
    for key, role in (("warning", "warn"), ("error", "error")):
        if report.get(key):
            text = "fleet: %s: %s" % (key, PROBLEMS.get(report[key], report[key]) if key == "error" else report[key])
            output.emit({key: report[key]}, human=True, error=True, text=output.paint(text, role, stream=sys.stderr))
    return 1 if report.get("error") else 0


if __name__ == "__main__":
    sys.exit(main())
