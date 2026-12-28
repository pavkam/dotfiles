#!/usr/bin/env python3
"""Read-only Mac storage inventory. Prints JSON, or readable text with --human. Only --report writes new files."""
import csv
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from datetime import date
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[5] / ".config/rex/backend"))
from rexbackend import _output as output


SUPPORT = "Library/Application Support"
# Split at ownership boundaries so a cache never stands in for a whole profile.
SPLIT = {
    ".config", ".config/gcloud", ".local", ".local/bin", ".local/share",
    ".local/state", ".local/share/claude/versions", ".local/share/cursor-agent/versions",
    ".cache", ".expo", ".dotnet", ".gemini", ".cursor", ".antigravity", ".vscode",
    ".nvm/versions/node", ".rubies", ".npm", ".hermes", "Library/Caches",
    "Library/Logs", "Library/Python", SUPPORT, SUPPORT + "/Caches",
    ".ServiceHub", ".local/share/claude", ".local/share/cursor-agent",
    ".nvm", ".nvm/versions", SUPPORT + "/GitKrakenCLI", SUPPORT + "/GitKrakenCLI/versions",
    ".local/share/opencode", SUPPORT + "/Cursor/User", SUPPORT + "/Cursor/User/globalStorage",
}
LIBRARY = (
    "Caches", "Logs", "Application Support", "Containers", "Group Containers",
    "Preferences", "HTTPStorages", "WebKit", "Saved Application State", "LaunchAgents",
    "Python",
)
CACHES = {
    ".expo/ios-simulator-app-cache", ".expo/expo-go", ".ServiceHub/logs",
    ".dotnet/symbolcache", ".config/gcloud/logs", ".npm/_cacache", ".npm/_npx",
    SUPPORT + "/Caches/cursor-updater", SUPPORT + "/SymbolSourceSymbols",
    SUPPORT + "/zoom.us/AutoUpdater", "Library/Caches/Homebrew",
    "Library/Caches/pip", "Library/Caches/CocoaPods", "Library/Caches/Yarn",
    "Library/Caches/ReactNative", "Library/Caches/dotslash", ".pytest_cache",
}
APP_DATABASES = {".local/share/opencode/opencode.db", SUPPORT + "/Cursor/User/globalStorage/state.vscdb"}
CACHE_NAMES = {"Cache", "Code Cache", "CachedData", "GPUCache", "DawnCache",
               "DawnGraphiteCache", "DawnWebGPUCache", "CachedExtensionVSIXs"}
APPS = {
    ".antigravity": ("Antigravity", "agy"), ".cursor": ("Cursor", "cursor-agent"),
    ".vscode": ("Visual Studio Code", "code"), ".dotnet": ("", "dotnet"),
    ".config/gcloud": ("", "gcloud"), ".local/share/claude": ("Claude", "claude"),
    ".local/share/cursor-agent": ("Cursor", "cursor-agent"),
    ".local/share/opencode": ("", "opencode"), "Cursor": ("Cursor", "cursor-agent"),
    "RealtimeBoard": ("Miro", ""), "com.elgato.StreamDeck": ("Stream Deck", ""),
    "BraveSoftware": ("Brave Browser", ""), "zoom.us": ("zoom.us", ""),
}
# A normal .zcompdump-host-5.9 also ends in digits. Require the extra host.PID.
DUMP = re.compile(r"\.zcompdump(?:-[^/]+-\d+\.\d+(?:\.\d+)*)?\.[^/]+\.\d+$")
PROMPT_TEMP = re.compile(r"\.cache/p10k-dump-[^/]+\.zsh\.tmp\.\d+(?:\.zwc)?")


def open_paths():
    """Take one snapshot. Never treat missing lsof as evidence of inactivity."""
    try:
        proc = subprocess.run(["lsof", "-nP", "-Fn0"], capture_output=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode or not proc.stdout:
        return None
    paths = set()
    for field in proc.stdout.split(b"\0"):
        field = field.lstrip(b"\n")
        if field.startswith(b"n/"):
            p = Path(os.fsdecode(field[1:]))
            paths.add(p)
            paths.update(p.parents)
    return paths or None


def children(p, warnings):
    try:
        return sorted(p.iterdir())
    except OSError as exc:
        warnings.append(f"{p.name} ({exc.strerror})")
        return []


def inventory(home, warnings):
    """Yield disjoint roots. Do not descend through directory links."""
    device = home.stat().st_dev

    def roots(p):
        rel = p.relative_to(home).as_posix()
        try:
            s = p.lstat()
        except OSError as exc:
            warnings.append(f"{rel} ({exc.strerror})")
            return
        if s.st_dev != device:
            warnings.append(f"{rel} (other volume)")
            return
        if stat.S_ISDIR(s.st_mode) and (rel in SPLIT or p.parent == home / SUPPORT):
            for child in children(p, warnings):
                yield from roots(child)
        else:
            yield p

    for p in children(home, warnings):
        if p.name.startswith("."):
            yield from roots(p)
    lib = home / "Library"
    if lib.is_symlink() or not lib.is_dir() or lib.stat().st_dev != device:
        return
    for name in LIBRARY:
        p = lib / name
        if p.is_symlink() or not p.is_dir() or p.stat().st_dev != device:
            continue
        if name in ("Caches", "Logs", "Python", "Application Support"):
            yield from roots(p)
        else:
            for child in children(p, warnings):
                if not child.name.startswith(("com.apple.", "group.com.apple.")):
                    yield from roots(child)


@dataclass
class Entry:
    path: str
    kind: str = "Review"
    size: int = 0
    files: int = 0
    latest: float = 0
    changed: float = 0
    errors: int = 0
    links: int = 0
    evidence: str = ""


def measure(path, label, seen):
    """Block sizes, newest file write and newest metadata change, without reading files."""
    item = Entry(label)
    try:
        root = path.lstat()
        if stat.S_ISLNK(root.st_mode):
            try:
                path.stat()
                item.kind = "Link"
            except FileNotFoundError:
                item.kind = "Broken link"
            return item
        pending = [(path, root)]
        while pending:
            p, s = pending.pop()
            if s.st_dev != root.st_dev:
                item.errors += 1
                continue
            item.changed = max(item.changed, s.st_ctime, s.st_mtime)
            if stat.S_ISDIR(s.st_mode):
                try:
                    with os.scandir(p) as entries:
                        for child in entries:
                            try:
                                pending.append((child.path, child.stat(follow_symlinks=False)))
                            except OSError:
                                item.errors += 1
                except OSError:
                    item.errors += 1
            elif stat.S_ISLNK(s.st_mode):
                item.links += 1
            elif stat.S_ISREG(s.st_mode):
                item.latest = max(item.latest, s.st_mtime)
                item.files += 1
                if s.st_nlink > 1:
                    key = (s.st_dev, s.st_ino)
                    if key in seen:
                        continue
                    seen.add(key)
                item.size += s.st_blocks * 512
    except OSError:
        item.errors += 1
    return item


def evidence_hint(rel, applications):
    for prefix, (app, cmd) in APPS.items():
        name = prefix if prefix.startswith(".") else SUPPORT + "/" + prefix
        if rel == name or rel.startswith(name + "/"):
            break
    else:
        if not rel.startswith(SUPPORT + "/"):
            return ""
        app, cmd = rel.split("/")[2], ""
    hints = []
    if app:
        hints.append("app name found" if app.casefold() in applications else "no exact app match")
    if cmd:
        hints.append(cmd + (" on PATH" if shutil.which(cmd) else " absent from PATH"))
    if rel in APP_DATABASES:
        hints.append("SQLite app data, measure unused pages with references/sqlite.md")
    elif rel.endswith(("-wal", "-shm")) and rel[:-4] in APP_DATABASES:
        hints.append("SQLite sidecar, keep with its database")
    return ", ".join(hints)


def classify(item, rel, busy, cutoff, now):
    if item.errors:
        return "Incomplete"
    if item.kind in ("Link", "Broken link"):
        return item.kind
    if busy is None:
        return "Open files unknown"
    if busy:
        return "Open"
    if item.changed >= now - 7200:
        return "Recent"
    if item.changed >= cutoff:
        return "Current"
    if not item.files:
        return "No regular files"
    if rel.startswith(".zcompdump"):
        return "Old zsh dump" if DUMP.fullmatch(rel) else "Shell state"
    if PROMPT_TEMP.fullmatch(rel):
        return "Old zsh dump"
    if rel in CACHES or (rel.startswith(SUPPORT + "/") and rel.count("/") == 3
                         and rel.split("/")[-1] in CACHE_NAMES):
        return "Old cache or log"
    if rel.endswith("/extensions") or "/versions/" in rel or rel.startswith(".rubies/"):
        return "Check installation"
    return "Older data"


def stamp(t):
    return date.fromtimestamp(t).isoformat() if t else "-"


def display(s):
    # Paths start with ~/ or /. Keep control characters out of terminals and reports.
    return re.sub(r"[\x00-\x1f\x7f-\x9f\x60]", "?", s)


GROUPS = [
    ("Old caches and temporary files", {"Old cache or log", "Old zsh dump"}),
    ("Check tools, extensions and data", {"Check installation", "Older data"}),
    ("Broken commands and links", {"Broken link"}),
    ("Other entries, including active and incomplete scans", None),
]


def grouped(rows):
    """(title, entries) for each group that has any, in report order."""
    remaining, result = list(rows), []
    for title, kinds in GROUPS:
        group = [r for r in remaining if not kinds or r.kind in kinds]
        if kinds:
            remaining = [r for r in remaining if r.kind not in kinds]
        if group:
            result.append((title, group))
    return result


def summarize(rows, limit, warnings):
    lines = ["# Storage review", "", f"{date.today()} · Decimal MB · No cleanup performed",
             "", "Sizes are allocated blocks. Last write is the newest file modification.",
             "Age and missing app matches are clues. Verify usage and ownership before removal."]
    for w in warnings:
        lines.append(f"- Warning about `{display(w)}`")
    for title, group in grouped(rows):
        mb = sum(r.size for r in group) / 1e6
        lines += ["", f"## {title} ({len(group)} entries, {mb:,.1f} MB)", ""]
        for r in group[:limit]:
            note = f", {r.evidence}" if r.evidence else ""
            lines.append(f"- {r.size/1e6:,.2f} MB · {stamp(r.latest)} · {r.kind}{note} · "
                         f"`{display(r.path)}`")
        if len(group) > limit:
            lines.append(f"- {len(group)-limit} more entries. Use --report for every path.")
    return "\n".join(lines) + "\n"


KIND_ROLES = {"Old cache or log": "ok", "Old zsh dump": "ok", "Broken link": "error", "Incomplete": "warn",
              "Open": "warn", "Open files unknown": "warn", "Recent": "warn"}


def styled(summary):
    """The summary with colors where stdout takes them, line by line."""
    lines = []
    for line in summary.splitlines():
        if line.startswith("#"):
            lines.append(output.paint(line, "heading"))
        elif line.startswith("- Warning"):
            lines.append(output.paint(line, "warn"))
        elif line.startswith("- ") and " · " in line:
            size, when, rest = line[2:].split(" · ", 2)
            kind = rest.split(" · ")[0].split(",")[0]
            lines.append("- " + " · ".join([output.paint(size, "value"), output.paint(when, "muted"),
                                            output.paint(rest, KIND_ROLES.get(kind, "label"))]))
        else:
            lines.append(output.paint(line, "muted") if line.startswith(("Sizes", "Age")) else output.clean(line))
    return "\n".join(lines) + "\n"


def data(rows, limit, warnings, folder=None):
    """The report as JSON-ready data: the same groups and limits as the summary, paths as they are."""
    result = {"date": date.today().isoformat(), "unit": "bytes", "cleanup_performed": False, "warnings": warnings,
              "sections": [{"title": title, "count": len(group), "size_bytes": sum(r.size for r in group),
                            "omitted": max(0, len(group) - limit),
                            "entries": [{"path": r.path, "status": r.kind, "size_bytes": r.size,
                                         "newest_write": stamp(r.latest) if r.latest else None,
                                         "latest_change": stamp(r.changed) if r.changed else None,
                                         "files": r.files, "links": r.links, "errors": r.errors,
                                         "evidence": r.evidence} for r in group[:limit]]}
                           for title, group in grouped(rows)]}
    if folder:
        result["report_directory"] = str(folder)
    return result


def report(destination, rows, summary):
    folder = Path(tempfile.mkdtemp(prefix="storage-review-", dir=destination))
    (folder / "Review.md").write_text(summary, encoding="utf-8", errors="replace")
    with (folder / "Inventory.csv").open("x", encoding="utf-8-sig",
                                          errors="replace", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(["Status", "Path", "Allocated bytes", "Newest file write",
                         "Latest change", "Files", "Nested links", "Scan errors", "Evidence"])
        for r in rows:
            writer.writerow([r.kind, display(r.path), r.size, stamp(r.latest), stamp(r.changed),
                             r.files, r.links, r.errors, r.evidence])
    return folder


def main():
    parser = output.Parser(description=__doc__)
    parser.add_argument("--days", type=int, default=90, help="age threshold in days (default 90)")
    parser.add_argument("--limit", type=int, default=12, help="rows per section (default 12)")
    parser.add_argument("--report", type=Path, metavar="DIR",
                        help="create a private Markdown and CSV report in an existing directory")
    parser.add_argument("--check", type=Path, nargs="+", metavar="PATH",
                        help="inspect only these non-overlapping paths, including their contents")
    output.add_flags(parser)
    args, human = output.parse(parser)

    def fail(message):
        output.fail(parser, message, human)

    if args.days < 0 or args.limit < 1:
        fail("use nonnegative days and a positive limit")
    if args.report and not args.report.is_dir():
        fail("choose an existing local directory for --report")
    home = Path.home().resolve()
    warnings, rows, seen = [], [], set()
    if args.check:
        paths = []
        for raw in args.check:
            p = raw.expanduser().absolute()
            if ".." in p.parts or p.parent.resolve() != p.parent:
                fail("use the physical parent path without symlinks or '..'")
            if any(p == q or q in p.parents or p in q.parents for q in paths):
                fail("provide separate, non-overlapping paths")
            paths.append(p)
    else:
        paths = list(inventory(home, warnings))
        for folder in (Path("/usr/local/bin"), Path("/opt/homebrew/bin")):
            if not folder.is_dir() or folder.is_symlink():
                continue
            paths.extend(p for p in children(folder, warnings) if p.is_symlink() and not p.exists())

    applications = {p.stem.casefold() for folder in (Path("/Applications"), home / "Applications")
                    if not folder.is_symlink() and folder.is_dir()
                    for p in children(folder, warnings) if p.suffix == ".app"}
    opened = open_paths()
    if opened is None:
        warnings.append("Open files could not be checked. Verify running processes manually.")
    now = time.time()
    for p in paths:
        local = home in p.parents
        rel = p.relative_to(home).as_posix() if local else str(p)
        item = measure(p, "~/" + rel if local else rel, seen)
        busy = None if opened is None else p in opened
        item.kind = classify(item, rel, busy, now - args.days * 86400, now)
        item.evidence = evidence_hint(rel, applications)
        rows.append(item)
    rows.sort(key=lambda i: (-i.size, i.path))
    errors = sum(r.errors for r in rows)
    if errors:
        warnings.append(f"{errors} skipped or unreadable entries. See Incomplete rows in CSV.")
    limit = len(rows) if args.check else args.limit
    summary = summarize(rows, limit, warnings)
    folder = None
    if args.report:
        try:
            folder = report(args.report, rows, summary)
        except OSError as failure:
            output.fail(parser, f"could not write the report: {failure.strerror or type(failure).__name__}", human, 1)
    if human:
        print(styled(summary), end="")
        if folder:
            print(output.paint("Private report directory", "label"), output.paint(str(folder), "value"))
    else:
        output.emit(data(rows, limit, warnings, folder))
    if args.check and (errors or opened is None):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
