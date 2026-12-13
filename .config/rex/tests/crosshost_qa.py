#!/usr/bin/env python3
"""Cross-host acceptance runner: one master host, a Mac-style client, agents on two hosts.

Writes .tmp/reports/cross-host.md (pass/fail/pending per case) and screenshots
under .tmp/screens/crosshost. Uses the SSH rig's sandboxed Rex servers:
rigrex (the master and the "remote host" of a Mac client) and rigmac (a second
host whose agents route to the master).

  crosshost_qa.py                # every section
  crosshost_qa.py --only board,fail

Sections
  client   plugins opened on a pane whose block lives on rigrex (transparency.py --server rigrex)
  board    two hosts share one board through the master: claim/conflict, comment,
           watch and inbox, viewer update latency (target 2 s), read-only master
  message  agent_message by label and block across hosts, draft hold, offline hold (task_messages_e2e.py)
  fail     master down, authentication refused, master renamed
"""
import argparse, json, os, shutil, subprocess, sys, tempfile, time, uuid

HERE = os.path.dirname(os.path.realpath(__file__))
# A private rig instance, so this never stops sandboxes other rig users rely on.
os.environ.setdefault("REX_SSH_RIG", os.path.join(os.path.dirname(os.path.realpath(__file__)), "..", "..", "..", ".tmp", "sshrig-crosshost"))
os.environ.setdefault("REX_SSH_RIG_PORT", "2490")
os.environ.setdefault("REX_SSH_RIG_ORIGIN", "plain")  # block owners read …@rigmac; ssh aliases carry the port
sys.path.insert(0, HERE)
import ssh_rig  # noqa: E402
import screens  # noqa: E402

REPO = ssh_rig.REPO
REPORT = os.path.join(REPO, ".tmp", "reports", "cross-host.md")
SHOTS = os.path.join(REPO, ".tmp", "screens", "crosshost")
ORIGIN = "git@github.com:Example/CrossHost.git"
STORE = 'cd "$HOME/src/crosshost" && exec lua "$XDG_CONFIG_HOME/rex/plugins/tasks/store.lua"'
GIT = ["git", "-c", "user.name=QA", "-c", "user.email=qa@example.invalid", "-c", "commit.gpgsign=false"]
results = []


def alias(name):
    """The ssh alias of a sandbox on this rig instance; other names pass through."""
    return ssh_rig.sandbox(name)["alias"] if name in ssh_rig.SANDBOXES else name


def record(section, case, status, evidence="", note=""):
    results.append((section, case, status, evidence, note))
    print(f"{status:8} {section}/{case} {note}", flush=True)


def run_suite(section, case, argv, timeout=600):
    started = time.time()
    run = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, cwd=REPO,
                         env=dict(os.environ, PYTHONWARNINGS="ignore"))
    tail = (run.stdout + run.stderr).strip().splitlines()[-1:] or [""]
    record(section, case, "PASS" if run.returncode == 0 else "FAIL", " ".join(argv[1:2]),
           f"{tail[0][:120]} ({time.time() - started:.0f} s)")
    return run


class Hosts:
    """Clones of one repository on rigrex (master) and rigmac (client)."""

    def __init__(self):
        ssh_rig.acquire()
        for name in ("rigrex", "rigmac"):
            ssh_rig.rex_start(name)
        self.config = os.path.join(ssh_rig.sandbox("rigmac")["home"], ".config/rex/task-boards.json")
        with open(self.config) as f:
            self.saved = f.read()
        self.tmp = tempfile.mkdtemp()
        seed = os.path.join(self.tmp, "seed")
        subprocess.run([*GIT, "init", "-q", seed], check=True)
        subprocess.run([*GIT, "-C", seed, "commit", "--allow-empty", "-qm", "root"], check=True)
        self.clones = {}
        for name in ("rigrex", "rigmac"):
            clone = os.path.join(ssh_rig.sandbox(name)["home"], "src/crosshost")
            shutil.rmtree(clone, ignore_errors=True)
            subprocess.run([*GIT, "clone", "-q", seed, clone], check=True)
            subprocess.run(["git", "-C", clone, "remote", "set-url", "origin", ORIGIN], check=True)
            self.clones[name] = clone
        self.master("rigrex")

    def master(self, value):
        data = json.loads(self.saved)
        data["master"] = alias(value)
        with open(self.config, "w") as f:
            json.dump(data, f)

    def store(self, host, request, block, viewer=False):
        command = STORE + f" {block} QA" + (" --viewer" if viewer else "")
        run = subprocess.run(["ssh", "-F", ssh_rig.CONFIG, alias(host), command], input=json.dumps(request),
                             capture_output=True, text=True, timeout=60)
        if run.returncode:
            raise RuntimeError(run.stderr.strip().splitlines()[-1] if run.stderr.strip() else "store failed")
        return json.loads(run.stdout)

    def close(self):
        with open(self.config, "w") as f:
            f.write(self.saved)
        for clone in self.clones.values():
            shutil.rmtree(clone, ignore_errors=True)
        registry = os.path.join(ssh_rig.sandbox("rigrex")["home"], ".local/state/rex/tasks/boards.json")
        if os.path.exists(registry):
            os.remove(registry)
        shutil.rmtree(self.tmp, ignore_errors=True)


def rig_rex(name, *args, check=True, timeout=60):
    run = ssh_rig.rex(*args, name=name, timeout=timeout)
    if check and run.returncode:
        raise RuntimeError(f"rex -S {name} {' '.join(args[:3])}: {(run.stderr or run.stdout).strip()[:200]}")
    return run.stdout


def viewer_latency(hosts, project, chromium):
    """Open Tasks on a rigmac pane in its clone; time a change made on rigrex."""
    created = json.loads(rig_rex("rigmac", "new", "qa-board", "-c", hosts.clones["rigmac"], "--json"))
    session = created["session_id"]
    shell = created["initial_windows"][0]["block_ids"][0]
    try:
        time.sleep(1.0)
        before = {b["block_id"] for b in json.loads(rig_rex("rigmac", "block", "ls", "-s", session, "--json"))["blocks"]}
        rig_rex("rigmac", "do", "-s", session, "-b", shell, "open_tasks")
        viewer = None
        for _ in range(40):
            blocks = json.loads(rig_rex("rigmac", "block", "ls", "-s", session, "--json"))["blocks"]
            new = [b["block_id"] for b in blocks if b["block_id"] not in before and b.get("placement") == "placed"]
            if new:
                viewer = new[0]
                break
            time.sleep(0.25)
        if not viewer:
            raise RuntimeError("open_tasks opened no pane on rigmac")
        rig_rex("rigmac", "block", "call", "-s", session, "-b", viewer, "resize", json.dumps({"columns": 90, "rows": 28}))
        time.sleep(4)
        title = "Latency " + uuid.uuid4().hex[:6]
        lane = hosts.store("rigrex", {"op": "list", "kind": "lane", "project": project}, f"block:{uuid.uuid4()}")["items"][0]["id"]
        started = time.time()
        hosts.store("rigrex", {"op": "create", "kind": "task", "parent": lane, "title": title, "status": "todo"},
                    f"block:{uuid.uuid4()}")
        seen = None
        while time.time() - started < 20:
            text = rig_rex("rigmac", "capture", "-s", session, "-b", viewer, "--trim")
            if title in text:
                seen = time.time() - started
                break
            time.sleep(0.2)
        html = json.loads(rig_rex("rigmac", "block", "call", "-s", session, "-b", viewer, "format",
                                  json.dumps({"format": "html", "extra_palette": True})))["content"]
        os.makedirs(SHOTS, exist_ok=True)
        png = os.path.join(SHOTS, "rigmac-tasks-90x28.png")
        if chromium:
            screens.render(html, 90, 28, png, chromium)
        with open(os.path.join(SHOTS, "rigmac-tasks-90x28.txt"), "w") as f:
            f.write(text)
        return seen, png, text
    finally:
        rig_rex("rigmac", "kill", session, check=False)


def board_section(chromium):
    hosts = Hosts()
    try:
        mac, rex = f"block:{uuid.uuid4()}", f"block:{uuid.uuid4()}"
        project = hosts.store("rigmac", {"op": "create", "kind": "project", "title": "Cross-host QA"}, mac)["id"]
        listed = [p["id"] for p in hosts.store("rigrex", {"op": "list", "kind": "project"}, rex)["items"]]
        record("board", "shared board", "PASS" if project in listed and not os.path.exists(
            os.path.join(hosts.clones["rigmac"], ".tasks")) else "FAIL", "store over rig ssh",
            "rigmac writes to the master; rigmac keeps no local board")
        lane = hosts.store("rigrex", {"op": "create", "kind": "lane", "parent": project, "title": "Work"}, rex)["id"]
        task = hosts.store("rigrex", {"op": "create", "kind": "task", "parent": lane, "title": "Claim me", "status": "todo"}, rex)["id"]
        mine = hosts.store("rigmac", {"op": "claim", "project": project}, mac)["claimed"]
        theirs = hosts.store("rigrex", {"op": "claim", "project": project}, rex)["claimed"]
        owner = hosts.store("rigrex", {"op": "get", "id": task}, rex)["owner_block"]
        record("board", "claim conflict", "PASS" if mine and not theirs and owner == mac + "@rigmac" else "FAIL",
               "", f"rigmac claimed={mine}, rigrex claimed={theirs}, owner={owner}")
        hosts.store("rigmac", {"op": "watch", "id": project}, mac)
        hosts.store("rigrex", {"op": "create", "kind": "comment", "parent": task, "description": "Looks good from rigrex"}, rex)
        inbox = hosts.store("rigmac", {"op": "inbox"}, mac)
        comment = [e for e in inbox.get("items", []) if e.get("kind") == "comment"]
        record("board", "comment + watch + inbox", "PASS" if comment else "FAIL", "",
               f"rigmac inbox has {len(comment)} comment event(s) written on rigrex")
        route = hosts.store("rigmac", {"op": "screen", "tab": "tree"}, mac, viewer=True)["route"]
        record("board", "viewer route", "PASS" if route.get("master") in ("rigrex", alias("rigrex")) else "FAIL", "",
               f"route={route}")
        try:
            seen, png, text = viewer_latency(hosts, project, chromium)
            badge = "Board on rigrex" in text
            status = "PASS" if seen is not None and seen <= 2.0 and badge else ("FAIL" if seen is None else "FLAG")
            record("board", "viewer update latency", status, os.path.relpath(png, REPO),
                   f"change on rigrex visible on rigmac after {seen:.2f} s" if seen is not None else "not visible within 20 s"
                   + ("" if badge else "; badge 'Board on rigrex' missing"))
        except Exception as e:  # noqa: BLE001
            record("board", "viewer update latency", "FAIL", "", str(e)[:200])
        hosts.store("rigrex", {"op": "update", "id": task, "status": "done"}, rex)
    finally:
        hosts.close()


def fail_section():
    hosts = Hosts()
    try:
        mac = f"block:{uuid.uuid4()}"
        hosts.store("rigmac", {"op": "create", "kind": "project", "title": "Synced first"}, mac)
        for case, alias, why in [("master down", "rigdown", "connection refused"),
                                 ("auth refused", "rigauth", "wrong client key"),
                                 ("master renamed", "rigrenamed", "alias no longer resolves")]:
            hosts.master(alias)
            started = time.time()
            try:
                screen = hosts.store("rigmac", {"op": "screen", "tab": "tree"}, mac, viewer=True)
                read_only = screen.get("read_only") and screen["route"].get("read_only")
                try:
                    hosts.store("rigmac", {"op": "create", "kind": "project", "title": "Lost"}, mac)
                    refused = False
                except RuntimeError as e:
                    refused = "nothing was changed" in str(e)
                ok = read_only and refused and not os.path.exists(os.path.join(hosts.clones["rigmac"], ".tasks"))
                record("fail", case, "PASS" if ok else "FAIL", why,
                       f"read-only={bool(read_only)}, write refused={refused}, {time.time() - started:.1f} s")
            except Exception as e:  # noqa: BLE001
                record("fail", case, "FAIL", why, str(e)[:200])
        hosts.master("rigrex")
    finally:
        hosts.close()


def client_section():
    out = os.path.join(SHOTS, "client")
    run_suite("client", "plugins on a rigrex block (transparency --server rigrex)",
              [sys.executable, os.path.join(HERE, "transparency.py"), "--server", "rigrex",
               "--plugins", "files,tree,activity,tasks,browser", "--cases", "local,ssh", "--sizes", "90x28,46x40",
               "--out", out], timeout=1800)
    summary = os.path.join(out, "rigrex", "summary.md")
    if os.path.exists(summary):
        for line in open(summary).read().splitlines():
            if line.startswith("| ") and not line.startswith("| Capture") and not line.startswith("| ---"):
                cells = [c.strip() for c in line.strip("|").split("|")]
                record("client", cells[0], "PENDING #274" if cells[1] != "ok" else "PASS",
                       os.path.relpath(summary, REPO), cells[1][:140])
    record("client", "notes", "PENDING", "", "Notes runs on macOS only; verify on the Mac client")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--only", default="board,message,fail,client")
    a = p.parse_args()
    chromium = shutil.which("chromium") or shutil.which("chromium-browser") or shutil.which("google-chrome")
    sections = a.only.split(",")
    try:
        if "board" in sections:
            run_suite("board", "task_master_e2e", [sys.executable, os.path.join(HERE, "task_master_e2e.py")])
            board_section(chromium)
        if "message" in sections:
            run_suite("message", "task_messages_e2e", [sys.executable, os.path.join(HERE, "task_messages_e2e.py")])
            run_suite("message", "task_messages_master_e2e (relay and pull through the master)",
                      [sys.executable, os.path.join(HERE, "task_messages_master_e2e.py")])
        if "fail" in sections:
            fail_section()
        if "client" in sections:
            client_section()
    finally:
        ssh_rig.rex_stop(quiet=True)
        ssh_rig.release()
        ssh_rig.stop(quiet=True)  # its own private rig instance
    os.makedirs(os.path.dirname(REPORT), exist_ok=True)
    with open(REPORT + ".table", "w") as f:
        f.write("| Section | Case | Result | Evidence | Notes |\n| --- | --- | --- | --- | --- |\n")
        for section, case, status, evidence, note in results:
            f.write(f"| {section} | {case} | {status} | {evidence} | {note.replace('|', '/')} |\n")
    print(REPORT + ".table")


if __name__ == "__main__":
    main()
