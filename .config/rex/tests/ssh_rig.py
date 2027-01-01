#!/usr/bin/env python3
"""User-space sshd test rig for machine-transparency tests.

Runs a throwaway OpenSSH server on 127.0.0.1 as the current user, with its own
host and client keys, and writes a private ssh_config. It never reads or
changes ~/.ssh. Work panes reach it with `ssh -F <dir>/ssh_config -t rigbox`.

  ssh_rig.py start    start (or reuse) the rig and print the ssh_config path
  ssh_rig.py stop     stop sshd and the rig's ControlMaster sockets
  ssh_rig.py env      print shell exports (eval "$(ssh_rig.py env)")
  ssh_rig.py status   print running or stopped; exit 1 when stopped
  ssh_rig.py rex-start [NAME]   start a sandboxed Rex server: rigrex (default) or rigmac
  ssh_rig.py rex-stop [NAME]    stop one, or every, sandboxed Rex server
  ssh_rig.py rex [NAME] ARGS…   run "rex -S ssh://NAME ARGS…" with the rig's ssh

rigrex runs this checkout's Rex config (dotfiles.lua, lib, plugins, backend) under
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
  rigmac    a second sandboxed Rex server (port + 2), e.g. a stand-in client
  rigauthbox  its own sshd and key file (port + 3); auth_start() returns the key
            file that auth-failure tests may rename without affecting others

The rig lives in <repo>/.tmp/sshrig, or $REX_SSH_RIG. A path too long for its
sockets moves it to /tmp/rexrig-<uid>-<id> until it stops. $REX_SSH_RIG_PORT
picks the port (default 2299). Sessions on the rig get REX_RIG=1 and
START_MENU_DONE=1 in their environment, so tests can prove that a command
really ran over SSH and the remote shell skips the start menu.

Library use (screens.py): acquire() starts the rig and registers the calling
process; release() stops it once no registered process remains alive.
"""
import hashlib, json, os, shutil, signal, socket, subprocess, sys, time

HERE = os.path.dirname(os.path.realpath(__file__))
REPO = os.path.realpath(os.path.join(HERE, "..", "..", ".."))
DIR = CHOSEN_DIR = os.path.abspath(os.environ.get("REX_SSH_RIG") or os.path.join(REPO, ".tmp", "sshrig"))
FOLDER_ID = hashlib.sha256(os.path.realpath(DIR).encode()).hexdigest()[:8]
# macOS allows 103 bytes for a socket path, and ssh's cm-%C with its temporary
# suffix takes 61 of them. A rig in a deeper folder lives in /tmp until it stops.
RELOCATED = len(DIR) > 42
if RELOCATED:
    # The real path: a board's path is home-relative only when $HOME has no link.
    DIR = os.path.realpath(f"/tmp/rexrig-{os.getuid()}-{FOLDER_ID}")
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


def read_text(name):
    with open(name) as f:
        return f.read()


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
    # A live rig is shared: never restart it from here, even when a probe is
    # slow under load, since a restart stops every sandbox and rewrites the
    # client config without their hosts.
    if pid() and os.path.exists(CONFIG):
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
    log = read_text(path("sshd.log")) if os.path.exists(path("sshd.log")) else ""
    stop(quiet=True)
    raise SystemExit(f"ssh rig did not start on 127.0.0.1:{PORT}\n{log}")


def stop(quiet=False):
    rex_stop(quiet=True)
    subprocess.run(["pkill", "-f", f"sshd -f {path('sshd_authbox_config')}"], capture_output=True)
    subprocess.run(["pkill", "-f", f"sshd -f {path('sshd_rex_config')}"], capture_output=True)  # older rigs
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
    if RELOCATED:
        shutil.rmtree(DIR, ignore_errors=True)
    if not quiet:
        print("stopped")


SANDBOXES = {"rigrex": 1, "rigmac": 2, "rigtarget": 4}  # name: port offset (3 is rigauthbox)
AUTH_OFFSET = 3  # rigauthbox: its own sshd and key file, for auth-failure tests


def auth_start():
    """A private sshd whose key file tests may remove without affecting others."""
    start()
    keys = path("authorized_keys_authbox")
    if not os.path.exists(keys) and not os.path.exists(keys + ".off"):
        shutil.copyfile(path("client_ed25519.pub"), keys)
        os.chmod(keys, 0o600)
    with open(path("sshd_authbox_config"), "w") as f:
        f.write(read_text(path("sshd_config"))
                .replace(f"Port {PORT}\n", f"Port {PORT + AUTH_OFFSET}\n")
                .replace(path("sshd.pid"), path("sshd-authbox.pid"))
                .replace(path("authorized_keys"), keys))
    with open(path("host_ed25519.pub")) as f:
        key = " ".join(f.read().split()[:2])
    known = read_text(path("known_hosts"))
    if f"[127.0.0.1]:{PORT + AUTH_OFFSET} " not in known:
        with open(path("known_hosts"), "a") as f:
            f.write(f"[127.0.0.1]:{PORT + AUTH_OFFSET} {key}\n")
    if "Host rigauthbox\n" not in read_text(CONFIG):
        with open(CONFIG, "a") as f:
            f.write(f"\nHost rigauthbox\n  HostName 127.0.0.1\n  Port {PORT + AUTH_OFFSET}\n"
                    f"  User {os.environ.get('USER', '')}\n  IdentityFile {path('client_ed25519')}\n"
                    f"  IdentitiesOnly yes\n  UserKnownHostsFile {path('known_hosts')}\n"
                    f"  StrictHostKeyChecking yes\n  BatchMode yes\n  ConnectTimeout 5\n  ControlPath none\n")
    try:
        with open(path("sshd-authbox.pid")) as f:
            os.kill(int(f.read().strip()), 0)
    except (OSError, ValueError):
        subprocess.run([SSHD, "-f", path("sshd_authbox_config"), "-E", path("sshd-authbox.log")], check=True)
        time.sleep(0.3)
    return keys


def sandbox(name="rigrex"):
    if name not in SANDBOXES:
        raise SystemExit(f"Unknown rig Rex server {name}; choose {', '.join(SANDBOXES)}")
    base = REX_DIR if name == "rigrex" else os.path.join(DIR, name)
    # Rex caches client ssh connections by destination, with the socket path it
    # found there, so another rig instance (REX_SSH_RIG_PORT) names its
    # sandboxes apart by port and folder: rigrex-2400-1a2b3c4d.
    alias = name if PORT == 2299 else f"{name}-{PORT}-{FOLDER_ID}"
    # Tests that assert on host names can keep the Tasks origin plain while
    # the ssh alias stays unique (REX_SSH_RIG_ORIGIN=plain).
    origin = name if os.environ.get("REX_SSH_RIG_ORIGIN") == "plain" else alias
    return {"name": name, "alias": alias, "origin": origin, "port": PORT + SANDBOXES[name], "dir": base, "home": os.path.join(base, "home"),
            "run": os.path.join(base, "run"), "config": path(f"sshd_{name}_config"), "pid": path(f"sshd-{name}.pid"),
            "address": "ssh://" + alias}


def config_file(name="rigrex"):
    """The sandbox's config.yaml. Rex servers and the backend read it through DOTFILES_CONFIG, and
    bundles the sandbox runs over ssh find it in ~/.dotfiles."""
    return os.path.join(sandbox(name)["home"], ".dotfiles", "config.yaml")


def tasks_config(name="rigrex"):
    """The sandbox's tasks settings (origin, master, ...)."""
    sys.path.insert(0, os.path.join(CHECKOUT_REX, "backend"))
    from rexbackend import settings
    return dict(settings.load(config_file(name)).get("tasks") or {})


def write_tasks_config(name, tasks):
    """Write the sandbox's tasks settings and the JSON mirror that Lua plugins read from the cache."""
    sys.path.insert(0, os.path.join(CHECKOUT_REX, "backend"))
    from rexbackend import settings
    home = sandbox(name)["home"]
    data = {"tasks": tasks}
    os.makedirs(os.path.dirname(config_file(name)), exist_ok=True)
    with open(config_file(name), "w") as f:
        f.write("\n".join(["tasks:", *settings.dump_yaml(tasks, 2)]) + "\n")
    os.makedirs(os.path.join(home, ".cache", "dotfiles"), exist_ok=True)
    with open(os.path.join(home, ".cache", "dotfiles", "config.json"), "w") as f:
        json.dump(data, f)


def rex_env(name="rigrex"):
    """Environment of a sandboxed Rex server's sessions."""
    box = sandbox(name)
    return {
        "HOME": box["home"], "XDG_RUNTIME_DIR": box["run"], "XDG_CONFIG_HOME": os.path.join(box["home"], ".config"),
        "DOTFILES_CONFIG": config_file(name),
        "XDG_STATE_HOME": os.path.join(box["home"], ".local", "state"),
        "XDG_DATA_HOME": os.path.join(box["home"], ".local", "share"),
        "REX_RIG": "1", "START_MENU_DONE": "1",
        # OpenSSH reads ~/.ssh/config from the passwd home, not $HOME, so the
        # sandbox reaches the other rig hosts through the -F wrapper.
        "PATH": REX_BIN + ":/usr/local/bin:/usr/bin:/bin",
    }


def server_env(name="rigrex"):
    """The environment that starts or stops a sandboxed server from here.

    A Rex pane sets REX_SERVER to the user's own server, and it would win over
    the sandbox's folders: "rex server stop" must never reach that one.
    """
    env = {k: v for k, v in os.environ.items() if not k.startswith("REX_")}
    return dict(env, **rex_env(name))


def write_rex_files(name="rigrex"):
    box = sandbox(name)
    # Sandbox sshds share the host key; older rigs lack their known_hosts lines.
    with open(path("host_ed25519.pub")) as f:
        key = " ".join(f.read().split()[:2])
    known = read_text(path("known_hosts")) if os.path.exists(path("known_hosts")) else ""
    with open(path("known_hosts"), "a") as f:
        for other in SANDBOXES.values():
            if f"[127.0.0.1]:{PORT + other} " not in known:
                f.write(f"[127.0.0.1]:{PORT + other} {key}\n")
    config_text = read_text(CONFIG)
    with open(CONFIG, "a") as f:
        for other, offset in SANDBOXES.items():
            other_alias = sandbox(other)["alias"]
            if f"Host {other_alias}\n" not in config_text:
                f.write(f"\nHost {other_alias}\n  HostName 127.0.0.1\n  Port {PORT + offset}\n  User {os.environ.get('USER', '')}\n"
                        f"  IdentityFile {path('client_ed25519')}\n  IdentitiesOnly yes\n"
                        f"  UserKnownHostsFile {path('known_hosts')}\n  StrictHostKeyChecking yes\n  BatchMode yes\n"
                        f"  ConnectTimeout 5\n  ControlPath none\n")
    rex_config = os.path.join(box["home"], ".config", "rex")
    for folder in (box["home"], box["run"], REX_BIN, rex_config, os.path.join(box["home"], ".ssh")):
        os.makedirs(folder, mode=0o700, exist_ok=True)
    # An empty home makes zsh start its first-run wizard, which swallows the
    # first typed keys (tests then type "sh -F …" instead of "ssh -F …").
    # A login shell on a Mac puts the system folders first, and with them an ssh
    # that does not know the rig's hosts.
    login = f'# Rig sandbox shell\nexport PATH="{REX_BIN}:$PATH"\n'
    for rc, text in ((".zprofile", login), (".bash_profile", login),
                     (".zshrc", "# Rig sandbox shell\nPROMPT='%n@" + name + ":%~ %# '\n"),
                     (".bashrc", "# Rig sandbox shell\n")):
        rc_path = os.path.join(box["home"], rc)
        if not os.path.exists(rc_path):
            with open(rc_path, "w") as f:
                f.write(text)
    os.chmod(box["run"], 0o700)
    for item in ("dotfiles.lua", "sidebars.lua", "lib", "plugins", "backend"):
        link = os.path.join(rex_config, item)
        if not os.path.islink(link):
            os.symlink(os.path.join(CHECKOUT_REX, item), link)
    with open(os.path.join(rex_config, "init.lua"), "w") as f:
        f.write('-- Sandboxed rig server: the shared dotfiles config only.\nrequire("dotfiles")\n')
    # Tasks names this host in qualified block IDs (block:…@origin).
    write_tasks_config(name, {"origin": box["origin"]})
    # The sandbox's own ssh reaches the other sandboxes by name.
    shutil.copyfile(CONFIG, os.path.join(box["home"], ".ssh", "config"))
    os.chmod(os.path.join(box["home"], ".ssh", "config"), 0o600)
    wrapper = os.path.join(REX_BIN, "ssh")
    real = shutil.which("ssh", path=os.environ.get("PATH", "").replace(REX_BIN, "")) or "/usr/bin/ssh"
    with open(wrapper, "w") as f:
        f.write(f"#!/bin/sh\n# The rig's private ssh_config for rex -S ssh://rigrex.\nexec {real} -F {CONFIG} \"$@\"\n")
    os.chmod(wrapper, 0o755)
    # The sandbox PATH has no per-user folder, where install.sh puts rex.
    program, link = shutil.which("rex"), os.path.join(REX_BIN, "rex")
    if program and not os.path.lexists(link):
        os.symlink(os.path.realpath(program), link)
    env = " ".join(f"{k}={v}" for k, v in rex_env(name).items())
    with open(box["config"], "w") as f:
        f.write(read_text(path("sshd_config"))
                .replace(f"Port {PORT}\n", f"Port {box['port']}\n")
                .replace(path("sshd.pid"), box["pid"])
                .replace("SetEnv REX_RIG=1 START_MENU_DONE=1", "SetEnv " + env))


def rex_pid(name="rigrex"):
    try:
        with open(sandbox(name)["pid"]) as f:
            value = int(f.read().strip())
        os.kill(value, 0)
        return value
    except (OSError, ValueError):
        return None


def rex_cli(*args, name="rigrex"):
    """argv and env to run rex against a sandbox server from this machine."""
    env = dict(os.environ, PATH=REX_BIN + os.pathsep + os.environ.get("PATH", ""))
    return ["rex", "-S", sandbox(name)["address"]] + list(args), env


def rex(*args, timeout=60, name="rigrex"):
    argv, env = rex_cli(*args, name=name)
    return subprocess.run(argv, env=env, capture_output=True, text=True, timeout=timeout)


def run_server(name):
    """Runs the sandboxed server itself: launchd, which rex would ask on a
    Mac, cannot load a job from an external disk."""
    env = server_env(name)
    def answers():
        return subprocess.run(["rex", "--autostart=false", "ls"], env=env, capture_output=True, timeout=20).returncode == 0
    if answers():
        return
    with open(path(f"server-{name}.log"), "a") as log:
        subprocess.Popen(["rex", "server", "run"], env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                         start_new_session=True)
    for _ in range(50):
        if answers():
            return
        time.sleep(0.1)


def rex_start(name="rigrex"):
    start()
    box = sandbox(name)
    write_rex_files(name)
    if not rex_pid(name):
        subprocess.run([SSHD, "-f", box["config"], "-E", path(f"sshd-{name}.log")], check=True)
    for _ in range(50):
        if rex_pid(name):
            break
        time.sleep(0.1)
    os.makedirs(users_dir(), exist_ok=True)
    open(os.path.join(users_dir(), "rex-" + name), "w").close()
    if sys.platform == "darwin":
        run_server(name)
    result = rex("ls", "--json", name=name)
    if result.returncode:
        raise SystemExit(f"{name} did not answer: {result.stderr.strip() or result.stdout.strip()}")
    return box["address"]


def rex_stop(quiet=False, name=None):
    for each in ([name] if name else list(SANDBOXES)):
        box = sandbox(each)
        if rex_pid(each) or os.path.isdir(box["run"]):
            subprocess.run(["rex", "server", "stop"], env=server_env(each),
                           capture_output=True, timeout=20)
        value = rex_pid(each)
        if value:
            os.kill(value, signal.SIGTERM)
            for _ in range(30):
                if not rex_pid(each):
                    break
                time.sleep(0.1)
        subprocess.run(["pkill", "-f", f"sshd -f {box['config']}"], capture_output=True)
        for marker in ("rex-" + each, "rex-server"):
            try:
                os.unlink(os.path.join(users_dir(), marker))
            except OSError:
                pass
        if not quiet:
            print(f"{each} stopped")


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
        if name.startswith("rex-"):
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
        print(f"export REX_SSH_RIG={CHOSEN_DIR}\nexport REX_SSH_RIG_CONFIG={config}\nexport REX_SSH_RIG_PORT={PORT}")
        if os.path.exists(os.path.join(REX_BIN, "ssh")):
            print(f"export PATH={REX_BIN}:$PATH\nexport REX_RIG_SERVER={REX_ADDRESS}")
    elif command == "rex-start":
        print(rex_start(sys.argv[2] if len(sys.argv) > 2 else "rigrex"))
    elif command == "rex-stop":
        rex_stop(name=sys.argv[2] if len(sys.argv) > 2 else None)
        if not any(n.startswith("rex-") for n in (os.listdir(users_dir()) if os.path.isdir(users_dir()) else [])):
            release()
    elif command == "rex":
        args = sys.argv[2:]
        name = "rigrex"
        if args and args[0] in SANDBOXES:
            name, args = args[0], args[1:]
        result = rex(*args, name=name)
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
