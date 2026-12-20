"""Usage totals from local agent history."""
from bisect import bisect_right
import contextlib
import csv
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import time

try:
    from compression import zstd
except ImportError:
    zstd = None

ARCHIVE_ERRORS = (OSError, EOFError) + ((zstd.ZstdError,) if zstd else ())


class Periods:
    def __init__(self, now=None, *, detail=False):
        self.now = now if now is not None else dt.datetime.now().timestamp()
        local = dt.datetime.fromtimestamp(self.now)
        today = local.date()
        self.detail = detail
        # Match the partial day by local clock time, even across a DST change.
        self.previous_cutoff = (local - dt.timedelta(days=7)).timestamp()
        history_start = today - dt.timedelta(days=29)
        self.month_start = dt.datetime.combine(today.replace(day=1), dt.time()).timestamp()
        self.history_starts = tuple(
            dt.datetime.combine(history_start + dt.timedelta(days=offset), dt.time()).timestamp()
            for offset in range(30)
        )
        self.oldest = min(self.month_start, self.history_starts[0])

    def totals(self, entries):
        history = [0] * len(self.history_starts)
        hourly, previous_last = [0] * 24, 0
        month = 0
        for stamp, value in entries:
            if not self.oldest <= stamp <= self.now:
                continue
            if stamp >= self.month_start:
                month += value
            index = bisect_right(self.history_starts, stamp) - 1
            if index >= 0:
                history[index] += value
                if self.detail:
                    hourly[dt.datetime.fromtimestamp(stamp).hour] += value
                    if self.history_starts[-8] <= stamp <= self.previous_cutoff:
                        previous_last += value
        daily = history[-7:]
        totals = {"today": daily[-1], "week": sum(daily), "month": month, "daily": daily, "history": history}
        if self.detail:
            totals.update(hourly=hourly, previous_week=history[-14:-8] + [previous_last])
        return totals


def obj(value):
    return value if isinstance(value, dict) else {}


def number(value):
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        if 0 <= value < float("inf"):
            return value
    return None


def count(value):
    return int(number(value) or 0)


def load_json(path):
    try:
        return obj(json.loads(path.read_bytes()))
    except (OSError, ValueError):
        return {}


def timestamp(value):
    if isinstance(value, str):
        try:
            return dt.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
        except (ValueError, OverflowError):
            return None
    stamp = number(value)
    return stamp / 1000 if stamp is not None and stamp >= 100_000_000_000 else stamp


def json_records(stream, *markers):
    for line in stream:
        if not all(marker in line for marker in markers):
            continue
        try:
            yield obj(json.loads(line))
        except ValueError:
            continue  # A running agent may still be writing its last event.


def readonly(path):
    # Let SQLite see live WAL records. An idle WAL database can be read
    # without creating shared-memory or WAL files next to the original.
    flags = "?mode=ro"
    if not Path(str(path) + "-wal").exists():
        flags += "&immutable=1"
    return contextlib.closing(sqlite3.connect(path.absolute().as_uri() + flags, uri=True, timeout=2))


@contextlib.contextmanager
def codex_stream(path):
    if path.suffix == ".jsonl":
        with path.open("rb") as stream:
            yield stream
    elif zstd:
        with zstd.open(path, "rb") as stream:
            yield stream
    else:
        with subprocess.Popen(
            ["zstd", "-dc", "--", str(path)], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL
        ) as proc:
            try:
                yield proc.stdout
                if proc.wait():
                    raise OSError("Unreadable Codex archive")
            finally:
                if proc.poll() is None:
                    proc.kill()


def codex_tokens(stream):
    previous = None
    for row in json_records(stream, b'"event_msg"', b'"token_count"'):
        payload = obj(row.get("payload"))
        if row.get("type") != "event_msg" or payload.get("type") != "token_count":
            continue
        info = obj(payload.get("info"))
        total = number(obj(info.get("total_token_usage")).get("total_tokens"))
        last = number(obj(info.get("last_token_usage")).get("total_tokens"))
        if total is not None:
            if previous is None or total < previous:
                used = last if last is not None else total
            else:
                used = total - previous
            previous = total
        else:
            used = last or 0
            if previous is not None:
                previous += used
        if used and (stamp := timestamp(row.get("timestamp"))) is not None:
            yield stamp, int(used)


def save_cache(path, entries):
    try:
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as temp:
            try:
                json.dump(entries, temp, separators=(",", ":"))
                temp.close()
                os.replace(temp.name, path)
            finally:
                Path(temp.name).unlink(missing_ok=True)
    except OSError:
        pass  # The scan still works when the cache directory is read-only.


@contextlib.contextmanager
def session_cache(root, agent):
    """Let concurrent dashboard and detail readers share a single cold scan."""
    with contextlib.ExitStack() as stack:
        try:
            root.mkdir(parents=True, exist_ok=True, mode=0o700)
            lock = stack.enter_context((root / (agent + ".lock")).open("a"))
            fcntl.flock(lock, fcntl.LOCK_EX)
        except OSError:
            yield lambda path, stat, parse: parse(path)
            return
        cache_path = root / (agent + "-history-v1.json")
        cached, updated = load_json(cache_path), {}

        def read(path, stat, parse):
            key = hashlib.sha256(os.fsencode(path)).hexdigest()
            fingerprint = [stat.st_ino, stat.st_size, stat.st_mtime_ns]
            entry = cached.get(key)
            if not (isinstance(entry, list) and len(entry) == 2 and entry[0] == fingerprint):
                entry = [fingerprint, parse(path)]
            updated[key] = entry
            return entry[1]

        yield read
        if updated != cached:
            save_cache(cache_path, updated)


def codex_minutes(path):
    minutes = {}
    with codex_stream(path) as stream:
        for stamp, tokens in codex_tokens(stream):
            # UTC minutes preserve local midnight boundaries, including
            # half-hour and quarter-hour time zones.
            minute = str(int(stamp // 60) * 60)
            minutes[minute] = minutes.get(minute, 0) + tokens
    return minutes


def codex_history(root, periods, cache_root):
    if not any((root / folder).is_dir() for folder in ("sessions", "archived_sessions")):
        return None, "tokens", "No local history"
    candidates = {}
    archive_reader = zstd is not None or shutil.which("zstd")
    for folder in ("archived_sessions", "sessions"):
        for path in (root / folder).rglob("rollout-*.jsonl*"):
            if path.suffix != ".jsonl" and not path.name.endswith(".jsonl.zst"):
                continue
            try:
                stat = path.stat()
            except OSError:
                continue
            if stat.st_mtime < periods.oldest:
                continue
            # An archive and the still-open copy of the same rollout can coexist.
            key = path.name.removesuffix(".zst")
            sibling = candidates.get(key)
            priority = (stat.st_mtime_ns, path.suffix == ".jsonl")
            if sibling is None or priority > sibling[0]:
                candidates[key] = (priority, path, stat)
    entries = []
    missing, failed, readable = False, False, False
    with session_cache(cache_root, "codex") as read:
        for _, path, stat in candidates.values():
            if path.suffix == ".zst" and not archive_reader:
                missing = True
                continue
            try:
                minutes = read(path, stat, codex_minutes)
                entries.extend((int(minute), tokens) for minute, tokens in minutes.items())
                readable = True
            except ARCHIVE_ERRORS:
                failed = True
    note = "Partial history · install zstd to read archives" if missing else ""
    if failed:
        note = "Partial history · some sessions could not be read"
    totals = None if (missing or failed) and not readable else periods.totals(entries)
    return totals, "tokens", note


def claude_messages(path):
    # Retain only timestamp, token count and a digest for cross-file deduplication.
    records = []
    with path.open("rb") as stream:
        for row in json_records(stream, b'"assistant"', b'"usage"'):
            message = obj(row.get("message"))
            usage = obj(message.get("usage"))
            stamp = timestamp(row.get("timestamp"))
            if row.get("type") != "assistant" or not usage or stamp is None:
                continue
            tokens = sum(count(usage.get(k)) for k in (
                "input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens",
            ))
            message_id = message.get("id")
            key = hashlib.sha256(message_id.encode()).hexdigest()[:32] if isinstance(message_id, str) else None
            records.append([key, stamp, tokens])
    return records


def claude_history(roots, periods, cache_root):
    if not any(root.is_dir() for root in roots):
        return None, "tokens", "No local history"
    messages, anonymous = {}, []
    failed, readable = False, False
    with session_cache(cache_root, "claude") as read:
        for root in roots:
            for path in root.rglob("*.jsonl"):
                try:
                    stat = path.stat()
                    if stat.st_mtime < periods.oldest:
                        continue
                    records = read(path, stat, claude_messages)
                    readable = True
                except OSError:
                    failed = True
                    continue
                for key, stamp, tokens in records:
                    if key is None:
                        anonymous.append((stamp, tokens))
                    else:
                        previous = messages.get(key)
                        if previous is not None:
                            stamp, tokens = min(previous[0], stamp), max(previous[1], tokens)
                        messages[key] = (stamp, tokens)
    if failed and not readable:
        return None, "tokens", "Usage history unavailable"
    note = "Partial history · some sessions could not be read" if failed else ""
    return periods.totals(list(messages.values()) + anonymous), "tokens", note


def opencode_tokens(usage):
    if (total := number(usage.get("total"))) is not None:
        return int(total)
    cache = obj(usage.get("cache"))
    return sum(count(usage.get(k)) for k in ("input", "output", "reasoning")) + sum(
        count(cache.get(k)) for k in ("read", "write")
    )


def opencode_db(path, periods):
    with readonly(path) as db:
        tables = {name for name, in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        for table in ("session_message", "message"):
            if table not in tables:
                continue
            if table == "session_message":
                assistants = "type = 'assistant'"
            else:
                assistants = "json_extract(data, '$.role') = 'assistant'"
                if "session_message" in tables:
                    assistants += " AND id NOT IN (SELECT id FROM session_message)"
            rows = db.execute(f"""
                SELECT time_created, json_extract(data, '$.tokens')
                FROM {table}
                WHERE time_created >= ? AND json_valid(data) AND {assistants}
            """, (int(periods.oldest * 1000),))
            for stamp, tokens in rows:
                if isinstance(tokens, str):
                    yield stamp / 1000, opencode_tokens(obj(json.loads(tokens)))


def opencode_history(root, periods):
    db, storage = root / "opencode.db", root / "storage/message"
    if db.is_file():
        entries = list(opencode_db(db, periods))
    elif storage.is_dir():
        entries = []
        for path in storage.glob("*/*.json"):
            if path.stat().st_mtime < periods.oldest:
                continue
            record = load_json(path)
            stamp = timestamp(obj(record.get("time")).get("created"))
            if record.get("role") == "assistant" and stamp is not None:
                entries.append((stamp, opencode_tokens(obj(record.get("tokens")))))
    else:
        return None, "tokens", "No local history"
    return periods.totals(entries), "tokens", ""


def cursor_history(tracking, export, periods):
    if export.is_file():
        with export.open(encoding="utf-8-sig", newline="") as stream:
            rows = csv.DictReader(stream)
            fields = {key.strip().lower(): key for key in rows.fieldnames or []}
            date_column = fields.get("date") or fields.get("timestamp")
            tokens = fields.get("total tokens")
            if not date_column:
                return None, "events", "Export has no Date column"
            entries = []
            for row in rows:
                stamp = timestamp(row.get(date_column))
                if stamp is None:
                    return None, "events", "Export contains an invalid date"
                value = 1
                if tokens:
                    text = (row.get(tokens) or "").strip().replace(",", "")
                    if not text.isdecimal():
                        return None, "tokens", "Export contains an invalid token count"
                    value = int(text)
                entries.append((stamp, value))
        updated = time.strftime("%b %d %H:%M", time.localtime(export.stat().st_mtime))
        return periods.totals(entries), "tokens" if tokens else "events", f"CSV updated {updated}"
    if tracking.is_file():
        # One request can leave many file hashes. Count each once, without
        # reading file names or code. This is a subset of all Cursor activity.
        with readonly(tracking) as db:
            stamps = db.execute("""
                SELECT min(timestamp) FROM ai_code_hashes
                WHERE requestId IS NOT NULL AND requestId != ''
                GROUP BY requestId
            """)
            events = ((stamp, 1) for (raw,) in stamps if (stamp := timestamp(raw)) is not None)
            return periods.totals(events), "edits", "Requests with locally tracked code edits"
    return None, "events", "No tracked edits or Cursor usage export"
