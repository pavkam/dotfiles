#!/usr/bin/env python3
"""User-space sshd test rig for machine-transparency tests.

Runs a throwaway OpenSSH server on 127.0.0.1 as the current user, with its own
host and client keys, and writes a private ssh_config. It never reads or
changes ~/.ssh. Work panes reach it with `ssh -F <dir>/ssh_config -t rigbox`.

  ssh_rig.py start    start (or reuse) the rig and print the ssh_config path
  ssh_rig.py stop     stop sshd and the rig's ControlMaster sockets
  ssh_rig.py env      print shell exports (eval "$(ssh_rig.py env)")
  ssh_rig.py status   print running or stopped; exit 1 when stopped

Host aliases in the ssh_config:
  rigbox    the rig over a ControlMaster (ControlPersist 60) like a mux user
  rigplain  the same server without multiplexing
  rigjump   rigbox reached through rigbox (ProxyJump) for nested-hop tests
  rigauth   wrong client key: authentication fails (BatchMode, no prompt)
  rigdown   a closed port: connection refused

The rig lives in <repo>/.tmp/sshrig, or $REX_SSH_RIG. $REX_SSH_RIG_PORT picks
the port (default 2299). Sessions on the rig get REX_RIG=1 and
START_MENU_DONE=1 in their environment, so tests can prove that a command
really ran over SSH and the remote shell skips the start menu.

Library use (screens.py): acquire() starts the rig and registers the calling
process; release() stops it once no registered process remains alive.
"""
import os, shutil, signal, socket, subprocess, sys, time

HERE = os.path.dirname(os.path.realpath(__file__))
REPO = os.path.realpath(os.path.join(HERE, "..", "..", ".."))
DIR = os.path.abspath(os.environ.get("REX_SSH_RIG") or os.path.join(REPO, ".tmp", "sshrig"))
PORT = int(os.environ.get("REX_SSH_RIG_PORT") or 2299)
SSHD = shutil.which("sshd") or "/usr/sbin/sshd"
CONFIG = os.path.join(DIR, "ssh_config")
ALIASES = ("rigbox", "rigplain", "rigjump", "rigauth", "rigdown")


def path(name):
    return os.path.join(DIR, name)


def keygen(name):
    if not os.path.exists(path(name)):
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "rex-ssh-rig",
                        "-f", path(name)], check=True)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def write_files():
    os.makedirs(DIR, mode=0o700, exist_ok=True)
    os.chmod(DIR, 0o700)
    for name in ("host_ed25519", "client_ed25519", "wrong_ed25519"):
        keygen(name)
    shutil.copyfile(path("client_ed25519.pub"), path("authorized_keys"))
    os.chmod(path("authorized_keys"), 0o600)
    with open(path("sshd_config"), "w") as f:
        f.write(f"""# Throwaway test server written by ssh_rig.py
Port {PORT}
ListenAddress 127.0.0.1
HostKey {path("host_ed25519")}
PidFile {path("sshd.pid")}
AuthorizedKeysFile {path("authorized_keys")}
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
AllowTcpForwarding yes
AllowStreamLocalForwarding yes
SetEnv REX_RIG=1 START_MENU_DONE=1
LogLevel ERROR
""")
    with open(path("host_ed25519.pub")) as f:
        key = " ".join(f.read().split()[:2])
    with open(path("known_hosts"), "w") as f:
        f.write(f"[127.0.0.1]:{PORT} {key}\n")
    user = os.environ.get("USER") or subprocess.run(["id", "-un"], capture_output=True, text=True).stdout.strip()
    common = f"""  HostName 127.0.0.1
  Port {PORT}
  User {user}
  IdentitiesOnly yes
  UserKnownHostsFile {path("known_hosts")}
  StrictHostKeyChecking yes
  BatchMode yes
  ConnectTimeout 5
"""
    client = f"  IdentityFile {path('client_ed25519')}\n"
    with open(CONFIG, "w") as f:
        f.write("# Private client config for the ssh_rig.py test server\n")
        f.write(f"Host rigbox\n{common}{client}  ControlMaster auto\n"
                f"  ControlPath {path('cm-%C')}\n  ControlPersist 60\n\n")
        f.write(f"Host rigplain\n{common}{client}  ControlMaster no\n  ControlPath none\n\n")
        f.write(f"Host rigjump\n{common}{client}  ProxyJump rigbox\n  ControlMaster no\n  ControlPath none\n\n")
        f.write(f"Host rigauth\n{common}  IdentityFile {path('wrong_ed25519')}\n  ControlPath none\n\n")
        # ssh uses the first value it reads, so the closed port goes before the common block.
        f.write(f"Host rigdown\n  Port {free_port()}\n{common}{client}  ControlPath none\n")


def pid():
    try:
        with open(path("sshd.pid")) as f:
            value = int(f.read().strip())
        os.kill(value, 0)
        return value
    except (OSError, ValueError):
        return None


def reachable(alias="rigplain"):
    out = subprocess.run(["ssh", "-F", CONFIG, alias, "echo $REX_RIG"], capture_output=True,
                         text=True, timeout=15)
    return out.returncode == 0 and out.stdout.strip() == "1"


def start():
    if pid() and os.path.exists(CONFIG) and reachable():
        return CONFIG
    stop(quiet=True)
    write_files()
    subprocess.run([SSHD, "-f", path("sshd_config"), "-E", path("sshd.log")], check=True)
    for _ in range(50):
        if pid():
            try:
                if reachable():
                    return CONFIG
            except subprocess.TimeoutExpired:
                pass
        time.sleep(0.1)
    log = open(path("sshd.log")).read() if os.path.exists(path("sshd.log")) else ""
    stop(quiet=True)
    raise SystemExit(f"ssh rig did not start on 127.0.0.1:{PORT}\n{log}")


def stop(quiet=False):
    if os.path.exists(CONFIG):
        for alias in ("rigbox",):
            subprocess.run(["ssh", "-F", CONFIG, "-O", "exit", alias], capture_output=True, timeout=10)
    value = pid()
    if value:
        os.kill(value, signal.SIGTERM)
        for _ in range(30):
            if not pid():
                break
            time.sleep(0.1)
    # Masters of other aliases, or sshd children left by a crashed run.
    subprocess.run(["pkill", "-f", f"sshd -f {path('sshd_config')}"], capture_output=True)
    subprocess.run(["pkill", "-f", f"ssh: {path('cm-')}"], capture_output=True)
    for name in os.listdir(DIR) if os.path.isdir(DIR) else ():
        if name.startswith("cm-"):
            try:
                os.unlink(path(name))
            except OSError:
                pass
    if not quiet:
        print("stopped")


def users_dir():
    return path("users")


def acquire():
    """Start the rig and register this process as a user."""
    config = start()
    os.makedirs(users_dir(), exist_ok=True)
    open(os.path.join(users_dir(), str(os.getpid())), "w").close()
    return config


def release():
    """Unregister this process and stop the rig when no live user remains."""
    if not os.path.isdir(users_dir()):
        return stop(quiet=True)
    try:
        os.unlink(os.path.join(users_dir(), str(os.getpid())))
    except OSError:
        pass
    for name in os.listdir(users_dir()):
        try:
            os.kill(int(name), 0)
            return
        except (OSError, ValueError):
            os.unlink(os.path.join(users_dir(), name))
    stop(quiet=True)


def main():
    command = sys.argv[1] if len(sys.argv) > 1 else "status"
    if command == "start":
        print(start())
    elif command == "stop":
        stop()
    elif command == "env":
        config = start()
        print(f"export REX_SSH_RIG={DIR}\nexport REX_SSH_RIG_CONFIG={config}\nexport REX_SSH_RIG_PORT={PORT}")
    elif command == "status":
        running = pid() is not None
        print(f"running pid {pid()} port {PORT} config {CONFIG}" if running else "stopped")
        sys.exit(0 if running else 1)
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main()
