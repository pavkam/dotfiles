#!/usr/bin/env python3
"""Agent messages across two sandboxed Rex servers (rigrex and rigmac).

Runs on a private rig instance (its own ports and folders), so it never
disturbs other users of the shared rig or the user's Rex server. Cases: a
label on the same host, a block on another host, a shell pane (refused), a
draft (held), a working agent (queued), and an offline host (held, then
delivered by a flush once the host returns).
"""
import json, os, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.realpath(__file__))
REPO = os.path.realpath(os.path.join(HERE, "..", "..", ".."))
os.environ.setdefault("REX_SSH_RIG", os.path.join(REPO, ".tmp", "sshrig-messages"))
os.environ.setdefault("REX_SSH_RIG_PORT", "2450")
sys.path.insert(0, HERE)
import ssh_rig  # noqa: E402

FAKE = os.path.join(HERE, "fake_agent.py")


def rex(name, *args):
    result = ssh_rig.rex(*args, name=name, timeout=60)
    if result.returncode:
        raise SystemExit(f"rex -S {name} {' '.join(args)}: {result.stderr.strip() or result.stdout.strip()}")
    return result.stdout


def message(name, **args):
    return json.loads(rex(name, "do", "--json", "agent_message", *[f"{k}={v}" for k, v in args.items()]))


def pane(name, label, log, *extra):
    created = json.loads(rex(name, "new", label, "--json", "--", sys.executable, FAKE, log, *extra))
    session, block = created["session_id"], created["initial_windows"][0]["block_ids"][0]
    rex(name, "api", "call", "session.set_block_label",
        json.dumps({"session_id": session, "block_id": block, "label": label}))
    return block


def expect(receipt, status, context):
    if receipt.get("status") != status:
        raise SystemExit(f"{context}: expected {status}, got {json.dumps(receipt)}")
    print(f"ok  {context}: {status}")


def main():
    log = tempfile.NamedTemporaryFile(prefix="agent-messages-", suffix=".log", delete=False).name
    owns_rig = not ssh_rig.pid()  # a parent run (crosshost_qa.py) may share it
    ssh_rig.rex_start("rigrex")
    ssh_rig.rex_start("rigmac")
    remote = ssh_rig.sandbox("rigrex")["alias"]
    try:
        agent = pane("rigrex", "agent-x", log)
        shell = json.loads(rex("rigrex", "new", "plain", "--json"))["initial_windows"][0]["block_ids"][0]
        draft = pane("rigrex", "drafting", log, "--draft", "half-typed thought")
        busy = pane("rigrex", "busy", log, "--working")
        later = pane("rigrex", "later", log)
        time.sleep(1.5)
        expect(message("rigrex", to="agent-x", message="hello by label", **{"from": "tester"}), "delivered", "label, same host")
        expect(message("rigmac", to=f"{agent}@{remote}", message="hello across hosts", **{"from": "mac"}),
               "delivered", "block on another host")
        expect(message("rigrex", to=shell, message="refused"), "failed", "shell pane")
        expect(message("rigrex", to=draft, message="waits for the draft"), "held", "draft in progress")
        expect(message("rigrex", to=busy, message="queued while working"), "queued", "agent working")
        os.kill(ssh_rig.rex_pid("rigrex"), 15)
        time.sleep(0.5)
        expect(message("rigmac", to=f"{later}@{remote}", message="held until rigrex returns"), "held", "offline host")
        ssh_rig.rex_start("rigrex")
        flushed = message("rigmac", flush="true")
        if not flushed.get("delivered") or flushed.get("pending") != 0:
            raise SystemExit(f"flush: {json.dumps(flushed)}")
        print("ok  held message delivered after the host returned")
        time.sleep(1)
        with open(log) as f:
            text = f.read()
        for line in ("hello by label", "hello across hosts", "queued while working", "held until rigrex returns"):
            if line not in text:
                raise SystemExit(f"agent log is missing {line!r}:\n{text}")
        if "waits for the draft" in text or "refused" in text:
            raise SystemExit(f"a held or refused message was typed:\n{text}")
        print("Passed agent message e2e")
    finally:
        if owns_rig:
            ssh_rig.stop(quiet=True)
        os.unlink(log)


if __name__ == "__main__":
    main()
