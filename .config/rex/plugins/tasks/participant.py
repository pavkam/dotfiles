"""Small setup helper shared with each participating Rex account over its existing SSH connection."""
import fcntl
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
from contextlib import closing

import coordination
import repository as repos
from store import Tracker, clean, connect
from task_values import fail
from transport import BLOCK, alias


def rex_json(*args):
    result = subprocess.run(["rex", *args, "--json"], text=True, capture_output=True, timeout=8)
    if result.returncode:
        fail(result.stderr.strip() or "Could not reach this account's Rex server")
    return json.loads(result.stdout)


def config_path():
    return Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "rex/task-boards.json"


def settings(origin=None):
    try:
        config = json.loads(config_path().read_text())
    except FileNotFoundError:
        return {"origin": alias(origin or socket.gethostname().split(".")[0].lower()), "boards": {}}
    if not isinstance(config, dict) or not isinstance(config.get("boards"), dict):
        fail("Invalid rex/task-boards.json")
    alias(config.get("origin"))
    path = config.get("ssh_config")
    if path is not None and (not isinstance(path, str) or not Path(path).expanduser().is_absolute()):
        fail("Expected an absolute ssh_config path")
    return config


def ssh(dest, command, data=None, config=None, timeout=15):
    path = (config or {}).get("ssh_config")
    args = ["ssh", *(["-F", str(Path(path).expanduser())] if path else []),
            "-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
            "-o", "ConnectTimeout=5", "--", alias(dest), command]
    try:
        result = subprocess.run(args, input=json.dumps(data), capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        fail(f"{dest} did not answer within {timeout}s. Retry with the same project title")
    if result.returncode:
        fail(f"{dest}: {result.stderr.strip() or 'SSH request failed'}")
    try:
        return json.loads(result.stdout)
    except ValueError:
        fail(f"Expected a Tasks response from {dest}. Check the noninteractive SSH environment")


def connect_board(board, dest, instance, save, origin=None, repository=None, fallback_board=None):
    """Test the worker's actual route. Never repoint a board or replace private settings."""
    config = settings(origin)
    target = config["boards"].get(board, config["boards"].get(fallback_board, dest))
    if not save:
        identity = ssh(target, 'PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin" rex whoami --json',
                       config=config)
        if identity.get("instance_id") != instance:
            fail(f"{board} reaches a different Rex server")
        return {"target": target, "origin": config["origin"]}
    path = config_path()
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with path.with_suffix(".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        config = settings(origin)
        if config["origin"] != origin:
            fail("Worker identity changed during setup")
        if board in config["boards"]:
            if config["boards"][board] != dest:
                fail(f"Board {board} changed during setup")
        bindings = config.setdefault("repositories", {})
        if board in bindings and bindings[board] != repository:
            fail(f"Board {board} already targets another repository")
        if config["boards"].get(board) != dest or bindings.get(board) != repository:
            if path.is_symlink():
                fail("Cannot automatically edit a symlinked task-boards.json")
            config["boards"][board] = dest
            bindings[board] = repository
            with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as tmp:
                try:
                    json.dump(config, tmp, indent=2)
                    tmp.write("\n")
                    tmp.flush()
                    os.replace(tmp.name, path)
                finally:
                    Path(tmp.name).unlink(missing_ok=True)
    return {"origin": config["origin"]}


def find_project(db, title):
    return [r[0] for r in db.execute(
        "SELECT id FROM items WHERE kind='project' AND deleted=0 AND title=? LIMIT 2", (title,))]


def inspect_host(title, repository):
    if not any(action["name"] == "task_tracker" for action in rex_json("actions")["actions"]):
        fail("Install Rex Tasks and reload Rex config on this host")
    result = {"instance": rex_json("whoami")["instance_id"], "projects": [], "repository": None}
    try:
        path = repos.database(repository)
    except ValueError:
        return result
    result["repository"] = str(path.parent.parent)
    if path.exists():
        with closing(connect(path)) as db:
            result["projects"] = find_project(db, title)
    return result


def start_project(title, description, hosts, block, origin, agent, repository, pane_name=""):
    if not BLOCK.fullmatch(block):
        fail("Expected the coordinator's full Rex block ID")
    with closing(connect(repos.database(repository))) as db, db:
        db.execute("BEGIN IMMEDIATE")
        tracker = Tracker(db, f"{block}@{alias(origin)}", clean(agent, "agent"))
        # The setup helper also runs against older installed stores on remote hosts.
        tracker.pane_name = clean(pane_name, "pane_name")
        existing = find_project(db, title)
        if len(existing) > 1:
            fail("Several projects have this title. Choose a unique title")
        if existing:
            project = existing[0]
            lanes = {r["title"]: r["id"] for r in db.execute(
                "SELECT id,title FROM items WHERE parent=? AND kind='lane' AND deleted=0", (project,))}
            if not set(hosts).issubset(lanes):
                fail(f"Project #{project} already exists with different lanes. Choose a unique title")
            coordination.set_watch(tracker, project, True)
        else:
            project = tracker.create(dict(kind="project", title=title, description=description, icon="⇄"))["id"]
            coordination.assign_coordinator(tracker, {"id": project}, True)
            lanes = {name: tracker.create(dict(kind="lane", parent=project, title=name))["id"]
                     for name in hosts}
        return {"id": project, "created": not existing, "lanes": lanes,
                "coordinator": coordination.coordinator(tracker, project)}


if __name__ == "__main__":
    try:
        data = json.load(sys.stdin)
        operation = {"inspect": inspect_host, "route": connect_board, "start": start_project}[data.pop("op")]
        print(json.dumps(operation(**data)))
    except Exception as exc:
        sys.exit(str(exc))
