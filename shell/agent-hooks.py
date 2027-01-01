#!/usr/bin/env python3
"""Bring the hooks of these dotfiles in a coding agent's settings up to date.

Usage: agent-hooks.py claude|codex|cursor SETTINGS BACKUP

wanted() lists every hook. One that is missing is added, one that differs is changed where it stands, and one that is
no longer listed is removed. Every other hook and setting stays as it is. Without a difference the file is not touched.
Otherwise the original is copied to BACKUP first, and a line says what changed.
"""
import json
import os
import shutil
import sys
import tempfile

# Only these dotfiles write commands that start like this.
OURS = tuple(f"/bin/sh -c '\"$HOME/{script}" for script in (
    ".agents/instructions/load\"", ".local/bin/mesh\" hook"))
WAITING = ".agents/hooks/waiting"
RESUMED = {
    # Only Interrupt and PostToolBatch tell that a prompt was denied.
    "claude": ["PostToolUse", "PostToolUseFailure", "PostToolBatch", "UserPromptSubmit", "Stop", "StopFailure",
               "SubagentStop", "Interrupt", "SessionEnd"],
    "codex": ["PostToolUse", "UserPromptSubmit", "Stop", "SessionEnd", "Interrupt"],
}


def command(script, *words, quiet=False):
    call = " ".join([f'"$HOME/{script}"', *words])
    return f"/bin/sh -c '{call}{' 2>/dev/null' if quiet else ''} || true'"


# Only replace the actual prompt hooks shipped here. A user's command can also mention the old script.
PROMPTS = {command(script, action, agent)
           for script, actions in ((WAITING, ("asked", "settled")), (".agents/hooks/notify", ("blocked", "resumed", "ask")))
           for action in actions for agent in RESUMED}


def wanted(agent):
    """Each hook as (event, matcher, hook)."""
    if agent == "cursor":
        # Cursor has no event for a waiting prompt, so it only learns how to reach the user.
        return [("sessionStart", None, {"command": (
            "/bin/sh -c '\"$HOME/.agents/instructions/load\" 2>/dev/null | python3 -c "
            "\"import json,sys; t=sys.stdin.read(); print(json.dumps(dict(additional_context=t) if t else dict()))\"'"),
            "timeout": 5})]
    found = []

    def add(event, run, timeout, matcher=None, **extra):
        if agent == "codex" and event in ("SessionEnd", "Interrupt"):
            # It allows no more for these and warns about it at each start.
            timeout = 3
        found.append((event, matcher, {"type": "command", "command": run, "timeout": timeout, **extra}))

    load, mesh = ".agents/instructions/load", ".local/bin/mesh"
    if agent == "claude":
        # It cuts off long hooks, so the rules and the memory each have their own.
        for part in ("rules", "memory"):
            add("SessionStart", command(load, part, quiet=True), 5)
        add("SessionStart", command(mesh, "hook", "start", agent, quiet=True), 10)
    else:
        add("SessionStart", command(load, quiet=True), 5, statusMessage="Loading shared agent instructions")
        add("SessionStart", command(mesh, "hook", "start", agent, quiet=True), 10, statusMessage="Joining mesh")
    # Give the background hook time for the 30-second delay and one send. No hook waits for a reply.
    add("PermissionRequest", command(WAITING, "asked", agent), 60, **{"async": True})
    for event in RESUMED[agent]:
        # Nothing outlives the session's end, so that one is waited for.
        add(event, command(WAITING, "settled", agent), 15, **({} if event == "SessionEnd" else {"async": True}))
    add("SessionEnd", command(mesh, "hook", "end", agent, quiet=True), 10)
    if agent == "claude":
        # Claude says so when a prompt has been open for some seconds.
        add("Notification", command(WAITING, "asked", agent), 60, "permission_prompt", **{"async": True})
    return found


def script(hook):
    """Which of our scripts a hook runs, if any."""
    run = str(hook.get("command", ""))
    if run in PROMPTS:
        return WAITING
    return next((start for start in OURS if run.startswith(start)), None)


def places(groups):
    """Each hook of ours with the group it is in. Cursor has no groups, so there a hook is its own group."""
    return [(group, hook) for group in groups if isinstance(group, dict)
            for hook in (group["hooks"] if isinstance(group.get("hooks"), list) else [group])
            if isinstance(hook, dict) and script(hook)]


def drop(groups, group, hook):
    # By identity, because two hooks can be equal.
    if group is not hook:
        group["hooks"][:] = [other for other in group["hooks"] if other is not hook]
    if group is hook or not group["hooks"]:
        groups[:] = [other for other in groups if other is not group]


def entry(agent, matcher, hook):
    if agent == "cursor":
        return hook
    return {**({"matcher": matcher} if matcher else {}), "hooks": [hook]}


def bring_up_to_date(groups, agent, todo):
    """Change the groups of one event in place. Says what was done, a word for each hook."""
    done, own, pairs = [], places(groups), []
    # The same command first, then an older form of it. A hook that keeps its place keeps the user's trust in Codex.
    for same in (lambda old, new: old["command"] == new["command"], lambda old, new: script(old) == script(new)):
        for item in list(todo):
            found = next((place for place in own if same(place[1], item[1])), None)
            if found:
                own.remove(found)
                todo.remove(item)
                pairs.append((found, item))
    for (group, old), (matcher, hook) in pairs:
        same_group = group is old or (group.get("matcher") or None) == matcher
        if same_group and old == hook:
            continue
        done.append("changed")
        if same_group:
            old.clear()
            old.update(hook)
        else:
            drop(groups, group, old)
            groups.append(entry(agent, matcher, hook))
    for matcher, hook in todo:
        done.append("added")
        groups.append(entry(agent, matcher, hook))
    for group, old in own:
        done.append("removed")
        drop(groups, group, old)
    return done


def update(settings, agent):
    hooks = settings.setdefault("hooks", {})
    if not isinstance(hooks, dict) or not all(isinstance(groups, list) for groups in hooks.values()):
        raise ValueError("unexpected hooks layout")
    plan = {}
    for event, matcher, hook in wanted(agent):
        plan.setdefault(event, []).append((matcher, hook))
    done = []
    for event in [*hooks, *(event for event in plan if event not in hooks)]:
        groups = hooks.setdefault(event, [])
        told = bring_up_to_date(groups, agent, plan.get(event, []))
        done += told
        if told and not groups:
            del hooks[event]
    if done and agent == "cursor":
        settings.setdefault("version", 1)
    return done


def main():
    if len(sys.argv) != 4 or sys.argv[1] not in ("claude", "codex", "cursor"):
        sys.exit(__doc__)
    agent, path, backup = sys.argv[1:]
    # Follow a link, so a settings file kept elsewhere stays where it is.
    path = os.path.realpath(path)
    settings = {}
    try:
        if os.path.exists(path):
            with open(path, encoding="utf-8") as handle:
                text = handle.read()
            settings = json.loads(text) if text.strip() else {}
        if not isinstance(settings, dict):
            raise ValueError("expected a JSON object")
        done = update(settings, agent)
    except ValueError as error:
        sys.exit(f"{path}: {error}")
    if not done:
        return
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    fd, temp = tempfile.mkstemp(dir=directory, prefix=".settings.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(settings, handle, indent=2, ensure_ascii=False)
            handle.write("\n")
        if os.path.exists(path):
            os.makedirs(os.path.dirname(backup), exist_ok=True)
            shutil.copy2(path, backup)
            shutil.copymode(path, temp)
        os.replace(temp, path)
    except (OSError, ValueError) as error:
        os.unlink(temp)
        sys.exit(f"{path}: {error}")
    print(", ".join(f"{done.count(what)} {what}" for what in ("added", "changed", "removed") if what in done))


if __name__ == "__main__":
    main()
