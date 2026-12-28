#!/usr/bin/env python3
"""Read-only Linux leftover inventory. Prints findings as JSON; --human prints readable text. Never changes anything."""
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[5] / ".config/rex/backend"))
from rexbackend import _output as output

HOME = Path.home()
NOW = time.time()
SKIP_DIRS = {"node_modules", ".git", ".venv", "venv", "__pycache__", "site-packages", "proc"}
BACKUP = re.compile(r"(\.(bak|orig|old|rej|dpkg-(old|dist|new|bak)|ucf-(old|dist)|rpmnew|rpmsave)|~)$|\.bak\b|\.reconcile-")
# Version managers: (root, version glob depth 1, how the selected version is found)
RUNTIMES = {
    "nvm node": ".nvm/versions/node", "fnm node": ".local/share/fnm/node-versions",
    "volta node": ".volta/tools/image/node", "pyenv python": ".pyenv/versions",
    "uv python": ".local/share/uv/python", "rustup": ".rustup/toolchains",
    "mise": ".local/share/mise/installs", "asdf": ".asdf/installs",
    "sdkman": ".sdkman/candidates", "goenv": ".goenv/versions", "rbenv": ".rbenv/versions",
    "claude": ".local/share/claude/versions", "cursor-agent": ".local/share/cursor-agent/versions",
    "codex": ".codex/packages/standalone/releases", "codex daemon": ".codex/packages/app-server-daemon/releases",
}


def run(cmd, timeout=60):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def du(path):
    out = run(["du", "-sxk", "--", str(path)], timeout=300).split()
    return int(out[0]) * 1024 if out and out[0].isdigit() else 0


def human(n):
    for unit in ("B", "K", "M", "G", "T"):
        if n < 1024:
            return f"{n:.0f}{unit}"
        n /= 1024
    return f"{n:.1f}P"


def age_days(path):
    try:
        return int((NOW - path.lstat().st_mtime) / 86400)
    except OSError:
        return -1


def section_text(title, rows):
    """One section as readable text, colored where stdout takes colors."""
    lines = ["", output.paint("## " + title, "heading")]
    if not rows:
        lines.append(output.paint("(none)", "muted"))
    for row in rows:
        lines.append("- " + output.paint(row, "warn" if "UNREFERENCED" in row or row.startswith(("failed ", "broken ")) else "value"))
    return "\n".join(lines)


def live_refs():
    """Paths referenced by running processes (exe, cwd, cmdline) and unit files."""
    refs = []
    for pid in Path("/proc").iterdir():
        if not pid.name.isdigit():
            continue
        for name in ("exe", "cwd"):
            try:
                refs.append(os.readlink(pid / name))
            except OSError:
                pass
        try:
            refs.append((pid / "cmdline").read_bytes().replace(b"\0", b" ").decode(errors="replace"))
        except OSError:
            pass
    # Selected versions: bin links, "current" selectors and version-manager aliases.
    for bindir in (HOME / ".local/bin", HOME / "bin", HOME / ".npm-global/bin", Path("/usr/local/bin")):
        if bindir.is_dir():
            for f in bindir.iterdir():
                if f.is_symlink():
                    refs.append(os.path.realpath(f))
    for rel in RUNTIMES.values():
        parent = (HOME / rel).parent
        for sel in ("current", "default", "version", "alias/default"):
            f = parent / sel
            try:
                refs.append(str((HOME / rel) / os.readlink(f)) if f.is_symlink() else
                            str((HOME / rel) / f.read_text().strip().lstrip("v")))
                refs.append(str((HOME / rel) / ("v" + f.read_text().strip().lstrip("v"))))
            except OSError:
                pass
    try:
        refs.append(str(HOME / ".nvm/versions/node" / ("v" + (HOME / ".nvm/alias/default").read_text().strip().lstrip("v"))))
    except OSError:
        pass
    for d in unit_dirs():
        for f in d.glob("**/*"):
            if f.is_file():
                try:
                    refs.append(f.read_text(errors="replace"))
                except OSError:
                    pass
    return "\n".join(refs)


def unit_dirs():
    return [p for p in (HOME / ".config/systemd/user", Path("/etc/systemd/system"),
                        Path("/etc/systemd/user")) if p.is_dir()]


def exec_paths(text):
    """Executables named by Exec*= lines, with %h expanded and prefixes stripped."""
    found = []
    for line in text.splitlines():
        m = re.match(r"\s*Exec(Start|StartPre|StartPost|Stop|Reload)=(.*)", line)
        if not m or not m.group(2).strip():
            continue
        word = m.group(2).split()[0].lstrip("-@:+!")
        word = word.replace("%h", str(HOME))
        if word.startswith("/"):
            found.append(word)
    return found


def scan_systemd():
    rows = []
    for d in unit_dirs():
        for f in sorted(d.rglob("*")):
            if f.is_symlink() and not f.exists():
                rows.append(f"broken link {f} -> {os.readlink(f)}")
            elif f.is_file() and BACKUP.search(f.name):
                rows.append(f"backup unit copy {f} ({age_days(f)}d)")
            elif f.is_file() and f.suffix in {".service", ".conf", ".timer", ".path", ".socket"}:
                try:
                    text = f.read_text(errors="replace")
                except OSError:
                    continue
                for exe in exec_paths(text):
                    if not os.path.exists(exe):
                        rows.append(f"missing executable {exe} in {f}")
    transient = Path(f"/run/user/{os.getuid()}/systemd/transient")
    if transient.is_dir():
        groups = {}
        for f in transient.iterdir():
            groups.setdefault(re.sub(r"[-_.@]?[0-9a-f-]{6,}.*$|\.\w+$", "", f.name), []).append(f)
        for prefix, files in sorted(groups.items(), key=lambda kv: -len(kv[1])):
            if len(files) > 2:
                rows.append(f"{len(files)} transient user units named {prefix}* (pile-up; check RemainAfterExit/CollectMode)")
    for scope in (["--user"], []):
        for line in run(["systemctl", *scope, "--failed", "--no-legend", "--plain"]).splitlines():
            if line.strip():
                rows.append(f"failed {'user' if scope else 'system'} unit: {line.split()[0]}")
    return rows


def broken_links(roots, depth):
    rows = []
    for root in roots:
        root = Path(root).expanduser()
        if not root.is_dir():
            continue
        base = len(root.parts)
        for cur, dirs, files in os.walk(root):
            p = Path(cur)
            dirs[:] = [d for d in dirs if d not in SKIP_DIRS and not (p / d).is_symlink()
                       and len(p.parts) - base < depth]
            for name in files + [d for d in os.listdir(cur) if (p / d).is_symlink()]:
                f = p / name
                if f.is_symlink() and not f.exists():
                    if name.startswith("Singleton"):  # Chromium profile locks, normal when closed
                        continue
                    rows.append(f"{f} -> {os.readlink(f)}")
    return sorted(set(rows))


def scan_runtimes(refs):
    rows = []
    for label, rel in RUNTIMES.items():
        root = HOME / rel
        if not root.is_dir():
            continue
        versions = [v for v in sorted(root.iterdir()) if not v.name.startswith(".")]
        if not versions:
            rows.append(f"{label}: manager present with no installed versions ({root})")
        for v in versions:
            if v.is_symlink():
                continue
            # A plain substring catches PATH entries, ExecStart and running interpreters.
            state = "referenced" if str(v) in refs else "UNREFERENCED"
            rows.append(f"{label} {v.name}: {human(du(v))} {state}, {age_days(v)}d")
    for which in ("node", "python3", "go", "ruby", "java", "dotnet", "brew"):
        hits = run(["sh", "-c", f"which -a {which} 2>/dev/null"]).split()
        if len(set(map(os.path.realpath, hits))) > 1:
            rows.append(f"several {which} on PATH: {', '.join(hits)}")
    return rows


def scan_packages():
    rows = []
    if shutil.which("dpkg"):
        rc = [line.split()[1] for line in run(["dpkg", "-l"]).splitlines() if line.startswith("rc ")]
        if rc:
            rows.append(f"{len(rc)} removed packages with config left (dpkg rc): {' '.join(rc[:12])}{' ...' if len(rc) > 12 else ''}")
        auto = [line.split()[1] for line in run(["apt-get", "-s", "autoremove"]).splitlines() if line.startswith("Remv ")]
        if auto:
            rows.append(f"apt autoremove would remove {len(auto)}: {' '.join(auto[:12])}")
        kernels = sorted(p.name[len("vmlinuz-"):] for p in Path("/boot").glob("vmlinuz-*"))
        running = os.uname().release
        rows.append(f"kernels in /boot: {', '.join(kernels)} (running {running})")
        if kernels and kernels[-1] != running:
            rows.append(f"newer kernel {kernels[-1]} installed; reboot pending before old ones can go")
        stale_mods = [m.name for m in Path("/lib/modules").iterdir() if m.name not in kernels]
        if stale_mods:
            rows.append(f"/lib/modules dirs without a kernel: {len(stale_mods)}")
    if shutil.which("snap"):
        for line in run(["snap", "list", "--all"]).splitlines():
            if "disabled" in line:
                rows.append(f"disabled snap revision: {' '.join(line.split()[:3])}")
    if shutil.which("flatpak"):
        refs = run(["flatpak", "list", "--runtime", "--columns=application,branch"])
        if refs.strip():
            rows.append("flatpak runtimes installed; review with: flatpak uninstall --unused (asks first)")
    for d in (Path("/var/crash"), Path("/var/lib/systemd/coredump")):
        if d.is_dir():
            for f in d.iterdir():
                rows.append(f"crash dump {f} {human(f.stat().st_size)} {age_days(f)}d")
    try:
        mid = Path("/etc/machine-id").read_text().strip()
        for d in Path("/var/log/journal").iterdir():
            if d.is_dir() and d.name != mid and re.fullmatch(r"[0-9a-f]{32}", d.name):
                rows.append(f"journal from an old machine-id: {d} {human(du(d))}")
    except OSError:
        pass
    j = run(["journalctl", "--disk-usage"]).strip()
    if j:
        rows.append(f"system journal: {j}")
    j = run(["journalctl", "--user", "--disk-usage"]).strip()
    if j:
        rows.append(f"user journal: {j}")
    return rows


def scan_temp_groups(roots, days, limit):
    """Many small files can outweigh a few big ones: group by name prefix."""
    groups = {}
    for root in roots:
        try:
            entries = list(Path(root).iterdir())
        except OSError:
            continue
        for e in entries:
            try:
                st = e.lstat()
            except OSError:
                continue
            if st.st_uid != os.getuid():
                continue
            key = f"{root}/" + re.sub(r"[-_.][A-Za-z0-9]{6,}(\.\w+)?$", "", e.name) + "*"
            g = groups.setdefault(key, [0, 0, 0])
            g[0] += 1
            g[1] += du(e) if e.is_dir() and not e.is_symlink() else st.st_blocks * 512
            g[2] += (NOW - st.st_mtime) / 86400 >= days
    rows = sorted(groups.items(), key=lambda kv: -kv[1][1])
    return [f"{k}: {n} entries, {human(s)}, {old} older than {days}d" for k, (n, s, old) in rows[:limit] if n > 1 or s > 50 << 20]


def scan_user_python(limit):
    """pip --user installs, e.g. CUDA wheels pulled onto a GPU-less host."""
    rows = []
    for site in (HOME / ".local/lib").glob("python3*/site-packages"):
        for e in site.iterdir():
            if e.is_dir() and not e.name.endswith((".dist-info", ".egg-info")):
                s = du(e)
                if s > 100 << 20:
                    rows.append((s, f"{e} {human(s)} {age_days(e)}d"))
    gpu = Path("/dev/nvidia0").exists() or bool(run(["sh", "-c", "command -v nvidia-smi"]).strip())
    rows.sort(reverse=True)
    out = [r for _, r in rows[:limit]]
    if not gpu and any("nvidia" in r or "torch" in r or "triton" in r for r in out):
        out.append("CUDA-related packages present on a host without an NVIDIA GPU")
    return out


def scan_shebangs():
    rows = []
    for d in (HOME / ".local/bin", HOME / "bin", Path("/usr/local/bin")):
        if not d.is_dir():
            continue
        for f in d.iterdir():
            try:
                with open(f, "rb") as fh:
                    first = fh.readline(200)
            except OSError:
                continue
            if first.startswith(b"#!"):
                interp = first[2:].split()[0].decode(errors="replace") if first[2:].split() else ""
                if interp.startswith("/") and not os.path.exists(interp):
                    rows.append(f"{f}: interpreter {interp} missing")
    return rows


def scan_old(roots, days, limit, opened):
    items = []
    for root in roots:
        root = Path(root).expanduser()
        if not root.is_dir():
            continue
        try:
            entries = list(root.iterdir())
        except OSError:
            continue
        for e in entries:
            try:
                if e.lstat().st_uid != os.getuid():
                    continue
            except OSError:
                continue
            a = age_days(e)
            if a >= days:
                items.append((du(e), a, e))
    items.sort(reverse=True)
    return [f"{e} {human(s)} {a}d{' OPEN' if str(e) in opened else ''}" for s, a, e in items[:limit]]


def scan_staging(limit):
    """Leftovers from atomic installs/updates: hidden siblings next to package dirs."""
    rows = []
    roots = [HOME / ".npm-global/lib/node_modules", Path("/usr/local/lib/node_modules"), HOME / ".npm/_npx"]
    roots += [p / "lib/node_modules" for p in (HOME / ".nvm/versions/node").glob("*")]
    for root in roots:
        if not root.is_dir():
            continue
        for e in root.iterdir():
            if e.name.startswith(".") and e.is_dir() and e.name != ".bin":
                rows.append((du(e), f"{e} {human(du(e))} {age_days(e)}d"))
    rows.sort(reverse=True)
    return [r for _, r in rows[:limit]]


def scan_backups(limit):
    rows = []
    for root in (HOME / ".config", HOME, HOME / ".local/state", Path("/etc")):
        if not root.is_dir():
            continue
        depth = 1 if root == HOME else 3
        base = len(root.parts)
        for cur, dirs, files in os.walk(root):
            p = Path(cur)
            dirs[:] = [d for d in dirs if d not in SKIP_DIRS and len(p.parts) - base < depth]
            for name in files:
                if BACKUP.search(name) and name != "LOG.old":  # LevelDB rotates LOG.old itself
                    rows.append(f"{p / name} {age_days(p / name)}d")
    return rows[:limit]


def scan_cache(limit):
    root = Path(os.environ.get("XDG_CACHE_HOME", HOME / ".cache"))
    items = []
    if root.is_dir():
        for e in root.iterdir():
            newest = 0.0
            for cur, _, files in os.walk(e):
                for f in files:
                    try:
                        newest = max(newest, os.lstat(os.path.join(cur, f)).st_mtime)
                    except OSError:
                        pass
            idle = int((NOW - newest) / 86400) if newest else -1
            items.append((du(e), idle, e))
    items.sort(reverse=True)
    return [f"{e} {human(s)}, newest write {i}d ago" for s, i, e in items[:limit]]


ALL = "systemd links runtimes packages temp staging backups cache".split()


def main():
    ap = output.Parser(description=__doc__)
    ap.add_argument("--days", type=int, default=7, help="age threshold for temp entries")
    ap.add_argument("--limit", type=int, default=25)
    ap.add_argument("--only", nargs="*", help="sections: " + " ".join(ALL))
    output.add_flags(ap)
    args, human = output.parse(ap)
    want = set(args.only or ALL)
    warnings = [f"unknown section: {name}" for name in sorted(want - set(ALL))]
    refs = live_refs() if want & {"runtimes", "temp"} else ""
    host, stamp = os.uname().nodename, time.strftime("%F %T")
    sections = []
    if human:
        print(output.paint(f"# Linux leftover inventory ({output.clean(host)}, {stamp})", "heading"), flush=True)

    def section(key, title, rows):
        sections.append({"id": key, "title": title, "count": len(rows), "rows": rows})
        if human:
            print(section_text(title, rows), flush=True)

    if "systemd" in want:
        section("systemd", "systemd units", scan_systemd())
    if "links" in want:
        section("broken_links", "Broken symlinks", broken_links(
            ["~", "~/.local", "~/.config", "~/bin", "/usr/local", "/etc"], depth=4)[: args.limit * 2])
        section("shebangs", "Scripts with a missing interpreter", scan_shebangs())
    if "runtimes" in want:
        section("runtimes", "Runtime and tool versions", scan_runtimes(refs))
        section("pip_user", "Large pip --user packages", scan_user_python(args.limit))
    if "packages" in want:
        section("packages", "System packages, crash dumps, journals", scan_packages())
    if "temp" in want:
        section("temp_old", f"Own temp entries older than {args.days}d", scan_old(["/tmp", "/var/tmp"], args.days, args.limit, refs))
        section("temp_groups", "Own temp entries grouped by name", scan_temp_groups(["/tmp", "/var/tmp"], args.days, args.limit))
    if "staging" in want:
        section("staging", "Install/update staging leftovers", scan_staging(args.limit))
    if "backups" in want:
        section("backups", "Backup and merge copies", scan_backups(args.limit * 2))
    if "cache" in want:
        section("cache", "XDG cache by size", scan_cache(args.limit))
    if human:
        for warning in warnings:
            output.emit({"warning": warning}, human=True, error=True, text=output.paint("warning: " + warning, "warn", stream=sys.stderr))
    else:
        output.emit({"host": host, "generated": stamp, "warnings": warnings, "sections": sections})


if __name__ == "__main__":
    main()
