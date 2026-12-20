"""Exercise retained usage, window boundaries, and account response parsing."""
from contextlib import closing, redirect_stdout
import datetime as dt
import io
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import time
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from rexbackend import agent_usage
from rexbackend.agent_usage import accounts, claude, history


def midnight(year, month, day):
    return dt.datetime(year, month, day).timestamp()


def event(stamp, used, total):
    return {
        "timestamp": dt.datetime.fromtimestamp(stamp, dt.timezone.utc).isoformat(),
        "type": "event_msg",
        "payload": {"type": "token_count", "info": {
            "last_token_usage": {"total_tokens": used}, "total_token_usage": {"total_tokens": total},
        }},
    }


def jsonlines(rows):
    return b"".join(json.dumps(row).encode() + b"\n" for row in rows)


class UsageHistory(unittest.TestCase):
    def setUp(self):
        self.today = midnight(2026, 12, 3)
        self.periods = history.Periods(self.today + 60)

    def test_periods_include_today_and_cross_into_previous_month(self):
        rows = [(midnight(2026, 11, 26), 10), (midnight(2026, 11, 27), 3),
                (midnight(2026, 12, 1), 5), (self.today, 7), (self.today + 61, 40)]
        self.assertEqual(self.periods.totals(rows), {
            "today": 7, "week": 15, "month": 12, "daily": [3, 0, 0, 0, 5, 0, 7],
            "history": [0] * 22 + [10, 3, 0, 0, 0, 5, 0, 7],
        })

    def test_month_keeps_usage_from_before_the_chart(self):
        periods = history.Periods(midnight(2026, 12, 20))
        rows = [(midnight(2026, 12, 1), 30), (midnight(2026, 12, 15), 2), (periods.now, 1)]
        self.assertEqual(periods.totals(rows), {
            "today": 1, "week": 3, "month": 33, "daily": [0, 2, 0, 0, 0, 0, 1],
            "history": [0] * 10 + [30] + [0] * 13 + [2] + [0] * 4 + [1],
        })

    def test_month_on_the_31st_includes_the_day_outside_recent_history(self):
        periods = history.Periods(midnight(2026, 12, 31))
        rows = [(midnight(2026, 12, 1), 30), (midnight(2026, 12, 2), 2), (periods.now, 1)]
        totals = periods.totals(rows)
        self.assertEqual(totals["month"], 33)
        self.assertEqual(totals["history"], [2] + [0] * 28 + [1])

    def test_detail_hours_and_previous_week_stop_at_the_same_local_time(self):
        now = dt.datetime(2026, 12, 31, 12, 30).timestamp()
        periods = history.Periods(now, detail=True)
        cutoff = dt.datetime(2026, 12, 24, 12, 30).timestamp()
        totals = periods.totals([
            (midnight(2026, 12, 1), 100), (midnight(2026, 12, 2), 9),
            (midnight(2026, 12, 18), 6), (cutoff, 2), (cutoff + 1, 7),
            (midnight(2026, 12, 25), 11), (now, 13), (now + 1, 100),
        ])
        self.assertEqual(totals["month"], 148)
        self.assertEqual(totals["previous_week"], [6, 0, 0, 0, 0, 0, 2])
        self.assertEqual(totals["daily"], [11, 0, 0, 0, 0, 0, 13])
        self.assertEqual(totals["hourly"], [26] + [0] * 11 + [22] + [0] * 11)
        self.assertEqual(sum(totals["hourly"]), sum(totals["history"]))

    def test_detail_only_queries_the_selected_agent(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(Path, "home", return_value=Path(folder)), \
                patch.object(agent_usage.shutil, "which", return_value="installed"), \
                patch.object(history, "opencode_history", return_value=(None, "tokens", "No history")), \
                patch.object(accounts, "opencode_allowance", return_value=accounts.status("No account")), \
                patch.object(accounts, "cursor_allowance") as cursor, \
                patch.object(accounts, "codex_allowance") as codex, \
                patch.object(history, "claude_history") as claude:
            report = agent_usage.dashboard("opencode")
        self.assertEqual([item["id"] for item in report["agents"]], ["opencode"])
        cursor.assert_not_called()
        codex.assert_not_called()
        claude.assert_not_called()

    def test_codex_cumulative_counts_ignore_duplicates_and_fork_inheritance(self):
        stream = io.BytesIO(jsonlines([
            event(self.today - 60, 12, 1012), event(self.today, 25, 1037),
            event(self.today, 25, 1037), event(self.today + 5, 15, 1052),
        ]))
        self.assertEqual(
            self.periods.totals(list(history.codex_tokens(stream))),
            {"today": 40, "week": 52, "month": 52, "daily": [0, 0, 0, 0, 0, 12, 40],
             "history": [0] * 28 + [12, 40]},
        )

    @unittest.skipUnless(history.zstd, "requires Python zstd")
    def test_codex_one_rollout_across_archive_and_live_history(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for name in ("sessions", "archived_sessions", "cache"):
                (root / name).mkdir()
            archived = root / "archived_sessions/rollout-demo.jsonl.zst"
            archived.write_bytes(history.zstd.compress(jsonlines([event(self.today, 10, 10)])))
            os.utime(archived, (self.today, self.today))
            live = root / "sessions/rollout-demo.jsonl"
            live.write_bytes(jsonlines([event(self.today, 10, 10), event(self.today, 20, 30)]))
            for _ in range(2):
                totals, _, note = history.codex_history(root, self.periods, root / "cache")
                self.assertEqual(totals["today"], 30)
                self.assertEqual(note, "")

    def test_claude_deduplicates_streamed_and_copied_messages(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            usage = {"input_tokens": 3, "output_tokens": 4, "cache_read_input_tokens": 5}
            stamp = dt.datetime.fromtimestamp(self.today, dt.timezone.utc).isoformat()
            message = {"type": "assistant", "timestamp": stamp, "message": {"id": "a", "usage": usage}}
            (root / "session.jsonl").write_bytes(jsonlines([message, message]))
            usage["output_tokens"] = 7
            (root / "copy.jsonl").write_bytes(jsonlines([message]))
            totals, _, _ = history.claude_history([root], self.periods, root / "cache")
            self.assertEqual(totals["today"], 15)

    def test_claude_cache_invalidates_changed_files_and_drops_removed_files(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            cache = root / "cache"
            path = root / "private-name.jsonl"
            message = {"type": "assistant", "timestamp": self.today,
                       "message": {"id": "private-id", "content": "private-text", "usage": {"output_tokens": 4}}}
            path.write_bytes(jsonlines([message]))
            with patch.object(history, "claude_messages", wraps=history.claude_messages) as parse:
                for _ in range(2):
                    totals, _, _ = history.claude_history([root], self.periods, cache)
                    self.assertEqual(totals["today"], 4)
                self.assertEqual(parse.call_count, 1)
                saved = next(cache.glob("*.json")).read_text()
                self.assertNotIn("private-", saved)
                message["message"]["usage"]["output_tokens"] = 26
                path.write_bytes(jsonlines([message]))
                self.assertEqual(history.claude_history([root], self.periods, cache)[0]["today"], 26)
                self.assertEqual(parse.call_count, 2)
                path.unlink()
                self.assertEqual(history.claude_history([root], self.periods, cache)[0]["today"], 0)

    def test_opencode_reads_both_generations_once(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            with closing(sqlite3.connect(root / "opencode.db")) as db, db:
                db.execute("CREATE TABLE message (id TEXT, time_created INTEGER, data TEXT)")
                db.execute("CREATE TABLE session_message (id TEXT, time_created INTEGER, type TEXT, data TEXT)")
                legacy = json.dumps({"role": "assistant", "tokens": {"total": 25}})
                current = json.dumps({"tokens": {"input": 5, "output": 10, "cache": {"read": 7}}})
                stamp = int(self.today * 1000)
                db.executemany("INSERT INTO message VALUES (?, ?, ?)", [
                    ("migrated", stamp, legacy), ("legacy-only", stamp, legacy),
                ])
                db.execute("INSERT INTO session_message VALUES (?, ?, ?, ?)",
                           ("migrated", stamp, "assistant", current))
            totals, _, _ = history.opencode_history(root, self.periods)
            self.assertEqual(totals["today"], 47)

    def test_cursor_counts_distinct_tracked_edits_and_prefers_csv_events(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            db_path, export = root / "tracking.db", root / "cursor-usage.csv"
            self.assertIsNone(history.cursor_history(db_path, export, self.periods)[0])
            with closing(sqlite3.connect(db_path)) as db, db:
                db.execute("CREATE TABLE ai_code_hashes(timestamp, requestId)")
                db.executemany("INSERT INTO ai_code_hashes VALUES (?, ?)", [
                    (self.today * 1000, "edit"), ((self.today + 5) * 1000, "edit"),
                    (self.today * 1000, None), ((self.today - 200) * 1000, "other"),
                ])
            totals, unit, _ = history.cursor_history(db_path, export, self.periods)
            self.assertEqual((totals["today"], totals["week"], unit), (1, 2, "edits"))
            stamp = dt.datetime.fromtimestamp(self.today, dt.timezone.utc).isoformat()
            export.write_text("Date,Kind\n" + stamp + ",Included\n")
            totals, unit, note = history.cursor_history(db_path, export, self.periods)
            self.assertEqual((totals["today"], totals["week"], unit), (1, 1, "events"))
            self.assertIn("CSV updated", note)
            export.write_text('Date,Kind,Total Tokens\n' + stamp + ',Included,"1,500"\n')
            totals, unit, _ = history.cursor_history(db_path, export, self.periods)
            self.assertEqual((totals["today"], unit), (1500, "tokens"))
            export.write_text("Date,Kind\nunknown,Included\n")
            self.assertIsNone(history.cursor_history(db_path, export, self.periods)[0])


class ProgressiveScan(unittest.TestCase):
    def run_command(self, *args):
        output = io.StringIO()
        with redirect_stdout(output):
            self.assertEqual(agent_usage.main(list(args)), 0)
        return json.loads(output.getvalue())

    def test_detect_never_reads_history_or_account_data(self):
        with patch.object(agent_usage, "executable", return_value="installed"), \
                patch.object(agent_usage.LocalAgents, "history") as read, \
                patch.object(agent_usage.LocalAgents, "allowance") as query:
            found = self.run_command("detect")
            self.assertEqual(found["agents"], ["codex", "claude", "opencode", "cursor"])
            self.assertIsInstance(found["checked_at"], int)
            read.assert_not_called()
            query.assert_not_called()

    def test_history_and_allowance_are_independent(self):
        with patch.object(agent_usage.LocalAgents, "history", return_value={"totals": None}) as read, \
                patch.object(agent_usage.LocalAgents, "allowance", return_value=accounts.status("No login")) as query:
            for op in ("history", "detail"):
                report = self.run_command(op, "claude", "1797724800")
                self.assertEqual(len(report["history_dates"]), 30)
                self.assertEqual(report["checked_at"], 1797724800)
                agent, period = read.call_args.args
                self.assertEqual(agent, "claude")
                self.assertEqual(period.detail, op == "detail")
            query.assert_not_called()
            self.assertEqual(self.run_command("allowance", "codex")["quota_note"], "No login")
            query.assert_called_once_with("codex")
            self.assertEqual(read.call_count, 2)


class SubscriptionAllowance(unittest.TestCase):
    def test_claude_native_report_ignores_unrelated_percentages(self):
        reply = [
            {"type": "assistant", "result": "Current session: 70% used"},
            {"type": "result", "result": (
                "Current session: 22.5% used · resets 1:30pm (Europe/Lisbon)\n"
                "Current week (all models): 100% used · day 6 of 7\n"
                "Current week (Fable): 87% used · resets tomorrow\n"
                "Other figures: 50% used"
            )},
        ]
        with tempfile.TemporaryDirectory() as folder, patch.object(
                subprocess, "run", return_value=subprocess.CompletedProcess([], 0, json.dumps(reply))
        ) as run:
            report = claude.claude_allowance("claude", Path(folder) / ".claude")
        command = run.call_args.args[0]
        self.assertEqual(command[:3], ["claude", "-p", "/usage"])
        self.assertIn("--no-session-persistence", command)
        self.assertIn("--strict-mcp-config", command)
        self.assertEqual(command[command.index("--tools") + 1], "")
        self.assertEqual(run.call_args.kwargs["stdin"], subprocess.DEVNULL)
        self.assertEqual([(w["label"], w["remaining"]) for w in report["windows"]],
                         [("5h", 77.5), ("All · 7d", 0), ("Fable · 7d", 13)])
        self.assertIsNotNone(report["windows"][0]["reset"])
        self.assertEqual(claude.report_windows({"result": "No costs. 0 tokens."}), [])
        self.assertEqual(claude.report_windows({"result": "Current session: 70% used", "is_error": True}), [])

    def test_claude_cache_requires_current_account_and_fresh_windows(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(subprocess, "run") as run:
            config = Path(folder) / ".claude"
            path = Path(folder) / ".claude.json"
            now = time.time()
            scoped = {"kind": "weekly_scoped", "group": "weekly", "percent": 87, "is_active": False,
                      "scope": {"model": {"display_name": "Fable"}}, "resets_at": now + 3600}
            cache = {"accountUuid": "active", "fetchedAtMs": int(now * 1000),
                     "utilization": {"limits": [
                         {"kind": "weekly_all", "group": "weekly", "percent": 100}, scoped],
                         "seven_day": {"utilization": 100}, "five_hour": None}}
            def save():
                path.write_text(json.dumps({"oauthAccount": {"accountUuid": "active"}, "cachedUsageUtilization": cache}))
            save()
            report = claude.claude_allowance("claude", config)
            run.assert_not_called()
            self.assertEqual([w["remaining"] for w in report["windows"]], [0, 13])
            scoped["resets_at"] = now - 1
            save()
            self.assertFalse(claude.cached_windows(config))
            scoped["resets_at"] = now + 100
            cache["accountUuid"] = "previous"
            save()
            self.assertFalse(claude.cached_windows(config))
            cache.update(accountUuid="active", fetchedAtMs=int(now * 1000) - 62000)
            save()
            self.assertFalse(claude.cached_windows(config))
            run.side_effect = subprocess.TimeoutExpired(["claude"], 24)
            self.assertIn("timed out", claude.claude_allowance("claude", config)["quota_note"])

    def test_cursor_cli_uses_only_the_reported_plan(self):
        reply = json.dumps({"subscriptionTier": "Pro", "userEmail": "never display"})
        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, reply)) as run:
            result = accounts.cursor_allowance("cursor-agent")
        self.assertEqual(run.call_args.args[0], ["cursor-agent", "about", "--format", "json"])
        self.assertIn("Pro", result["quota_note"])
        self.assertNotIn("never display", json.dumps(result))
        self.assertFalse(result["windows"])

    def test_codex_reports_remaining_and_keeps_each_window(self):
        reply = {"rateLimitsByLimitId": {"codex": {
            "primary": {"usedPercent": 75, "windowDurationMins": 300, "resetsAt": 1797724800},
            "secondary": {"usedPercent": 0, "windowDurationMins": 10080},
        }}}
        result = accounts.codex_windows(reply)
        self.assertEqual(result["billing"], "subscription")
        self.assertEqual(result["windows"], [
            {"label": "5h", "remaining": 25, "reset": 1797724800},
            {"label": "7d", "remaining": 100, "reset": None},
        ])

    def test_opencode_allowance_maps_updated_api_windows(self):
        reply = {"usage": {"rolling": {"percent": 50}, "weekly": {"percent": 100}, "monthly": {"percent": 0}}}
        with patch.dict(os.environ, {"OPENCODE_GO_API_KEY": "test-go-key"}), patch.object(
            accounts, "request", return_value=reply
        ) as fetch:
            result = accounts.opencode_allowance(Path("/unused"))
        self.assertEqual(result["billing"], "subscription")
        self.assertEqual([value["remaining"] for value in result["windows"]], [50, 0, 100])
        self.assertEqual(fetch.call_args.args[0], "https://opencode.ai/inference/go/v1/usage")


if __name__ == "__main__":
    unittest.main()
