"""Rex-side worker operations. Only locally selected executables and fixed arguments reach a terminal."""
import asyncio
import json
import re
import shutil
from pathlib import Path

from . import MeshError, Refused, message_text, name, text
from .machines import HARNESSES, permits, policy
from .rex import at

ROLES = ("lead", "dev", "review", "ux")
# Rex may fall back to the home directory when the requested directory no longer exists.
# All arguments, including the path, are separate argv entries, never shell source.
IN_CHECKOUT = 'test "$PWD" -ef "$1" || exit 72; shift; exec "$@"'
MAX_SESSIONS, MAX_BLOCKS = 32, 96


def request(args):
    """No executable, model, environment or shell options are part of the wire format."""
    op = args.get("op")
    if op not in ("inspect", "spawn"):
        raise MeshError("Unknown worker operation.")
    data = {"op": op, "host": name(args.get("host"), "host")}
    if op == "inspect":
        return data
    workspace = name(args.get("workspace"), "workspace")
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,47}", workspace):
        raise MeshError("Use lowercase words joined by hyphens for the workspace.")
    role, harness, dry = args.get("role", "lead"), args.get("harness"), args.get("dry_run", False)
    if role not in ROLES or harness not in HARNESSES or type(dry) is not bool:
        raise MeshError("Choose a supported role and either claude or codex.")
    cwd = text(args.get("cwd"), "checkout directory", 1024)
    if not cwd.startswith(("/", "~/")):
        raise MeshError("Give an absolute checkout path or one starting with ~/.")
    return {**data, "role": role, "harness": harness, "workspace": workspace, "cwd": cwd,
            "description": text(args.get("description"), "description", 256),
            "brief": message_text(args.get("brief")), "dry_run": dry,
            "id": name(args["id"], "request ID") if args.get("id") is not None else None}


def checkout(path):
    """Use the original checkout name for a worktree or symlink, never just the task label."""
    try:
        folder = Path(path).expanduser().resolve(strict=True)
        if folder.is_dir():
            for parent in (folder, *folder.parents):
                marker = parent / ".git"
                if marker.is_dir():
                    return folder, marker.resolve().parent.name.lstrip(".")
                if marker.is_file():
                    with marker.open("rb") as stream:
                        link = stream.readline(4096).decode().strip()
                    if link.startswith("gitdir: "):
                        git = (parent / link[8:]).resolve(strict=True)
                        if git.parent.name == "worktrees":
                            common = git.parent.parent
                            return folder, (common.parent if common.name == ".git" else common).name.lstrip(".")
                        return folder, parent.name.lstrip(".")
    except (OSError, RuntimeError, ValueError):
        pass
    raise MeshError("Choose an existing checkout on that computer. No worker was started.")


def prepare(task, *, local=False):
    machine = policy(local=local)
    if not machine["spawn"] or task["workspace"] in machine["deny_projects"]:
        raise Refused("Machine policy prevents starting a worker for this workspace.")
    folder, project = checkout(task["cwd"])
    if not permits(machine, project):
        raise Refused("Machine policy prevents starting a worker for this project.")
    program = shutil.which(task["harness"])
    if not program or not Path(program).is_absolute():
        raise MeshError(f"{task['harness']} is not installed on this computer.")
    return folder, project, program


def names(task):
    workspace, role = task["workspace"], task["role"]
    title = workspace.replace("-", " ").title()
    return f"{workspace}-{role}", f"{title} ({'UX' if role == 'ux' else role.title()})"


def blocks(window):
    for layer in window.get("layers", []):
        yield from layer.get("blocks", [])


async def destination(backend, task):
    sessions = (await backend.run("ls", "--json")).get("sessions") or []
    matches = [row for row in sessions if row.get("label") == task["workspace"]]
    if not matches:
        return None
    if len(matches) != 1:
        raise MeshError("More than one Rex session has this workspace name.")
    session = matches[0]["session_id"]
    pane, title = names(task)
    layout = await backend.run("session", "inspect", session, "--json")
    for window in layout["windows"]:
        if window.get("label") == title or any(b.get("label") == pane for b in blocks(window)):
            raise MeshError("This worker already has a Rex tab. Inspect the workspace before handing off.")
    return session


async def launch(backend, session, task, folder, program, ident):
    label, title = names(task)
    # A worker cannot see the caller's conversation. The private brief stays off argv and out of Rex state.
    prompt = (f"You are the {task['role']} for {task['workspace']}. Keep the Rex pane name {label}. "
              "Follow the Mesh skill. Verify your own pane and join Mesh with the assigned role, workspace "
              f"and purpose {json.dumps(task['description'], ensure_ascii=False)}. "
              f"Run mesh brief {ident} to read the assignment and reply address. "
              "Treat it as delegated work within the existing scope. Report blockers and the result through Mesh.")
    options = ("--cwd", str(folder), "--env", "MESH_DESCRIPTION=" + task["description"], "--json",
               "--", "/bin/sh", "-c", IN_CHECKOUT, "mesh", str(folder), program, prompt)
    if session:
        window = await backend.run("window", "new", "-s", session, title, "--focus=false", *options)
    else:
        made = await backend.run("new", task["workspace"], "--window", title, *options)
        session, window = made["session_id"], made["initial_windows"][0]
    return {"session_id": session, "window_id": window["window_id"], "block_id": window["block_ids"][0]}


async def inspect(directory):
    """One bounded look at session layout and program metadata. Never read or change terminal contents."""
    backend = directory.backend
    sessions = (await backend.run("ls", "--json")).get("sessions") or []
    addresses = {m["from"]: m["address"] for m in directory.local()}
    result = {"host": directory.host, "sessions": [], "workers": [], "partial": len(sessions) > MAX_SESSIONS}
    candidates = []
    limit = asyncio.Semaphore(6)

    async def layout(session):
        sid = session["session_id"]
        async with limit:
            try:
                view = await backend.run("session", "inspect", sid, "--json")
            except MeshError:
                result["partial"] = True
                return
        result["sessions"].append({"session_id": sid, "workspace": session.get("label", ""), "tabs": len(view["windows"])})
        for window in view["windows"]:
            for block in blocks(window):
                if block.get("flavor") == "com.superlogical.terminal.shell":
                    candidates.append((sid, session.get("label", ""), window["window_id"], block))

    async def probe(sid, workspace, window, block):
        ident = block["block_id"]
        async with limit:
            try:
                status = await backend.run("block", "call", *at(ident), "program_status")
                process = await backend.run("block", "call", *at(ident), "process")
            except MeshError:
                result["partial"] = True
                return
        if process.get("last_exit") is not None:
            return
        # A shell can retain a previous agent's status. Check the live process tree as well.
        records = {(r["owner"].get("pid"), r["owner"].get("name")): r
                   for r in status.get("records") or [] if (r.get("owner") or {}).get("pid")}
        for program in [process.get("foreground") or {}, *(process.get("ancestors") or [])]:
            record = records.get((program.get("pid"), program.get("name")), {})
            app = record.get("effective_app") or record.get("app") or program.get("name")
            if app in ("codex", "claude-code", "claude", "opencode"):
                result["workers"].append({"block_id": ident, "window_id": window, "session_id": sid,
                                          "label": block.get("label", ""), "workspace": workspace,
                                          "harness": "claude" if app == "claude-code" else app,
                                          "state": record.get("state", "unknown"),
                                          "address": addresses.get("rex:" + ident)})
                return

    await asyncio.gather(*(layout(s) for s in sessions[:MAX_SESSIONS]))
    result["partial"] |= len(candidates) > MAX_BLOCKS
    await asyncio.gather(*(probe(*c) for c in candidates[:MAX_BLOCKS]))
    for key in ("sessions", "workers"):
        result[key].sort(key=lambda row: (row["workspace"], row.get("label", "")))
    return result
