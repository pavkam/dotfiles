#!/usr/bin/env python3
"""Machine-transparency matrix: every plugin, local and over the SSH rig.

For each plugin and case it opens the plugin from a private Rex session,
captures PNG + TXT at each size and writes summary.md with automatic flags.

Cases
  local     the source pane is local
  ssh       the source pane runs ssh rigbox, at /tmp
  repo      ssh rigbox inside this git checkout
  jump      ssh rigjump (ProxyJump rigbox) at /tmp
  follow    open locally, then ssh in the source pane (badge/data should flip)
  back      continue from follow: exit ssh (flips back to local)
  down      ssh in, open, then pause the rig sshd: a refresh must time out, not hang
  auth      ssh rigplain (no master), open, drop the key and the private masters:
            a refresh shows an auth error while the pane stays in ssh

  transparency.py --plugins files,activity --cases local,ssh --sizes 90x28

--server rigrex runs the whole matrix on the rig's sandboxed Rex server (a
second Rex host): sessions, plugin actions and captures all go there, so
"local" is a block on that host and "ssh"/"jump" are its blocks running ssh.
"""
import argparse, json, os, shutil, signal, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import screens, ssh_rig  # noqa: E402

REPO = ssh_rig.REPO
PLUGINS = ["files", "tree", "activity", "tasks", "browser"]
CASES = ["local", "ssh", "repo", "jump", "follow", "back", "down", "auth"]
REMOTE = {"ssh", "repo", "jump", "follow", "down", "auth"}


def rex(*args, **kw):
    return screens.rex(*args, **kw)


def use_server(name):
    """Send every rex call, including screens.py's, to a rig Rex server."""
    def routed(*args, server=None, check=True, timeout=30):
        argv, env = ssh_rig.rex_cli(*args, name=name)
        out = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, env=env)
        if check and out.returncode:
            raise SystemExit("%s: %s" % (" ".join(argv[:5]), out.stderr.strip() or out.stdout.strip()))
        return out.stdout
    screens.rex = routed


def call(session, block, method):
    out = rex("block", "call", "-s", session, "-b", block, method, check=False)
    try:
        return json.loads(out or "{}")
    except ValueError:
        return {}


def type_line(session, block, text, wait=1.5):
    rex("send", "-s", session, "-b", block, text)
    time.sleep(0.2)
    rex("send-key", "-s", session, "-b", block, "enter")
    time.sleep(wait)


def wait_ssh(session, block, inside=True, seconds=12):
    for _ in range(int(seconds / 0.25)):
        name = ((call(session, block, "process").get("foreground") or {}).get("name"))
        if (name == "ssh") == inside:
            return True
        time.sleep(0.25)
    return False


def enter_rig(session, shell, config, cwd, alias="rigbox"):
    remote = "cd %s && exec \"$SHELL\" -l" % cwd
    type_line(session, shell, "ssh -F %s -t %s '%s'" % (config, alias, remote), 0.5)
    if not wait_ssh(session, shell):
        raise SystemExit("ssh rigbox did not start")
    time.sleep(1.5)


def rig_pids():
    pid = ssh_rig.pid()
    if not pid:
        return []
    out = subprocess.run(["ps", "-eo", "pid=,ppid="], capture_output=True, text=True).stdout
    children, found = {}, [pid]
    for line in out.splitlines():
        p, pp = (int(v) for v in line.split())
        children.setdefault(pp, []).append(p)
    i = 0
    while i < len(found):
        found.extend(children.get(found[i], []))
        i += 1
    return found


def exit_private_masters(config):
    """Close the toolkit's private masters (not the pane's own session)."""
    uid = os.getuid()
    base = os.environ.get("XDG_RUNTIME_DIR") or os.environ.get("TMPDIR") or "/tmp"
    private = "%s/rex-ssh-%d/%%C" % (base.rstrip("/"), uid)
    for alias in ("rigbox", "rigplain", "rigauthbox"):
        subprocess.run(["ssh", "-F", config, "-o", "ControlPath=" + private, "-O", "exit", alias],
                       capture_output=True, timeout=10)


def capture(session, block, sizes, out, name, chromium, settle):
    texts = {}
    for size in sizes:
        cols, rows = (int(v) for v in size.lower().split("x"))
        rex("block", "call", "-s", session, "-b", block, "resize", json.dumps({"columns": cols, "rows": rows}))
        time.sleep(settle)
        png = os.path.join(out, "%s-%s.png" % (name, size))
        screens.render(screens.capture_html(session, block, None), cols, rows, png, chromium)
        text = rex("capture", "-s", session, "-b", block, "--trim", check=False)
        with open(os.path.join(out, "%s-%s.txt" % (name, size)), "w") as f:
            f.write(text)
        texts[size] = text
    return texts


def open_plugin(session, shell, plugin, wait):
    before = screens.blocks(session, None)
    rex("do", "-s", session, "-b", shell, screens.ACTIONS.get(plugin, plugin), timeout=60)
    for _ in range(40):
        new = screens.blocks(session, None) - before
        if new:
            time.sleep(wait)
            return sorted(new)[0]
        time.sleep(0.25)
    return None


def flags(case, texts):
    found = []
    joined = "\n".join(texts.values())
    remote = case in REMOTE
    if remote and not any(n in joined for n in ("rigbox", "rigjump", "rigplain", "rigauthbox")):
        found.append("no rig badge or label")
    header = "\n".join("\n".join(t.split("\n")[:4]) for t in texts.values())
    # Tasks names both ends, "Local > SSH → rigbox". Only a Local that leads nowhere is wrong.
    if case in ("ssh", "repo", "jump", "follow") and any(
            "Local" in line and "SSH → " not in line.split("Local", 1)[1] for line in header.split("\n")):
        found.append("header says Local while the pane is remote")
    if case in ("local", "back") and "rigbox" in header:
        found.append("header still names rigbox")
    if case == "down" and not any(w in joined.lower() for w in ("time", "unreachable", "refused", "answer")):
        found.append("no timeout/unreachable message")
    # Match the message, not host names such as rigauthbox.
    if case == "auth" and not any(w in joined.lower() for w in ("sign in", "permission denied", "authentication")):
        found.append("no auth message")
    return found


def run_case(plugin, case, a, config, chromium):
    created = json.loads(rex("new", "matrix-%s-%s" % (plugin, case), "-c", REPO, "--env", "START_MENU_DONE=1", "--json"))
    session = created["session_id"]
    shell = created["initial_windows"][0]["block_ids"][0]
    name = "%s-%s" % (plugin, case)
    note, stopped = "", []
    try:
        time.sleep(0.8)
        if case in ("ssh", "down"):
            enter_rig(session, shell, config, "/tmp")
        elif case == "auth":
            # rigauthbox has its own sshd and key file and no ControlMaster, so
            # plugin reads must authenticate again and other rig users are unaffected.
            ssh_rig.auth_start()
            enter_rig(session, shell, config, "/tmp", "rigauthbox")
        elif case == "repo":
            enter_rig(session, shell, config, REPO)
        elif case == "jump":
            enter_rig(session, shell, config, "/tmp", "rigjump")
        target = open_plugin(session, shell, plugin, a.wait)
        if not target:
            return name, {}, ["plugin opened no pane"], ""
        if case in ("follow", "back"):
            # The plugin pane has focus; type in the source shell.
            enter_rig(session, shell, config, "/tmp")
            started = time.time()
            time.sleep(2.0)
            note = "captured %.1f s after ssh started" % (time.time() - started)
            if case == "back":
                type_line(session, shell, "exit", 0.5)
                wait_ssh(session, shell, inside=False)
                time.sleep(2.0)
                note += "; exited ssh"
        elif case == "down":
            stopped = rig_pids()
            # Pausing sshd freezes every connection, like a network loss: the
            # pane stays in ssh and reads must time out instead of hanging.
            for pid in stopped:
                os.kill(pid, signal.SIGSTOP)
            started = time.time()
            rex("send-key", "-s", session, "-b", target, "ctrl+r")
            time.sleep(22)  # remote listings time out after 20 s
            note = "sshd paused; Ctrl+R sent; input check %s" % (
                "ok" if rex("send-key", "-s", session, "-b", target, "down", check=False) is not None else "failed")
        elif case == "auth":
            exit_private_masters(config)
            keys = os.path.join(ssh_rig.DIR, "authorized_keys_authbox")
            os.rename(keys, keys + ".off")
            stopped = ["keys"]
            rex("send-key", "-s", session, "-b", target, "ctrl+r")
            time.sleep(4)
            note = "key removed, masters closed, Ctrl+R sent"
        texts = capture(session, target, a.sizes.split(","), a.out, name, chromium, a.settle)
        return name, texts, flags(case, texts), note
    finally:
        for pid in stopped:
            if pid == "keys":
                keys = os.path.join(ssh_rig.DIR, "authorized_keys_authbox")
                if os.path.exists(keys + ".off"):
                    os.rename(keys + ".off", keys)
            else:
                try:
                    os.kill(pid, signal.SIGCONT)
                except OSError:
                    pass
        rex("kill", session, check=False)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--plugins", default=",".join(PLUGINS))
    p.add_argument("--cases", default=",".join(CASES))
    p.add_argument("--sizes", default="46x40,90x28,180x48,160x14")
    p.add_argument("--wait", type=float, default=3.0)
    p.add_argument("--settle", type=float, default=1.5)
    p.add_argument("--out", default=os.path.join(REPO, ".tmp", "screens", "transparency"))
    p.add_argument("--server", default=None, metavar="NAME", help="run on rig Rex server NAME (rigrex)")
    a = p.parse_args()
    chromium = shutil.which("chromium") or shutil.which("chromium-browser") or shutil.which("google-chrome")
    if not chromium:
        raise SystemExit("Install Chromium to render screenshots")
    os.makedirs(a.out, exist_ok=True)
    config = ssh_rig.acquire()
    if a.server:
        ssh_rig.rex_start(a.server)
        use_server(a.server)
        a.out = os.path.join(a.out, a.server)
        os.makedirs(a.out, exist_ok=True)
    rows = []
    try:
        for plugin in a.plugins.split(","):
            for case in a.cases.split(","):
                started = time.time()
                try:
                    name, texts, found, note = run_case(plugin, case, a, config, chromium)
                except SystemExit as e:
                    name, texts, found, note = "%s-%s" % (plugin, case), {}, [str(e)], ""
                head = ""
                if texts:
                    first = texts.get("90x28") or next(iter(texts.values()))
                    head = " / ".join(l.strip() for l in first.split("\n")[:3] if l.strip())[:160]
                rows.append((name, "FLAG: " + "; ".join(found) if found else "ok", note, head, time.time() - started))
                print("%-22s %s" % (name, rows[-1][1]), flush=True)
    finally:
        ssh_rig.release()
    with open(os.path.join(a.out, "summary.md"), "w") as f:
        where = "Rex server: %s (rig sandbox). " % a.server if a.server else ""
        f.write("# Machine-transparency matrix\n\n%sSizes: %s. Rig: ssh -F <rig>/ssh_config rigbox.\n\n" % (where, a.sizes))
        f.write("| Capture | Result | Notes | Header at 90x28 |\n| --- | --- | --- | --- |\n")
        for name, result, note, head, secs in rows:
            f.write("| %s | %s | %s (%.0f s) | %s |\n" % (name, result, note, secs, head.replace("|", "\\|")))
    print(os.path.join(a.out, "summary.md"))


if __name__ == "__main__":
    main()
