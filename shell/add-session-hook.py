#!/usr/bin/env python3
"""Add a SessionStart command hook to an agent's JSON hook settings, once.

Usage: add-session-hook.py SETTINGS COMMAND MARKER BACKUP [STATUS]

Leaves the file alone when a hook command already contains MARKER. Otherwise
copies the original to BACKUP and appends the hook after the existing ones,
keeping every other setting.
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
    for group in groups:
        for hook in (group or {}).get("hooks", []):
            if marker in str((hook or {}).get("command", "")):
                return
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
    print("added")


if __name__ == "__main__":
    main()
