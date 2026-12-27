#!/usr/bin/env python3
"""Add a SessionStart command hook to an agent's JSON hook settings, once, or bring it up to date.

Usage: add-session-hook.py SETTINGS COMMAND MARKER BACKUP [STATUS]

Leaves the file alone when it has this very command. A hook whose command
contains MARKER gets the new command and keeps its place. Otherwise the hook is
appended after the existing ones. Copies the original to BACKUP before a change
and keeps every other setting.
"""
import json
import os
import shutil
import sys
import tempfile


def main():
    if len(sys.argv) not in (5, 6):
        sys.exit(__doc__)
    path, command, marker, backup = sys.argv[1:5]
    status = sys.argv[5] if len(sys.argv) == 6 else None
    settings = {}
    if os.path.exists(path):
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
        settings = json.loads(text) if text.strip() else {}
    if not isinstance(settings, dict):
        sys.exit(f"{path}: expected a JSON object")
    hooks = settings.setdefault("hooks", {})
    groups = hooks.setdefault("SessionStart", [])
    if not isinstance(hooks, dict) or not isinstance(groups, list):
        sys.exit(f"{path}: unexpected hooks layout")
    present = [hook for group in groups for hook in (group or {}).get("hooks", []) if hook]
    if any(hook.get("command") == command for hook in present):
        return
    old = next((hook for hook in present if marker in str(hook.get("command", ""))), None)
    if old:
        old["command"] = command
    else:
        entry = {"type": "command", "command": command, "timeout": 5}
        if status:
            entry["statusMessage"] = status
        groups.append({"hooks": [entry]})
    if os.path.exists(path):
        os.makedirs(os.path.dirname(backup), exist_ok=True)
        shutil.copy2(path, backup)
    directory = os.path.dirname(os.path.abspath(path))
    os.makedirs(directory, exist_ok=True)
    fd, temp = tempfile.mkstemp(dir=directory, prefix=".settings.")
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(settings, handle, indent=2)
        handle.write("\n")
    if os.path.exists(path):
        shutil.copymode(path, temp)
    os.replace(temp, path)
    print("updated" if old else "added")


if __name__ == "__main__":
    main()
