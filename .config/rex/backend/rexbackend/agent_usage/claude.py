"""Read Claude Code's own /usage report and its short-lived utilization cache."""
import datetime as dt
import json
import re
import subprocess
import tempfile
import time
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from .accounts import allowance, status, window
from .history import load_json, number, obj


def weekly_label(model):
    if not isinstance(model, str) or model.lower() == "all models":
        return "All · 7d"
    return model + " · 7d" if re.fullmatch(r"[\w .+-]{1,30}", model) else None


def cached_windows(config):
    # Both file locations are used by Claude Code. Never carry a quota across
    # accounts or show expired limits while the CLI refreshes its cache.
    now = time.time()
    for path in (config / ".claude.json", config.parent / (config.name + ".json")):
        data = load_json(path)
        cache = obj(data.get("cachedUsageUtilization"))
        account = obj(data.get("oauthAccount")).get("accountUuid")
        fetched = number(cache.get("fetchedAtMs"))
        if not account or account != cache.get("accountUuid") or not fetched or not 0 <= now - fetched / 1000 <= 60:
            continue
        usage = obj(cache.get("utilization"))
        windows = {}
        for raw in usage.get("limits") or []:
            limit = obj(raw)
            if limit.get("group") == "weekly":
                model = obj(obj(limit.get("scope")).get("model")).get("display_name")
                if not model and limit.get("kind") != "weekly_all":
                    continue
                label = weekly_label(model)
            elif limit.get("group") == "session":
                label = "5h"
            else:
                continue
            if label and number(limit.get("percent")) is not None:
                windows[label] = window(label, limit["percent"], limit.get("resets_at"))
        for key, label in (("five_hour", "5h"), ("seven_day", "All · 7d"),
                           ("seven_day_opus", "Opus · 7d"), ("seven_day_sonnet", "Sonnet · 7d")):
            limit = obj(usage.get(key))
            if label not in windows and number(limit.get("utilization")) is not None:
                windows[label] = window(label, limit["utilization"], limit.get("resets_at"))
        if windows and all(not entry["reset"] or entry["reset"] > now for entry in windows.values()):
            return list(windows.values())
    return []


def reset_time(line):
    match = re.search(
        r"\bresets? (?:(\w{3}) (\d{1,2}) at )?(\d{1,2})(?::(\d{2}))?\s*(am|pm)\b(?: \(([^()]+)\))?",
        line, re.I,
    )
    if not match:
        return None
    month, day, hour, minute, ampm, zone = match.groups()
    try:
        now = dt.datetime.now(ZoneInfo(zone) if zone else None)
        hour = int(hour) % 12 + (12 if ampm.lower() == "pm" else 0)
        reset = now.replace(hour=hour, minute=int(minute or 0), second=0, microsecond=0)
        if month:
            number = dt.datetime.strptime(month, "%b").month
            reset = reset.replace(year=now.year + (number < now.month), month=number, day=int(day))
        elif reset <= now:
            reset += dt.timedelta(days=1)
        return reset.timestamp() if now < reset <= now + dt.timedelta(days=8) else None
    except (ValueError, ZoneInfoNotFoundError):
        return None


def report_windows(reply):
    # Only read the result record. Other CLI output can contain unrelated
    # session metadata, recommendations, and percentages.
    if isinstance(reply, list):
        reply = next((row for row in reversed(reply) if obj(row).get("type") == "result"), {})
    result = obj(reply).get("result")
    if not isinstance(result, str) or reply.get("is_error"):
        return []
    windows = []
    for line in result.splitlines():
        match = re.match(r"^Current (session|week)(?: \(([^)]+)\))?:\s*(\d+(?:\.\d+)?)% used\b", line.strip(), re.I)
        if match:
            period, model, used = match.groups()
            label = "5h" if period.lower() == "session" else weekly_label(model)
            if label:
                windows.append(window(label, float(used), reset_time(line)))
    return windows


def claude_allowance(executable, config):
    windows = cached_windows(config)
    if windows:
        return allowance(windows)
    if not executable:
        return status("Claude Code CLI unavailable")
    # Let Claude handle its own login. Run the built-in command outside the
    # user's project with tools, hooks, MCP servers and persistence disabled.
    with tempfile.TemporaryDirectory() as cwd:
        try:
            result = subprocess.run([
                executable, "-p", "/usage", "--no-session-persistence", "--output-format", "json",
                "--strict-mcp-config", "--setting-sources", "user",
                "--settings", '{"disableAllHooks":true}', "--tools", "",
            ], cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=24)
        except subprocess.TimeoutExpired:
            return status("Claude /usage timed out · Ctrl+R to retry")
    if result.returncode:
        return status("Claude /usage failed · check the CLI on this host")
    try:
        windows = report_windows(json.loads(result.stdout))
    except ValueError:
        windows = []
    return allowance(cached_windows(config) or windows, "Claude /usage reported no plan limits")
