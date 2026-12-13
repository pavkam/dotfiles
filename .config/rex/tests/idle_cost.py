#!/usr/bin/env python3
"""Idle-cost budget for the Rex plugins (#335).

Opens each plugin through its real Rex action in a private session, locally
and from a source pane running ssh to the test rig, then samples the viewer
process: CPU% (its own time plus finished children such as ssh, ss or git)
and RSS, first while idle and then with typical input (arrow keys every
second). Prints a Markdown table and exits 1 when a budget is exceeded.

  idle_cost.py --plugins files,activity,tasks,browser --modes local,rigbox --seconds 60

Budgets: idle <= 1% CPU, live <= 3% (activity <= 5%), RSS <= 80 MB.
"""
import argparse, json, os, sys, time

HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, HERE)
import screens  # rex(), blocks(), enter_ssh(), ACTIONS

TICK = os.sysconf("SC_CLK_TCK")
PAGE = os.sysconf("SC_PAGE_SIZE")
LIVE_BUDGET = {"activity": 5.0}


def cpu_seconds(pid):
    """utime + stime of the process and its waited-for children, in seconds."""
    with open(f"/proc/{pid}/stat") as f:
        fields = f.read().rsplit(")", 1)[1].split()
    utime, stime, cutime, cstime = (int(fields[i]) for i in (11, 12, 13, 14))
    return (utime + stime + cutime + cstime) / TICK


def tree(pid):
    """pid and its live descendants (children that still run, such as a ControlMaster)."""
    out, todo = [], [pid]
    while todo:
        p = todo.pop()
        out.append(p)
        try:
            with open(f"/proc/{p}/task/{p}/children") as f:
                todo.extend(int(c) for c in f.read().split())
        except OSError:
            pass
    return out


def rss_mb(pid):
    """Resident memory of the viewer and its live descendants."""
    total = 0
    for p in tree(pid):
        try:
            with open(f"/proc/{p}/statm") as f:
                total += int(f.read().split()[1]) * PAGE
        except OSError:
            pass
    return total / 1048576


def viewer_pid(session, block):
    info = json.loads(screens.rex("block", "call", "-s", session, "-b", block, "process", check=False) or "{}")
    return (info.get("foreground") or {}).get("pid")


def measure(pid, seconds, poke=None):
    """Average CPU% over seconds and the peak RSS of the viewer tree."""
    pids = tree(pid)
    start = {p: cpu_seconds(p) for p in pids if os.path.exists(f"/proc/{p}")}
    began, peak = time.time(), 0.0
    while time.time() - began < seconds:
        time.sleep(1)
        if poke:
            poke()
        try:
            peak = max(peak, rss_mb(pid))
        except OSError:
            return None, peak
    used = 0.0
    for p in set(pids) | set(tree(pid)):
        try:
            used += cpu_seconds(p) - start.get(p, 0.0)
        except OSError:
            pass
    return 100.0 * used / (time.time() - began), peak


def run(plugin, mode, seconds, config):
    created = json.loads(screens.rex("new", f"idle-{plugin}-{mode}", "-c", screens.REPO if hasattr(screens, "REPO") else os.getcwd(),
                                     "--env", "START_MENU_DONE=1", "--json"))
    session = created["session_id"]
    shell = created["initial_windows"][0]["block_ids"][0]
    try:
        time.sleep(0.8)
        if mode == "rigbox":
            screens.enter_ssh(session, shell, "rigbox", "/tmp", config, None)
        before = screens.blocks(session, None)
        screens.rex("do", "-s", session, "-b", shell, screens.ACTIONS.get(plugin, plugin), timeout=60)
        target = None
        for _ in range(40):
            new = screens.blocks(session, None) - before
            if new:
                target = sorted(new)[0]
                break
            time.sleep(0.25)
        if not target:
            return {"error": "no pane"}
        screens.rex("block", "call", "-s", session, "-b", target, "resize", json.dumps({"columns": 120, "rows": 36}))
        time.sleep(5)  # first read, skeletons and initial animations settle
        pid = viewer_pid(session, target)
        if not pid:
            return {"error": "no viewer process"}
        idle_cpu, idle_rss = measure(pid, seconds)
        keys = iter(["down", "down", "up", "down", "up", "up"] * 1000)
        def poke():
            screens.rex("send-key", "-s", session, "-b", target, next(keys), check=False)
        live_cpu, live_rss = measure(pid, seconds, poke)
        return {"idle": idle_cpu, "live": live_cpu, "rss": max(idle_rss or 0, live_rss or 0)}
    finally:
        screens.rex("kill", session, check=False)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--plugins", default="files,activity,tasks,browser")
    p.add_argument("--modes", default="local,rigbox")
    p.add_argument("--seconds", type=int, default=60)
    a = p.parse_args()
    config, rig = None, None
    if "rigbox" in a.modes:
        import ssh_rig
        rig = ssh_rig
        config = rig.acquire()
    rows, failed = [], False
    try:
        for plugin in a.plugins.split(","):
            for mode in a.modes.split(","):
                r = run(plugin, mode, a.seconds, config)
                rows.append((plugin, mode, r))
                print(f"{plugin:9} {mode:7} {r}", file=sys.stderr, flush=True)
    finally:
        if rig:
            rig.release()
    print("| Plugin | Mode | Idle CPU % | Live CPU % | Peak RSS MB | Within budget |")
    print("| --- | --- | ---: | ---: | ---: | --- |")
    for plugin, mode, r in rows:
        if "error" in r:
            print(f"| {plugin} | {mode} | – | – | – | {r['error']} |")
            failed = True
            continue
        live_budget = LIVE_BUDGET.get(plugin, 3.0)
        ok = (r["idle"] or 0) <= 1.0 and (r["live"] or 0) <= live_budget and r["rss"] <= 80
        failed = failed or not ok
        print(f"| {plugin} | {mode} | {r['idle']:.2f} | {r['live']:.2f} | {r['rss']:.0f} | {'yes' if ok else 'NO'} |")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
