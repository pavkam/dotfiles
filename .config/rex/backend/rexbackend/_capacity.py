"""One bounded sample of Linux or macOS capacity, shared by fleet and Mesh."""
import math
import os
import re
import signal
import subprocess
import time
import uuid

METRICS = ("cpu", "mem", "disk")
PROBE = 9
MAX_OUTPUT = 1 << 18
# No real counter or byte count comes near this.
LARGEST = 1e18
PRESSURE = {1: "normal", 2: "warning", 4: "critical"}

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


def probe_local(metrics, deadline):
    mark = "fleet-" + uuid.uuid4().hex
    status, out, _ = run(["/bin/sh", "-c", script(metrics, mark)], min(PROBE, deadline - time.monotonic()))
    if status is None:
        raise Failed("probe_timeout")
    fields = parse(out, mark, metrics)
    if fields is None:
        raise Failed("probe_failed")
    return fields
