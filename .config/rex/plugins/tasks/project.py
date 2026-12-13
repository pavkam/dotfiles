"""Set up an agent project from a comma-separated list of saved Rex hosts."""
import hashlib
import json
from pathlib import Path
import re
import shlex
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

import participant
import repository
from store import clean
from task_values import fail
from transport import alias


def resolve_hosts(value, inventory):
    hosts = {}
    for name in value.split(","):
        label = name.strip()
        if label.lower() == "local":
            continue
        matches = [entry for entry in inventory
                   if entry["label"].casefold() == label.casefold()]
        if not label or len(matches) != 1:
            fail(f"Expected one saved Rex host named {label!r}. Check rex hosts list")
        host = matches[0]
        clean(host["label"], "title")
        targets = [v[6:] for v in host["endpoints"] if v.startswith("ssh://")]
        if not targets:
            fail(f"{label} needs an SSH endpoint in Rex")
        hosts[host["label"]] = alias(targets[0])
    if not hosts:
        fail("Specify at least one remote Rex host")
    if "Coordinator" in hosts or len(set(hosts.values())) != len(hosts):
        fail("Choose distinct worker hosts and reserve Coordinator for this machine")
    return hosts


# Only the fixed helper travels as code. Titles, host names and other user data
# go over stdin. Workers need the installed Tasks store, not a new setup action.
def remote(endpoint, op, **data):
    helper = Path(participant.__file__).read_text()
    command = ('export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"; '
               'cd "${XDG_CONFIG_HOME:-$HOME/.config}/rex/plugins/tasks" || exit 1; '
               'exec python3 -c ' + shlex.quote(helper))
    return participant.ssh(endpoint, command, dict(op=op, **data), timeout=25)


def parallel(names, fn):
    with ThreadPoolExecutor(max_workers=8) as pool:
        jobs = {name: pool.submit(fn, name) for name in names}
        result = {}
        for name, job in jobs.items():
            try:
                result[name] = job.result()
            except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
                fail(f"{name}: {exc}")
        return result


def setup(block, args):
    if not participant.BLOCK.fullmatch(block):
        fail("Start the project from a Rex pane")
    title = clean(args["title"], "title")
    hosts = resolve_hosts(args["hosts"], args["inventory"])
    checkout = args.get("repository") or repository.portable(args.get("directory"))
    info = parallel(hosts, lambda name: remote(hosts[name], "inspect", title=title, repository=checkout))
    instances = {v["instance"] for v in info.values()}
    if len(instances) != len(hosts) or args["instance"] in instances:
        fail("Each participant must be a different Rex server. The calling server is included automatically")
    existing = [name for name in hosts if info[name]["projects"]]
    if len(existing) > 1:
        fail("This title already exists on multiple hosts. Choose a unique title")

    def route(name, save=False):
        data = dict(board=board, dest=routes[name]["target"] if save else hosts[hub],
                    origin=routes[name]["origin"] if save else hosts.get(name),
                    instance=info[hub]["instance"], save=save, repository=info[hub]["repository"], fallback_board=host_board)
        if name == "Coordinator":
            return participant.connect_board(**data)
        return remote(hosts[name], "route", **data)

    errors = []
    # Use the same order even when two coordinators list the hosts differently.
    candidates = [name for name in hosts if info[name]["repository"]]
    if not candidates:
        fail(f"No participant has a Git checkout at {checkout}. Specify repository on the authority")
    for hub in existing or sorted(candidates, key=str.casefold):
        board = re.sub(r"[^a-z0-9_.-]+", "-", hub.lower()).strip("-.")
        if not board or board == "local" or len(board) > 128:
            fail(f"Choose a short Rex label for {hub}")
        host_board = board
        digest = hashlib.sha256(info[hub]["repository"].encode()).hexdigest()[:12]
        board = f"{board[:115]}-{digest}"
        workers = ["Coordinator"] + [name for name in hosts if name != hub]
        try:
            routes = parallel(workers, route)
            if len({v["origin"] for v in routes.values()}) != len(routes):
                fail("Worker origin names must be distinct")
            break
        except (ValueError, OSError, subprocess.TimeoutExpired) as exc:
            errors.append(f"{hub}: {exc}")
    else:
        fail("No shared board reachable by all participants. " + " / ".join(errors))

    parallel(workers, lambda name: route(name, save=True))
    names = ["Coordinator", *hosts]
    result = remote(hosts[hub], "start", title=title, description=args.get("description", ""),
                    repository=info[hub]["repository"], hosts=names, block=block, origin=routes["Coordinator"]["origin"],
                    agent=args.get("agent", "Coordinator"), pane_name=args.get("pane_name", ""))
    result.update(board=board, authority=hub, title=title)
    result["participants"] = []
    for name in names:
        target = "local" if name == hub else board
        lane = result["lanes"][name]
        row = dict(host="local" if name == "Coordinator" else name, board=target,
                   project=result["id"], lane=lane)
        if name == hub:
            row["repository"] = info[hub]["repository"]
        if name != "Coordinator":
            location = " Start in checkout " + row["repository"] + "." if name == hub else ""
            row["handoff"] = (
                f"Use Rex Tasks from your own pane on {name}. Include board={target} on every task_tracker call.{location} "
                f"Run op=watch id={result['id']} since=0, then op=claim project={result['id']} lane={lane}. "
                "Work only on the returned task. Post results or blockers there and update its status. "
                "If nothing is ready, check prerequisites and the inbox.")
        result["participants"].append(row)
    return result


if __name__ == "__main__":
    try:
        print(json.dumps(setup(sys.argv[1], json.load(sys.stdin))))
    except (ValueError, OSError, KeyError, subprocess.TimeoutExpired) as exc:
        sys.exit(str(exc))
