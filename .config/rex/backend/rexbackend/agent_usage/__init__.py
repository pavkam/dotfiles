"""Detect installed agents without opening a usage store or contacting an account."""
import json
import os
from pathlib import Path
import shutil
import sys
import time


def location(key, default):
    return Path(os.environ.get(key) or default).expanduser()


def executable(*names):
    path = os.environ.get("PATH", os.defpath) + os.pathsep + str(Path.home() / ".local/bin")
    return next((command for name in names if (command := shutil.which(name, path=path))), None)


class LocalAgents:
    def __init__(self):
        home = Path.home()
        self.config = location("XDG_CONFIG_HOME", home / ".config")
        self.cache = location("XDG_CACHE_HOME", home / ".cache") / "rex/agent-usage"
        self.codex = location("CODEX_HOME", home / ".codex")
        self.claude = location("CLAUDE_CONFIG_DIR", home / ".claude")
        self.projects = [self.claude / "projects", self.config / "claude/projects"]
        self.opencode = location("XDG_DATA_HOME", home / ".local/share") / "opencode"
        cursor_root = home / "Library/Application Support" if sys.platform == "darwin" else self.config
        self.cursor_db = cursor_root / "Cursor/User/globalStorage/state.vscdb"
        self.tracking = home / ".cursor/ai-tracking/ai-code-tracking.db"
        self.cursor_export = self.config / "rex/cursor-usage.csv"

    def detect(self):
        found = []
        if executable("codex") or any((self.codex / name).is_dir() for name in ("sessions", "archived_sessions")):
            found.append("codex")
        if executable("claude") or any(path.is_dir() for path in self.projects):
            found.append("claude")
        if (executable("opencode") or (self.opencode / "opencode.db").is_file()
                or (self.opencode / "storage/message").is_dir()):
            found.append("opencode")
        if (executable("cursor-agent", "cursor") or self.cursor_db.is_file()
                or (Path.home() / ".cursor").is_dir() or self.cursor_export.is_file()):
            found.append("cursor")
        return found

    def history(self, agent, periods):
        import sqlite3
        import subprocess
        from . import history

        try:
            if agent == "codex":
                result = history.codex_history(self.codex, periods, self.cache)
            elif agent == "claude":
                roots = list(dict.fromkeys(p.resolve() for p in self.projects if p.is_dir()))
                result = history.claude_history(roots, periods, self.cache)
            elif agent == "opencode":
                result = history.opencode_history(self.opencode, periods)
            elif agent == "cursor":
                result = history.cursor_history(self.tracking, self.cursor_export, periods)
            else:
                raise KeyError(agent)
            totals, unit, note = result
        except (OSError, ValueError, sqlite3.Error, subprocess.SubprocessError):
            totals, unit, note = None, "", "Usage history unavailable"
        return {"totals": totals, "unit": unit, "history_note": note}

    def allowance(self, agent):
        from . import accounts
        from .claude import claude_allowance

        query = {
            "codex": lambda: accounts.codex_allowance(executable("codex")),
            "claude": lambda: claude_allowance(executable("claude"), self.claude),
            "opencode": lambda: accounts.opencode_allowance(self.opencode),
            "cursor": lambda: accounts.cursor_allowance(executable("cursor-agent")),
        }
        return accounts.account_result(query[agent])


def dashboard(agent=None):
    """Keep the combined response for viewers opened before progressive loading."""
    from concurrent.futures import ThreadPoolExecutor
    from .history import Periods

    local = LocalAgents()
    periods = Periods(detail=agent is not None)
    with ThreadPoolExecutor(max_workers=8) as pool:
        pending = [
            (key, pool.submit(local.history, key, periods), pool.submit(local.allowance, key))
            for key in local.detect() if agent is None or key == agent
        ]
        rows = [{"id": key, "source": "", **history.result(), **quota.result()} for key, history, quota in pending]
    return {"agents": rows, "checked_at": int(periods.now), "week_started_at": int(periods.history_starts[-7]),
            "history_dates": [int(stamp) for stamp in periods.history_starts]}


def main(args):
    if not args or len(args) == 1 and args[0] in ("codex", "claude", "opencode", "cursor"):
        result = dashboard(args[0] if args else None)
    elif args == ["detect"]:
        result = {"agents": LocalAgents().detect(), "checked_at": int(time.time())}
    elif len(args) >= 2 and args[1] in ("codex", "claude", "opencode", "cursor"):
        operation, agent = args[:2]
        local = LocalAgents()
        if operation == "allowance":
            result = local.allowance(agent)
        elif operation in ("history", "detail"):
            from .history import Periods
            periods = Periods(int(args[2]) if len(args) > 2 else None, detail=operation == "detail")
            result = local.history(agent, periods)
            result["checked_at"] = int(periods.now)
            result["history_dates"] = [int(stamp) for stamp in periods.history_starts]
        else:
            return 2
    else:
        return 2
    print(json.dumps(result, ensure_ascii=False))
    return 0
