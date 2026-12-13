#!/usr/bin/env python3
"""User-space sshd test rig for machine-transparency tests.

Runs a throwaway OpenSSH server on 127.0.0.1 as the current user, with its own
host and client keys, and writes a private ssh_config. It never reads or
changes ~/.ssh. Work panes reach it with `ssh -F <dir>/ssh_config -t rigbox`.

  ssh_rig.py start    start (or reuse) the rig and print the ssh_config path
  ssh_rig.py stop     stop sshd and the rig's ControlMaster sockets
  ssh_rig.py env      print shell exports (eval "$(ssh_rig.py env)")
  ssh_rig.py status   print running or stopped; exit 1 when stopped
  ssh_rig.py rex-start  also start "rigrex", a sandboxed second Rex server
  ssh_rig.py rex-stop   stop the rigrex server and its sshd
  ssh_rig.py rex ARGS…  run "rex -S ssh://rigrex ARGS…" with the rig's ssh

rigrex runs this checkout's Rex config (dotfiles.lua, lib, plugins) under
<rig>/rex/home and <rig>/rex/run. Reach it with PATH=<rig>/bin:$PATH (an ssh
wrapper that adds -F <rig>/ssh_config) and rex -S ssh://rigrex. It never
touches ~/.config/rex, ~/.ssh or the user's Rex hosts.

Host aliases in the ssh_config:
  rigbox    the rig over a ControlMaster (ControlPersist 60) like a mux user
  rigplain  the same server without multiplexing
  rigjump   rigbox reached through rigbox (ProxyJump) for nested-hop tests
  rigauth   wrong client key: authentication fails (BatchMode, no prompt)
  rigdown   a closed port: connection refused
  rigrex    the rigrex sshd (port + 1): sessions run the sandboxed Rex server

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
ALIASES = ("rigbox", "rigplain", "rigjump", "rigauth", "rigdown", "rigrex")
# rigrex: a second sshd whose sessions see a private HOME and runtime folder,
# so "rex -S ssh://rigrex" finds or starts a sandboxed Rex server there.
REX_DIR = os.path.join(DIR, "rex")
REX_HOME = os.path.join(REX_DIR, "home")
REX_RUN = os.path.join(REX_DIR, "run")
REX_BIN = os.path.join(DIR, "bin")
REX_ADDRESS = "ssh://rigrex"
CHECKOUT_REX = os.path.realpath(os.path.join(HERE, ".."))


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
        f.write(f"[127.0.0.1]:{PORT} {key}\n[127.0.0.1]:{PORT + 1} {key}\n")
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
        f.write(f"Host rigrex\n  Port {PORT + 1}\n{common}{client}  ControlPath none\n\n")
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
    rex_stop(quiet=True)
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


def rex_env():
    """Environment of the sandboxed Rex server's sessions."""
    return {
        "HOME": REX_HOME, "XDG_RUNTIME_DIR": REX_RUN, "XDG_CONFIG_HOME": os.path.join(REX_HOME, ".config"),
        "XDG_STATE_HOME": os.path.join(REX_HOME, ".local", "state"), "XDG_DATA_HOME": os.path.join(REX_HOME, ".local", "share"),
        "REX_RIG": "1", "START_MENU_DONE": "1",
    }


def write_rex_files():
    # The rigrex sshd (port + 1) shares the host key; older rigs lack its line.
    with open(path("host_ed25519.pub")) as f:
        key = " ".join(f.read().split()[:2])
    known = open(path("known_hosts")).read() if os.path.exists(path("known_hosts")) else ""
    if f"[127.0.0.1]:{PORT + 1} " not in known:
        with open(path("known_hosts"), "a") as f:
            f.write(f"[127.0.0.1]:{PORT + 1} {key}\n")
    for folder in (REX_HOME, REX_RUN, REX_BIN, os.path.join(REX_HOME, ".config", "rex")):
        os.makedirs(folder, mode=0o700, exist_ok=True)
    os.chmod(REX_RUN, 0o700)
    config = os.path.join(REX_HOME, ".config", "rex")
    for name in ("dotfiles.lua", "sidebars.lua", "lib", "plugins"):
        link = os.path.join(config, name)
        if not os.path.islink(link):
            os.symlink(os.path.join(CHECKOUT_REX, name), link)
    with open(os.path.join(config, "init.lua"), "w") as f:
        f.write('-- Sandboxed rig server: the shared dotfiles config only.\nrequire("dotfiles")\n')
    wrapper = os.path.join(REX_BIN, "ssh")
    real = shutil.which("ssh", path=os.environ.get("PATH", "").replace(REX_BIN, "")) or "/usr/bin/ssh"
    with open(wrapper, "w") as f:
        f.write(f"#!/bin/sh\n# The rig's private ssh_config for rex -S ssh://rigrex.\nexec {real} -F {CONFIG} \"$@\"\n")
    os.chmod(wrapper, 0o755)
    env = " ".join(f"{k}={v}" for k, v in rex_env().items())
    with open(path("sshd_rex_config"), "w") as f:
        f.write(open(path("sshd_config")).read()
                .replace(f"Port {PORT}\n", f"Port {PORT + 1}\n")
                .replace(path("sshd.pid"), path("sshd-rex.pid"))
                .replace("SetEnv REX_RIG=1 START_MENU_DONE=1", "SetEnv " + env))


def rex_pid():
    try:
        with open(path("sshd-rex.pid")) as f:
            value = int(f.read().strip())
        os.kill(value, 0)
        return value
    except (OSError, ValueError):
        return None


def rex_cli(*args):
    """argv and env to run rex against rigrex from this machine."""
    env = dict(os.environ, PATH=REX_BIN + os.pathsep + os.environ.get("PATH", ""))
    return ["rex", "-S", REX_ADDRESS] + list(args), env


def rex(*args, timeout=60):
    argv, env = rex_cli(*args)
    return subprocess.run(argv, env=env, capture_output=True, text=True, timeout=timeout)


def rex_start():
    start()
    write_rex_files()
    if not rex_pid():
        subprocess.run([SSHD, "-f", path("sshd_rex_config"), "-E", path("sshd-rex.log")], check=True)
    for _ in range(50):
        if rex_pid():
            break
        time.sleep(0.1)
    os.makedirs(users_dir(), exist_ok=True)
    open(os.path.join(users_dir(), "rex-server"), "w").close()
    result = rex("ls", "--json")
    if result.returncode:
        raise SystemExit(f"rigrex did not answer: {result.stderr.strip() or result.stdout.strip()}")
    return REX_ADDRESS


def rex_stop(quiet=False):
    if rex_pid() or os.path.isdir(REX_RUN):
        env = dict(os.environ, **rex_env())
        subprocess.run(["rex", "server", "stop"], env=env, capture_output=True, timeout=20)
    value = rex_pid()
    if value:
        os.kill(value, signal.SIGTERM)
        for _ in range(30):
            if not rex_pid():
                break
            time.sleep(0.1)
    subprocess.run(["pkill", "-f", f"sshd -f {path('sshd_rex_config')}"], capture_output=True)
    try:
        os.unlink(os.path.join(users_dir(), "rex-server"))
    except OSError:
        pass
    if not quiet:
        print("rigrex stopped")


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
        if name == "rex-server":
            return  # rex-start keeps the rig until rex-stop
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
        if os.path.exists(os.path.join(REX_BIN, "ssh")):
            print(f"export PATH={REX_BIN}:$PATH\nexport REX_RIG_SERVER={REX_ADDRESS}")
    elif command == "rex-start":
        print(rex_start())
    elif command == "rex-stop":
        rex_stop()
        release_marker = os.path.join(users_dir(), "rex-server")
        if not os.path.exists(release_marker):
            release()
    elif command == "rex":
        result = rex(*sys.argv[2:])
        sys.stdout.write(result.stdout)
        sys.stderr.write(result.stderr)
        sys.exit(result.returncode)
    elif command == "status":
        running = pid() is not None
        print(f"running pid {pid()} port {PORT} config {CONFIG}" if running else "stopped")
        sys.exit(0 if running else 1)
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main()
