#!/usr/bin/env python3
"""Add the notify hooks to a coding agent's JSON hook settings, once.

Usage: add-agent-hooks.py claude|codex|cursor SETTINGS BACKUP

Adds only the hooks that are missing and keeps every other setting. The original
is copied to BACKUP before a change.
"""
import json
import os
import shutil
import sys
import tempfile

SCRIPT = ".agents/hooks/notify"
RESUMED = {
    # Only Interrupt and PostToolBatch tell that a prompt was denied.
    "claude": ["PostToolUse", "PostToolUseFailure", "PostToolBatch", "UserPromptSubmit", "Stop", "StopFailure",
               "SubagentStop", "Interrupt", "SessionEnd"],
    "codex": ["PostToolUse", "UserPromptSubmit", "Stop", "SessionEnd", "Interrupt"],
}
# Cursor has no event for a waiting prompt, so it only learns how to reach the user.
CURSOR = ("/bin/sh -c '\"$HOME/.agents/instructions/load\" 2>/dev/null | python3 -c "
          "\"import json,sys; t=sys.stdin.read(); print(json.dumps(dict(additional_context=t) if t else dict()))\"'")


def wanted(agent):
    """Each hook as (event, text that identifies it, entry)."""
    if agent == "cursor":
        return [("sessionStart", ".agents/instructions/load", {"command": CURSOR, "timeout": 5})]
    events = [("PermissionRequest", "blocked"), *((event, "resumed") for event in RESUMED[agent])]
    if agent == "claude":
        # Claude says so when a prompt has been open for some seconds.
        events.append(("Notification", "blocked"))
        # Its own questions can be answered elsewhere. That hook waits as long as the prompt may stay open.
        events.append(("PermissionRequest", "ask"))
    found = []
    for event, what in events:
        call = f"{SCRIPT}\" {what} {agent}"
        hook = {"type": "command", "command": f"/bin/sh -c '\"$HOME/{call} || true'", "timeout": 15}
        # Nothing outlives the session's end, so that one is waited for.
        if what == "ask":
            hook["timeout"] = 7 * 24 * 3600
        elif event != "SessionEnd":
            hook["async"] = True
        entry = {"hooks": [hook]}
        if what == "ask":
            entry["matcher"] = "AskUserQuestion"
        if event == "Notification":
            entry["matcher"] = "permission_prompt"
        found.append((event, call, entry))
    return found


def main():
    if len(sys.argv) != 4 or sys.argv[1] not in ("claude", "codex", "cursor"):
        sys.exit(__doc__)
    agent, path, backup = sys.argv[1:]
    settings = {}
    if os.path.exists(path):
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
        settings = json.loads(text) if text.strip() else {}
    if not isinstance(settings, dict) or not isinstance(settings.setdefault("hooks", {}), dict):
        sys.exit(f"{path}: unexpected hooks layout")
    if agent == "cursor":
        settings.setdefault("version", 1)
    changed = False
    for event, marker, entry in wanted(agent):
        groups = settings["hooks"].setdefault(event, [])
        if not isinstance(groups, list):
            sys.exit(f"{path}: unexpected hooks layout")
        commands = [str(hook.get("command", "")) for group in groups if isinstance(group, dict)
                    for hook in [group, *(group.get("hooks") or [])] if isinstance(hook, dict)]
        if not any(marker in command for command in commands):
            groups.append(entry)
            changed = True
    if not changed:
        return
    # Follow a link, so a settings file kept elsewhere stays where it is.
    path = os.path.realpath(path)
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    fd, temp = tempfile.mkstemp(dir=directory, prefix=".settings.")
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(settings, handle, indent=2, ensure_ascii=False)
        handle.write("\n")
    if os.path.exists(path):
        os.makedirs(os.path.dirname(backup), exist_ok=True)
        shutil.copy2(path, backup)
        shutil.copymode(path, temp)
    os.replace(temp, path)
    print("added")


if __name__ == "__main__":
    main()
