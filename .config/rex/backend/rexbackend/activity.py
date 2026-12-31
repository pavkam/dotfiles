"""Activity: process, port and system samples on the pane's machine.

Each command prints the sectioned text the viewers parse ("@@name" lines
between sections), so one request per refresh answers a whole tab. Linux
reads /proc; macOS and other hosts run their stock tools as argument lists.

    activity sample <interval> <network 0|1> <wide 0|1>   → one dashboard round
    activity pass <scope> <root> <uid> <known> <again> <metrics> [<cwd> <previous root> <shared> <any>]
                                                           → one Processes refresh
    activity ports <system> <session> [remote]             → listeners and Rex forwards
    activity ps                                            → the process table for agents
    activity listeners                                     → listening sockets for agents
"""
import os
import pwd
import re
import shutil
import subprocess
import sys
import tempfile
import time

ENV = dict(os.environ, LC_ALL="C")
DISKS = re.compile(r"^([shv]d[a-z]+|xvd[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+)$")
SHELLS = re.compile(r"^-?(sh|bash|zsh|dash|ksh|fish)$")
DAYS = ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun")
MONTHS = ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")


def run(argv, merge=False):
    """A program's output as text, or None when it cannot start. Never a shell."""
    # ps lstart has no offset. Give all three process passes the same UTC
    # clock so a viewer on another host can localize the start unambiguously.
    env = dict(ENV, TZ="UTC0") if "lstart=" in argv else ENV
    try:
        done = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT if merge else subprocess.DEVNULL, env=env)
    except OSError:
        return None
    return done.stdout.decode("utf-8", "replace"), done.returncode


def output(argv):
    result = run(argv)
    return result[0] if result else ""


def read(path):
    try:
        with open(path, "rb") as handle:
            return handle.read().decode("utf-8", "replace")
    except OSError:
        return None


def linux():
    return os.uname().sysname == "Linux" and os.access("/proc/stat", os.R_OK)


# /proc ------------------------------------------------------------------

def proc_stats():
    """{pid: (name, fields after the name)} for every /proc/PID/stat, read once."""
    stats = {}
    try:
        names = os.listdir("/proc")
    except OSError:
        return stats
    for entry in names:
        if not entry.isdigit():
            continue
        text = read("/proc/%s/stat" % entry)
        if not text:
            continue
        # The name may hold spaces and parentheses: split after its last ")".
        first, last = text.find("("), text.rfind(")")
        if first < 0 or last < first:
            continue
        stats[int(entry)] = (text[first + 1:last], text[last + 2:].split())
    return stats


def user_process(pid, fields):
    # Leaves out kthreadd (2) and the kernel threads under it.
    return pid != 2 and fields[1] != "2"


def proc_lines(path, prefixes):
    text = read(path) or ""
    return "".join(line + "\n" for line in text.splitlines() if line.startswith(prefixes))


def disk_lines():
    rows = []
    for line in (read("/proc/diskstats") or "").splitlines():
        f = line.split()
        if len(f) > 9 and DISKS.match(f[2]):
            rows.append("%s %s %s\n" % (f[2], f[5], f[9]))
    return "".join(rows)


def cpu_model():
    for line in (read("/proc/cpuinfo") or "").splitlines():
        if line.startswith("model name"):
            return re.sub(r"^model name[^:]*: *", "", line)
    return None


def sysconf(name, default):
    try:
        return os.sysconf(name)
    except (ValueError, OSError):
        return default


def command_line(pid, name):
    raw = read("/proc/%d/cmdline" % pid)
    if raw:
        # One process is one line, also when an argument holds a line break.
        return re.sub("[\r\n]+", " ", " ".join(raw.rstrip("\0").split("\0")))
    return "[%s]" % name


def linux_sample(network, wide, out):
    uname = os.uname()
    out.append("@@linux\n")
    out.append("cpus %d\n" % sysconf("SC_NPROCESSORS_ONLN", os.cpu_count() or 1))
    out.append("tick %d\n" % sysconf("SC_CLK_TCK", 100))
    out.append("page %d\n" % sysconf("SC_PAGESIZE", 4096))
    out.append("host %s %s\n" % (uname.nodename, uname.release))
    model = cpu_model()
    if model is not None:
        out.append("model %s\n" % model)
    # A first reading 100 ms earlier lets the very first round report rates.
    out.append("@@lstat0\n" + proc_lines("/proc/stat", ("cpu",)))
    out.append("@@netdev0\n" + (read("/proc/net/dev") or ""))
    out.append("@@diskstats0\n" + disk_lines())
    out.append("@@pstat0\n")
    for pid, (_, f) in proc_stats().items():
        if len(f) > 19 and user_process(pid, f):
            out.append("%d %s %d\n" % (pid, f[19], int(f[11]) + int(f[12])))
    time.sleep(0.1)
    out.append("@@lstat\n" + proc_lines("/proc/stat", ("cpu", "procs_running", "btime")))
    out.append("@@meminfo\n" + (read("/proc/meminfo") or ""))
    out.append("@@vmstat\n" + proc_lines("/proc/vmstat", ("pgmajfault ", "pgfault ")))
    out.append("@@loadavg\n" + (read("/proc/loadavg") or ""))
    out.append("@@netdev\n" + (read("/proc/net/dev") or ""))
    out.append("@@diskstats\n" + disk_lines())
    out.append("@@df\n")
    try:
        fs = os.statvfs("/")
        total, free, avail = (n * fs.f_frsize // 1024 for n in (fs.f_blocks, fs.f_bfree, fs.f_bavail))
        used = total - free
        share = (used * 100 + (used + avail) - 1) // (used + avail) if used + avail else 0
        out.append("Filesystem 1024-blocks Used Available Capacity Mounted on\n")
        out.append("/ %d %d %d %d%% /\n" % (total, used, avail, share))
    except OSError:
        pass
    # "pid ppid ticks threads start rss name", kernel threads left out.
    out.append("@@pstat\n")
    stats = proc_stats()
    for pid, (name, f) in stats.items():
        if len(f) > 21 and user_process(pid, f):
            out.append("%d %s %d %s %s %s %s\n" % (pid, f[1], int(f[11]) + int(f[12]), f[17], f[19], f[21], name))
    if network:
        out.append("@@lconn\n")
        lines = output(["ss", "-tanpH"]).splitlines()[:400]
        out.append("".join(re.sub(" +", " ", line) + "\n" for line in lines))
    # Wide panes also show each process's user and command line, cut short so
    # the round stays small.
    if wide:
        out.append("@@pargs\n")
        users = {}
        for pid, (name, f) in stats.items():
            uid = owner(pid)
            if uid is None:
                continue
            if uid not in users:
                # ps's user column: eight cells, longer names end in "+".
                found = user_name(uid)
                users[uid] = found if len(found) <= 8 else found[:7] + "+"
            args = command_line(pid, name) + (" <defunct>" if f[0] == "Z" else "")
            out.append(("%7d %-8s %s" % (pid, users[uid], args))[:200] + "\n")


def owner(pid):
    try:
        return os.stat("/proc/%d" % pid).st_uid
    except OSError:
        return None


def user_name(uid):
    try:
        return pwd.getpwuid(uid).pw_name
    except (KeyError, OverflowError):
        return str(uid)


# macOS ------------------------------------------------------------------

def mac_sample(interval, network, out):
    # top needs two samples for rates: it runs while the cheap counters are read.
    with tempfile.TemporaryFile() as sample:
        try:
            top = subprocess.Popen(["/usr/bin/top", "-l", "2", "-s", str(interval), "-stats",
                                    "pid,ppid,cpu,mem,cycles,instrs,command"],
                                   stdin=subprocess.DEVNULL, stdout=sample, stderr=subprocess.DEVNULL, env=ENV)
        except OSError:
            top = None
        out.append("@@sysctl\n")
        out.append(output(["/usr/sbin/sysctl", "-n", "hw.memsize", "hw.logicalcpu", "kern.boottime",
                           "machdep.cpu.brand_string"]))
        out.append(output(["/usr/sbin/sysctl", "vm.swapusage", "vm.loadavg"]))
        out.append("@@vm\n" + output(["/usr/bin/vm_stat"]))
        out.append("@@net\n" + output(["/usr/sbin/netstat", "-ibn"]))
        disks = output(["/usr/sbin/ioreg", "-c", "IOBlockStorageDriver", "-r", "-w0", "-k", "Statistics"])
        out.append("@@disk\n" + "".join(line + "\n" for line in disks.splitlines() if '"Statistics"' in line))
        out.append("@@ps\n" + output(["/bin/ps", "-axo", "pid=,comm="]))
        if network:
            out.append("@@conn\n" + output(["/usr/sbin/netstat", "-anv", "-p", "tcp"]))
        if top:
            top.wait()
        sample.seek(0)
        out.append("@@top\n" + sample.read().decode("utf-8", "replace"))


def sample(args):
    interval, network, wide = (args + ["1", "0", "0"])[:3]
    out = []
    if linux():
        linux_sample(network == "1", wide == "1", out)
    elif os.uname().sysname == "Darwin":
        mac_sample(max(1, min(60, int(float(interval or 1)))), network == "1", out)
    else:
        out.append("@@unsupported\n%s\n" % os.uname().sysname)
    return out


# Processes pass -----------------------------------------------------------

def span(seconds):
    d, seconds = divmod(int(seconds), 86400)
    h, seconds = divmod(seconds, 3600)
    m, s = divmod(seconds, 60)
    return ("%d-" % d if d else "") + ("%02d:" % h if d or h else "") + "%02d:%02d" % (m, s)


def lstart(epoch):
    t = time.gmtime(epoch)
    return "%s %s %2d %02d:%02d:%02d %d" % (DAYS[t.tm_wday], MONTHS[t.tm_mon - 1], t.tm_mday,
                                            t.tm_hour, t.tm_min, t.tm_sec, t.tm_year)


def tree_of(parents, root, ancestors=True):
    """root, its descendants and (for Ancestry) up to eight processes above it."""
    children = {}
    for pid, parent in parents.items():
        children.setdefault(parent, []).append(pid)
    want, stack = {root}, [root]
    while stack:
        for child in children.get(stack.pop(), ()):
            if child not in want:
                want.add(child)
                stack.append(child)
    if ancestors:
        p, count = parents.get(root), 0
        while p is not None and p > 0 and count < 8:
            want.add(p)
            p, count = parents.get(p), count + 1
    return want


def ids(text):
    return [int(word) for word in text.split(",") if word.strip().isdigit()]


def joined(pids):
    return ",".join(str(pid) for pid in pids)


def ssh_matches(port):
    """PIDs whose environment's SSH_CONNECTION carries the client's port."""
    found = []
    pattern = re.compile(r"(^|\0)SSH_CONNECTION=[^ \0]* %s " % re.escape(port))
    for entry in os.listdir("/proc"):
        if entry.isdigit():
            try:
                with open("/proc/%s/environ" % entry, "rb") as handle:
                    environ = handle.read().decode("utf-8", "replace")
            except OSError:
                continue
            if pattern.search(environ):
                found.append(int(entry))
    return found


def session_root(port, cwd, previous, shared, anywhere):
    """Over SSH, the pane's own session: an interactive shell under sshd whose
    SSH_CONNECTION carries the local client's port, else the newest such
    shell. Our own connection and shells without a terminal never qualify."""
    matches = set(ssh_matches(port)) if port and os.path.isdir("/proc/self") else set()
    table = output(["ps", "-eo", "pid=,ppid=,uid=,tty=,etimes=,comm="])
    rows = {}
    order = []
    for line in table.splitlines():
        f = line.split(None, 5)
        if len(f) == 6 and f[0].isdigit():
            rows[f[0]] = f
            order.append(f[0])
    mine, p = set(), str(os.getpid())
    while p in rows and int(p) > 1:
        mine.add(p)
        p = rows[p][1]
    me = str(os.getuid())
    lines = []
    for p in order:
        pid, parent, uid, tty, age, name = rows[p]
        if p in mine or uid != me or tty == "?" or not SHELLS.match(name):
            continue
        if not anywhere and not rows.get(parent, ("",) * 6)[5].startswith("sshd"):
            continue
        lines.append([1 if int(p) in matches else 0, -int(age or 0), p])
    # A shared ControlMaster carries several panes: trust the port only when
    # it matches a single session.
    if shared and sum(line[0] for line in lines) > 1:
        for line in lines:
            line[0] = 0
    candidates = [line[2] for line in sorted(lines, key=lambda row: (-row[0], -row[1], " ".join(map(str, row))))]
    if previous in candidates:
        return previous
    root = candidates[0] if candidates else ""
    if cwd:
        for p in candidates:
            try:
                if os.readlink("/proc/%s/cwd" % p) == cwd:
                    return p
            except OSError:
                pass
    return root


def proc_table(root, skip, extra, metrics, out):
    """Linux: the pane's tree from /proc, in ps's column order with the start
    as "@epoch". Returns the PIDs whose command line and folder need reading."""
    tick = sysconf("SC_CLK_TCK", 100)
    page_kib = sysconf("SC_PAGESIZE", 4096) // 1024
    stats = {pid: value for pid, value in proc_stats().items() if len(value[1]) > 21}
    parents = {pid: int(f[1]) for pid, (_, f) in stats.items()}
    uptime = float((read("/proc/uptime") or "0").split()[0])
    btime = 0
    for line in (read("/proc/stat") or "").splitlines():
        if line.startswith("btime "):
            btime = int(line.split()[1])
    want = tree_of(parents, root) if root in stats else {root}
    shown, fresh, owners = [], [], {}
    for p in sorted(want):
        if p not in stats:
            continue
        name, f = stats[p]
        start = int(f[19])
        age = max(0.0, uptime - start / tick)
        state = f[0] + ("s" if str(p) == f[3] else "") + ("l" if int(f[17]) > 1 else "") \
            + ("+" if f[4] != "0" and f[2] == f[5] else "")
        uid, kib = 0, int(f[21]) * page_kib
        for line in (read("/proc/%d/status" % p) or "").splitlines():
            if line.startswith("Uid:"):
                uid = int(line.split()[1])
            elif line.startswith("VmRSS:"):
                kib = int(line.split()[1])
        owners[p] = uid
        ticks = int(f[11]) + int(f[12])
        out.append("%d %s %.1f %d %d %s %s @%d %s\n" % (
            p, f[1], ticks / tick * 100 / age if age > 0 else 0, kib, uid, state, span(age),
            btime + start // tick, name))
        shown.append(p)
        if p not in skip:
            fresh.append(p)
    fresh += extra
    out.append("=%s\n+%s\n" % (joined(shown), joined(fresh)))
    if metrics in stats:
        _, f = stats[metrics]
        tty = int(f[4])
        major, minor = (tty >> 8) & 0xfff, (tty & 0xff) | ((tty >> 20) << 8)
        term = "pts/%d" % ((major - 136) * 256 + minor) if 136 <= major <= 143 else "tty%d" % minor if major == 4 else "?"
        out.append("~@%d %s %s %s %d %s %s\n" % (btime + int(f[19]) // tick, user_name(owners[metrics] if metrics in owners else owner(metrics) or 0), f[2], f[16],
                                               int(f[20]) // 1024, span(ticks_of(f) // tick), term))
    out.append("@@args\n")
    for p in fresh:
        if p in stats:
            out.append("%d %s %s\n" % (p, lstart(btime + int(stats[p][1][19]) // tick), command_line(p, stats[p][0])))
    return fresh


def ticks_of(f):
    return int(f[11]) + int(f[12])


FIELDS = ["-o", "pid=", "-o", "ppid=", "-o", "pcpu=", "-o", "rss=", "-o", "uid=", "-o", "stat=",
          "-o", "etime=", "-o", "lstart=", "-o", "comm="]
ARGS = ["-o", "pid=", "-o", "lstart=", "-o", "args="]


def table_rows(text):
    rows = []
    for line in text.splitlines():
        f = line.split()
        if len(f) > 4 and f[0].isdigit() and f[1].isdigit():
            rows.append((int(f[0]), int(f[1]), f[4]))
    return rows


def files(pids, out):
    if not pids:
        return
    if os.path.isdir("/proc/self"):
        # Every folder and executable link: "q/proc/PID/cwd" NUL target NUL.
        # Links of other users' processes have an empty target.
        for pid in pids:
            for kind in ("cwd", "exe"):
                path = "/proc/%d/%s" % (pid, kind)
                try:
                    os.lstat(path)
                except OSError:
                    continue
                try:
                    target = os.readlink(path)
                except OSError:
                    target = ""
                out.append("q%s\0%s\0" % (path, target))
    else:
        out.append(output(["lsof", "-nP", "-a", "-p", joined(pids), "-d", "cwd,txt", "-F0pfn"]))


def process_pass(args):
    """One Processes refresh: the table, command lines, the folders and
    executables of the processes that need them, and the selection's metrics."""
    args = (args + [""] * 10)[:10]
    scope, root, uid, known, again, metrics = args[:6]
    if scope == "session":
        root = session_root(args[1], args[6], args[7], args[8] == "shared", args[9] == "any")
        scope, uid, metrics = "pane", args[2], args[5] or root
    elif scope == "all" and not uid:
        uid = str(os.getuid())
    skip, extra = set(ids(known)), ids(again)
    out, wanted, proc = [], None, False
    if scope == "pane" and root.isdigit() and os.access("/proc/self/stat", os.R_OK):
        wanted = proc_table(int(root), skip, extra, int(metrics or root) if (metrics or root).isdigit() else None, out)
        proc = True
    elif scope == "pane" and root.isdigit():
        # The pane's tree is small: list PIDs and parents, then read full rows
        # only for the tree and the chain above it.
        parents = {pid: parent for pid, parent, _ in table_rows_pairs(output(["/bin/ps", "-axo", "pid=", "-o", "ppid="]))}
        wanted = sorted(tree_of(parents, int(root)))
        table = output(["/bin/ps", "-ww"] + FIELDS + ["-p", joined(wanted)]) if wanted else ""
        out.append(table.rstrip("\n") + "\n@@args\n")
        if wanted:
            out.append(output(["/bin/ps", "-ww"] + ARGS + ["-p", joined(wanted)]))
    else:
        result = run(["/bin/ps", "-axww"] + FIELDS)
        if not result or result[1] != 0:
            sys.stderr.write("Cannot read the process table\n")
            return None
        table = result[0]
        out.append(table.rstrip("\n") + "\n@@args\n")
        out.append(output(["/bin/ps", "-axww"] + ARGS))
        rows = table_rows(table)
        if scope == "pane":
            wanted = sorted(tree_of({pid: parent for pid, parent, _ in rows}, int(root), False)) if root.isdigit() else []
        else:
            wanted = [pid for pid, _, owner_id in rows if owner_id == uid and pid not in skip]
        wanted = wanted + [pid for pid in extra if pid not in wanted]
        extra = []
    out.append("\n@@files\n")
    files(list(wanted) + extra, out)
    out.append("\n@@metrics\n")
    if not proc and metrics:
        out.append(output(["/bin/ps", "-p", metrics, "-ww", "-o", "lstart=", "-o", "user=", "-o", "pgid=",
                           "-o", "nice=", "-o", "vsz=", "-o", "time=", "-o", "tty="]))
    out.append("\n@@root\n%s\n" % root)
    if uid:
        out.append("@@uid\n%s\n" % uid)
    return out


def table_rows_pairs(text):
    for line in text.splitlines():
        f = line.split()
        if len(f) >= 2 and f[0].isdigit() and f[1].isdigit():
            yield int(f[0]), int(f[1]), None


# Ports ------------------------------------------------------------------

SS = ["ss", "-H", "-lntup"]
LSOF = ["lsof", "-nP", "-w", "+c", "0", "-iTCP", "-sTCP:LISTEN", "-iUDP", "-F0pcnPt"]


def ports(args):
    """Listening sockets (ss on Linux, else lsof, else ss) and this session's
    Rex forwards. A remote machine has none of this session's forwards."""
    system, session, where = (args + ["", "", ""])[:3]
    out = []
    readers = [("ss", SS), ("lsof", LSOF), ("ss", SS)] if system == "Linux" else [("lsof", LSOF), ("ss", SS)]
    for name, argv in readers:
        if shutil.which(argv[0]):
            out.append("@@%s\n%s" % (name, output(argv)))
            break
    if where == "remote":
        out.append('\n@@forwards\n{"forwards":[]}\n')
    else:
        result = run(["rex", "forward", "ls", "-s", session, "--json"], merge=True)
        if result and result[1] == 0:
            out.append("\n@@forwards\n%s\n" % result[0].rstrip("\n"))
        else:
            out.append("\n@@forwarderror\n%s\n" % (result[0].rstrip("\n") if result else "rex: command not found"))
    return out


def listeners(_):
    if shutil.which("ss"):
        return ["@@ss\n", output(["ss", "-H", "-lntup"])]
    if shutil.which("lsof"):
        return ["@@lsof\n", output(["lsof", "-nP", "-w", "-iTCP", "-sTCP:LISTEN", "-iUDP"])]
    return []


def processes(_):
    result = run(["ps", "-axww", "-o", "pid=", "-o", "ppid=", "-o", "stat=", "-o", "pcpu=", "-o", "rss=",
                  "-o", "etime=", "-o", "args="])
    if not result:
        sys.stderr.write("Cannot run ps\n")
        return None
    return [result[0]]


COMMANDS = {"sample": sample, "pass": process_pass, "ports": ports, "ps": processes, "listeners": listeners}


def main(args):
    command = COMMANDS.get(args[0] if args else "")
    if not command:
        sys.stderr.write("Usage: activity <%s> <args…>\n" % "|".join(sorted(COMMANDS)))
        return 2
    try:
        out = command(args[1:])
    except (OSError, ValueError) as error:
        sys.stderr.write("Activity: %s\n" % error)
        return 1
    if out is None:
        return 1
    sys.stdout.buffer.write("".join(out).encode("utf-8", "surrogateescape"))
    return 0
