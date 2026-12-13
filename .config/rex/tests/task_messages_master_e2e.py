#!/usr/bin/env python3
"""agent_message through the Tasks master (#370), on a private rig instance.

rigrex is the master, rigmac the sender and rigtarget the target host. Only
the master's Rex host list knows how to reach rigtarget, so rigmac cannot
deliver directly:
  1. the master can reach rigtarget: rigmac's message is delivered through it;
  2. nobody can push to rigtarget: the master holds the message and rigtarget
     pulls it on its next flush (agents' tracker calls do the same).
"""
import json, os, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.realpath(__file__))
os.environ.setdefault("REX_SSH_RIG", os.path.join(HERE, "..", "..", "..", ".tmp", "sshrig-relay"))
os.environ.setdefault("REX_SSH_RIG_PORT", "2510")
os.environ["REX_SSH_RIG_ORIGIN"] = "plain"  # rigtarget is a name only the master can resolve
sys.path.insert(0, HERE)
import ssh_rig  # noqa: E402

FAKE = os.path.join(HERE, "fake_agent.py")


def alias(name):
    return ssh_rig.sandbox(name)["alias"]


def rex(name, *args):
    result = ssh_rig.rex(*args, name=name, timeout=90)
    if result.returncode:
        raise SystemExit(f"rex -S {name} {' '.join(args)}: {result.stderr.strip() or result.stdout.strip()}")
    return result.stdout


def inside(name, command):
    """Run a shell command in a sandbox's own environment (its Rex host list)."""
    run = subprocess.run(["ssh", "-F", ssh_rig.CONFIG, alias(name), command], capture_output=True, text=True, timeout=60)
    if run.returncode:
        raise SystemExit(f"{name}: {command}: {run.stderr.strip()}")
    return run.stdout


def message(name, **args):
    return json.loads(rex(name, "do", "--json", "agent_message", *[f"{k}={v}" for k, v in args.items()]))


def expect(condition, context, detail=""):
    if not condition:
        raise SystemExit(f"FAIL {context} {detail}")
    print(f"ok  {context}")


def main():
    owns_rig = not ssh_rig.pid()
    log = tempfile.NamedTemporaryFile(prefix="agent-relay-", suffix=".log", delete=False).name
    try:
        for name in ("rigrex", "rigmac", "rigtarget"):
            ssh_rig.rex_start(name)
        rex("rigrex", "do", "--json", "task_master")
        for name in ("rigmac", "rigtarget"):
            path = os.path.join(ssh_rig.sandbox(name)["home"], ".config/rex/task-boards.json")
            with open(path, "w") as f:
                json.dump({"origin": name, "boards": {}, "master": alias("rigrex")}, f)
        created = json.loads(rex("rigtarget", "new", "agent", "--json", "--", sys.executable, FAKE, log))
        block = created["initial_windows"][0]["block_ids"][0]
        time.sleep(1.5)

        # 1. The master can reach rigtarget; rigmac cannot.
        inside("rigrex", f"rex hosts list --json | grep -q '\"rigtarget\"' || rex hosts add rigtarget ssh://{alias('rigtarget')}")
        receipt = message("rigmac", to=f"{block}@rigtarget", message="relayed by the master", **{"from": "mac"})
        expect(receipt.get("status") == "delivered", "delivered through the master", json.dumps(receipt))

        # 2. Nobody can push to rigtarget: held on the master, pulled by rigtarget.
        inside("rigrex", "rex hosts remove rigtarget >/dev/null")
        receipt = message("rigmac", to=f"{block}@rigtarget", message="pulled from the master", **{"from": "mac"})
        expect(receipt.get("status") == "held" and receipt.get("held_on"), "held on the master", json.dumps(receipt))
        pulled = message("rigtarget", flush="true")
        expect(any(r.get("status") == "delivered" for r in pulled.get("delivered", [])), "pulled and delivered on rigtarget",
               json.dumps(pulled))
        left = message("rigrex", pull="rigtarget")
        expect(left.get("items") in ([], {}, None), "nothing left on the master", json.dumps(left))

        time.sleep(1)
        with open(log) as f:
            text = f.read()
        for line in ("relayed by the master", "pulled from the master"):
            expect(line in text, f"agent received '{line}'", text)
        print("Passed agent message relay e2e")
    finally:
        if owns_rig:
            ssh_rig.stop(quiet=True)
        os.unlink(log)


if __name__ == "__main__":
    main()
