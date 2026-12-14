"""Host: facts about a pane's machine for lib/ui/host.lua.

  host client-port <pid>   the TCP port of pid's connection, decimal, or nothing
  host session <port>      layers started from SSH sessions that came in from
                           client port <port> (records for host.parse_session)
  host free-port           a free loopback TCP port
"""
import os
import re
import shutil
import socket
import subprocess
import sys

LAYERS = {"ssh", "sudo", "su", "doas", "docker", "podman", "nerdctl"}
SHELLS = {"sh", "bash", "zsh", "fish", "dash", "ksh"}


def read(path, mode="rb"):
    try:
        with open(path, mode) as handle:
            return handle.read()
    except OSError:
        return None


def client_port(pid):
    fd_dir = "/proc/%d/fd" % pid
    if os.path.isdir(fd_dir):
        inodes = set()
        for name in os.listdir(fd_dir):
            try:
                match = re.fullmatch(r"socket:\[(\d+)\]", os.readlink(os.path.join(fd_dir, name)))
            except OSError:
                continue
            if match:
                inodes.add(match.group(1))
        for table in ("/proc/net/tcp", "/proc/net/tcp6"):
            for line in (read(table, "r") or "").splitlines()[1:]:
                fields = line.split()
                if len(fields) > 9 and fields[9] in inodes:
                    return int(fields[1].rsplit(":", 1)[1], 16)
        return None
    if not shutil.which("lsof"):
        return None
    found = subprocess.run(["lsof", "-nP", "-a", "-p", str(pid), "-iTCP", "-Fn"],
                           capture_output=True, text=True, timeout=2).stdout
    match = re.search(r"^n.*:(\d+)->", found, re.M)
    return int(match.group(1)) if match else None


def stat_ppid(pid):
    data = read("/proc/%s/stat" % pid, "r") or ""
    # The command name may hold spaces and parentheses; fields follow the last ")".
    rest = data[data.rfind(")") + 2:].split()
    return rest[1] if len(rest) > 1 else "0"


def comm(pid):
    return (read("/proc/%s/comm" % pid, "r") or "").strip()


def session(port):
    marker = re.compile(rb"(?:^|\0)SSH_CONNECTION=[^ \0]* %d " % port)
    out, sessions = [], 0
    for pid in filter(str.isdigit, os.listdir("/proc")):
        environ = read("/proc/%s/environ" % pid)
        if not environ or not marker.search(environ):
            continue
        name = comm(pid)
        if name in LAYERS:
            cmdline = read("/proc/%s/cmdline" % pid) or b""
            out.append(("%s %s\0" % (pid, stat_ppid(pid))).encode() + cmdline + b"\1")
        elif name in SHELLS and comm(stat_ppid(pid)).startswith("sshd"):
            sessions += 1
    out.append(("S %d\1" % sessions).encode())
    return b"".join(out)


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def main(args):
    command = args[0] if args else ""
    if command == "client-port" and len(args) == 2:
        port = client_port(int(args[1]))
        if port:
            print(port)
        return 0
    if command == "session" and len(args) == 2:
        sys.stdout.buffer.write(session(int(args[1])))
        return 0
    if command == "free-port":
        print(free_port())
        return 0
    sys.stderr.write("Usage: host <client-port PID|session PORT|free-port>\n")
    return 2
