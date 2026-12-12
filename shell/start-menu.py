#!/usr/bin/env python3
"""start-menu: a small centered launcher shown when a new interactive shell opens.

It lists the most recently changed git repositories (opened with the selected
coding agent) plus any extra commands, all defined in a YAML file (default: $XDG_CONFIG_HOME/start-menu/menu.yaml, falling back
to ~/.config, or $START_MENU_CONFIG). See start-menu.example.yaml next to this script.

Output protocol (stdout, the UI itself is drawn on /dev/tty):
  line 1: directory to cd into (may be empty)
  line 2: command to run there (may be empty)
  line 3: "close" when the shell should exit after the command (auto-opened tabs)
Exit 0 = something chosen, 1 = Esc / quit / nothing to show, 2 = error.

  start-menu.py               show the menu
                              (the last agent picked is kept in $XDG_STATE_HOME/start-menu/state.json)
  start-menu.py --should-open exit 0 if the menu should auto-open in this shell
                              (in Rex: only in a tab's first pane, not in splits)
  start-menu.py --update-offer COUNT SNOOZE [--preview]
                read short Git log lines from stdin and return y, n or later
"""
import json, os, re, select, shutil, signal, subprocess, sys, termios, time, tty, unicodedata
from contextlib import contextmanager
from concurrent.futures import ThreadPoolExecutor

HOME = os.path.expanduser("~")
CONFIG = os.environ.get("START_MENU_CONFIG") or os.path.join(
    os.environ.get("XDG_CONFIG_HOME") or os.path.join(HOME, ".config"), "start-menu", "menu.yaml")

# ── minimal YAML (mappings, lists, scalars, inline [lists]) ──────────────────
def _scalar(v):
    v = v.strip()
    if not v:
        return None
    if v[0] in "\"'" and v[-1] == v[0] and len(v) > 1:
        s = v[1:-1]
        return s.replace("\\\"", "\"").replace("\\\\", "\\") if v[0] == '"' else s.replace("''", "'")
    if v.startswith("[") and v.endswith("]"):
        inner = v[1:-1].strip()
        return [_scalar(x) for x in _split_inline(inner)] if inner else []
    low = v.lower()
    if low in ("true", "yes", "on"):
        return True
    if low in ("false", "no", "off"):
        return False
    if low == "null":                     # '~' stays a path (home), not YAML null
        return None
    if re.fullmatch(r"-?\d+", v):
        return int(v)
    return v

def _split_inline(s):
    out, cur, q = [], "", None
    for c in s:
        if q:
            cur += c
            if c == q:
                q = None
        elif c in "\"'":
            q = c; cur += c
        elif c == ",":
            out.append(cur); cur = ""
        else:
            cur += c
    out.append(cur)
    return out

def _strip_comment(line):
    q = None
    for i, c in enumerate(line):
        if q:
            if c == q:
                q = None
        elif c in "\"'":
            q = c
        elif c == "#" and (i == 0 or line[i - 1] in " \t"):
            return line[:i].rstrip()
    return line.rstrip()

def parse_yaml(text):
    lines = []
    for n, raw in enumerate(text.splitlines(), 1):
        if "\t" in raw[: len(raw) - len(raw.lstrip())]:
            raise ValueError(f"line {n}: use spaces, not tabs, for indentation")
        s = _strip_comment(raw)
        if s.strip() and s.strip() != "---":
            lines.append((len(s) - len(s.lstrip()), s.strip(), n))
    pos = 0

    def block(indent):
        nonlocal pos
        if pos >= len(lines):
            return None
        return seq(indent) if lines[pos][1].startswith("- ") or lines[pos][1] == "-" else mapping(indent)

    def mapping(indent):
        nonlocal pos
        out = {}
        while pos < len(lines):
            ind, s, n = lines[pos]
            if ind < indent:
                break
            if ind > indent:
                raise ValueError(f"line {n}: unexpected indentation")
            if s.startswith("- ") or s == "-":
                break
            m = re.match(r"([^:]+?)\s*:(?:\s+(.*))?$", s)
            if not m:
                raise ValueError(f"line {n}: expected 'key: value'")
            key, val = m.group(1).strip().strip("\"'"), (m.group(2) or "").strip()
            pos += 1
            if val:
                out[key] = _scalar(val)
            elif pos < len(lines) and (lines[pos][0] > ind or (lines[pos][0] == ind and lines[pos][1].startswith("-"))):
                out[key] = block(lines[pos][0])
            else:
                out[key] = None
        return out

    def seq(indent):
        nonlocal pos
        out = []
        while pos < len(lines):
            ind, s, n = lines[pos]
            if ind < indent or not (s.startswith("- ") or s == "-"):
                break
            if ind > indent:
                raise ValueError(f"line {n}: unexpected indentation")
            rest = s[1:].strip()
            if not rest:
                pos += 1
                out.append(block(lines[pos][0]) if pos < len(lines) and lines[pos][0] > ind else None)
            elif re.match(r"[^\"'\[][^:]*:(\s|$)", rest):
                # "- key: value" starts a mapping whose keys sit at ind + 2
                lines[pos] = (ind + 2, rest, n)
                out.append(mapping(ind + 2))
            else:
                pos += 1
                out.append(_scalar(rest))
        return out

    result = block(lines[0][0]) if lines else {}
    if pos < len(lines):
        raise ValueError(f"line {lines[pos][2]}: unexpected content")
    return result or {}

# ── config ───────────────────────────────────────────────────────────────────
class ConfigError(Exception):
    pass

STATE = os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.join(HOME, ".local", "state"), "start-menu", "state.json")
DEFAULT_AGENTS = [("claude", "claude"), ("codex", "codex"), ("opencode", "opencode"),
                  ("cursor", "cursor-agent"), ("pi", "pi")]

def expand(p):
    return os.path.expandvars(os.path.expanduser(str(p)))

def as_list(v):
    return [] if v is None else v if isinstance(v, list) else [v]

def installed(run):
    exe = run.split()[0] if run.split() else ""
    return bool(exe) and shutil.which(expand(exe)) is not None

def load_config():
    try:
        with open(CONFIG, encoding="utf-8") as f:
            cfg = parse_yaml(f.read())
    except ValueError as e:
        raise ConfigError(f"{CONFIG}: {e}")
    if not isinstance(cfg, dict):
        raise ConfigError(f"{CONFIG}: expected a mapping at the top level")
    repos = cfg.get("repositories") or {}
    if isinstance(repos, list):           # allow 'repositories: [~/dev, ~/src]'
        repos = {"paths": repos}
    if not isinstance(repos, dict):
        raise ConfigError(f"{CONFIG}: 'repositories' must be a mapping or a list of folders")
    count, depth = repos.get("count", "auto"), repos.get("depth", 3)
    if count != "auto" and (not isinstance(count, int) or count < 0):
        raise ConfigError(f"{CONFIG}: repositories.count must be 'auto' or a whole number")
    if not isinstance(depth, int) or depth < 0:
        raise ConfigError(f"{CONFIG}: repositories.depth must be a whole number")
    cmds = []
    for i, c in enumerate(as_list(cfg.get("commands"))):
        if isinstance(c, str):
            c = {"name": c, "run": c}
        if not isinstance(c, dict) or not (c.get("run") or c.get("cwd")):
            raise ConfigError(f"{CONFIG}: commands[{i}] needs a 'run' or 'cwd' value")
        cmds.append({"name": str(c.get("name") or c.get("run") or c["cwd"]), "run": str(c.get("run") or ""),
                     "cwd": expand(c["cwd"]) if c.get("cwd") else "", "key": str(c.get("key") or "")[:1]})
    # Agents: "shell" (just cd) first, then the configured list (or the defaults), keeping installed ones.
    agents = []
    for i, a in enumerate(as_list(cfg.get("agents")) or [{"name": n, "run": r} for n, r in DEFAULT_AGENTS]):
        if isinstance(a, str):
            a = {"name": a.split()[0], "run": a}
        if not isinstance(a, dict) or not a.get("run"):
            raise ConfigError(f"{CONFIG}: agents[{i}] needs a 'run' value")
        if installed(str(a["run"])):
            agents.append({"name": str(a.get("name") or a["run"]), "run": str(a["run"]), "icon": str(a.get("icon") or "")})
    legacy = repos.get("command")         # older configs: repositories.command
    if legacy and not any(a["run"] == legacy for a in agents):
        agents.insert(0, {"name": str(legacy).split()[0], "run": str(legacy)})
    agents.insert(0, {"name": "shell", "run": ""})
    return {
        "title": str(cfg.get("title") or "start"),
        "close": cfg.get("close_on_exit", True) is not False,
        "icons": cfg.get("icons", True) is not False,
        "paths": [expand(p) for p in as_list(repos.get("paths"))],
        "count": count if count == "auto" else min(AUTO_MAX, count),
        "depth": depth,
        "exclude": set(str(x) for x in as_list(repos.get("exclude", ["node_modules"]))),
        "agents": agents,
        "commands": cmds,
    }

def load_state():
    try:
        with open(STATE, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}

def save_state(state):
    try:
        os.makedirs(os.path.dirname(STATE), exist_ok=True)
        tmp = STATE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(state, f)
        os.replace(tmp, STATE)
    except OSError:
        pass

# ── repositories ─────────────────────────────────────────────────────────────
def find_repos(cfg):
    found = []
    def walk(d, depth):
        if os.path.exists(os.path.join(d, ".git")):
            found.append(d)
            return
        if depth >= cfg["depth"]:
            return
        try:
            entries = sorted(os.scandir(d), key=lambda e: e.name)
        except OSError:
            return
        for e in entries:
            if e.name.startswith(".") or e.name in cfg["exclude"]:
                continue
            try:
                if e.is_dir(follow_symlinks=False):
                    walk(e.path, depth + 1)
            except OSError:
                pass
    for p in cfg["paths"]:
        if os.path.isdir(p):
            walk(p, 0)
    return found

def git(repo, *args):
    try:
        return subprocess.run(["git", "--no-optional-locks", "-C", repo, *args], stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=5).stdout
    except Exception:
        return ""

# Project type -> (Nerd Font icon, 256-colour, plain fallback). First match wins.
KINDS = [
    ("expo",       "", 81,  "rn"),  # React Native / Expo
    ("typescript", "", 74,  "ts"),
    ("javascript", "", 185, "js"),
    ("rust",       "", 173, "rs"),
    ("go",         "", 80,  "go"),
    ("python",     "", 221, "py"),
    ("dotnet",     "\U000f031b", 134, "cs"),
    ("swift",      "", 209, "sw"),
    ("kotlin",     "", 99,  "kt"),
    ("java",       "", 167, "jv"),
    ("ruby",       "", 160, "rb"),
    ("php",        "", 104, "php"),
    ("terraform",  "\U000f1062", 98, "tf"),
    ("c",          "", 75,  "c"),
    ("docker",     "", 33,  "dk"),
    ("docs",       "", 250, "md"),
    ("git",        "", 202, "git"),
]
KIND = {k: (i, c, f) for k, i, c, f in KINDS}

def detect_kind(repo):
    try:
        names = set(os.listdir(repo))
    except OSError:
        return "git"
    has = lambda *xs: any(x in names for x in xs)
    ext = lambda *es: any(n.endswith(es) for n in names)
    if "package.json" in names:
        try:
            with open(os.path.join(repo, "package.json"), encoding="utf-8") as f:
                pkg = json.load(f)
            deps = {**(pkg.get("dependencies") or {}), **(pkg.get("devDependencies") or {})}
        except (OSError, ValueError, AttributeError):
            deps = {}
        if "expo" in deps or "react-native" in deps or has("app.json", "metro.config.js"):
            return "expo"
        return "typescript" if "typescript" in deps or has("tsconfig.json") else "javascript"
    if has("Cargo.toml"):
        return "rust"
    if has("go.mod"):
        return "go"
    if has("pyproject.toml", "requirements.txt", "setup.py", "Pipfile", "uv.lock"):
        return "python"
    if ext(".sln", ".csproj", ".fsproj") or has("global.json", "Directory.Build.props"):
        return "dotnet"
    if has("Package.swift") or ext(".xcodeproj", ".xcworkspace"):
        return "swift"
    if has("build.gradle.kts", "settings.gradle.kts"):
        return "kotlin"
    if has("pom.xml", "build.gradle"):
        return "java"
    if has("Gemfile"):
        return "ruby"
    if has("composer.json"):
        return "php"
    if ext(".tf"):
        return "terraform"
    if has("CMakeLists.txt", "meson.build", "configure.ac"):
        return "c"
    if has("Dockerfile", "docker-compose.yml", "compose.yaml"):
        return "docker"
    if sum(n.endswith(".md") for n in names) >= 3 or has("mkdocs.yml", "docusaurus.config.js"):
        return "docs"
    return "git"

def inspect(repo):
    """Last change = newest of: last commit, HEAD reflog (commit/checkout/pull/reset),
    and mtime of any modified/untracked file. Never writes to the repo."""
    commits = []
    for row in git(repo, "log", "-3", "--format=%ct%x00%s").splitlines():
        ts, _, subj = row.partition("\0")
        if ts.isdigit():
            commits.append((int(ts), subj))
    t = commits[0][0] if commits else 0
    subject = commits[0][1] if commits else ""
    reflog = git(repo, "rev-parse", "--path-format=absolute", "--git-path", "logs/HEAD").strip()
    try:
        t = max(t, int(os.path.getmtime(reflog)))
    except OSError:
        pass
    entries = git(repo, "status", "--porcelain=v1", "-b", "-z").split("\0")
    branch, ahead, behind, dirty = "", 0, 0, 0
    if entries and entries[0].startswith("## "):
        head = entries[0][3:]
        branch = head.split("...")[0].split(" [")[0]
        m = re.search(r"ahead (\d+)", head); ahead = int(m.group(1)) if m else 0
        m = re.search(r"behind (\d+)", head); behind = int(m.group(1)) if m else 0
        if branch.startswith("HEAD (no branch)"):
            branch = "detached"
        elif branch.startswith("No commits yet on "):
            branch = branch[len("No commits yet on "):]
        entries = entries[1:]
    skip, files = False, []
    for e in entries:
        if skip or len(e) < 4:          # rename/copy entries carry an extra source path
            skip = False
            continue
        skip = e[0] in "RC"
        dirty += 1
        if len(files) < 5:
            files.append((e[:2].strip() or "?", e[3:]))
        if dirty <= 300:
            try:
                t = max(t, int(os.lstat(os.path.join(repo, e[3:])).st_mtime))
            except OSError:
                pass
    return dict(path=repo, time=t, branch=branch, dirty=dirty, ahead=ahead, behind=behind,
                subject=subject, commits=commits, files=files, kind=detect_kind(repo))

def worktree_paths(repo):
    """All live, non-bare checkouts of a repository, main one first."""
    paths, cur = [], {}
    for line in git(repo, "worktree", "list", "--porcelain").splitlines() + [""]:
        if not line:
            if cur.get("worktree") and "bare" not in cur and "prunable" not in cur and os.path.isdir(cur["worktree"]):
                paths.append(cur["worktree"])
            cur = {}
        else:
            k, _, v = line.partition(" ")
            cur[k] = v
    return paths

AUTO_BASE, AUTO_MAX = 5, 12     # count: auto shows 5, more when the screen has room

def load_repos(cfg):
    """Recent repositories, each with its other worktrees (newest first) under 'worktrees'.
    Checkouts that share a git directory are grouped under the main one."""
    if not cfg["count"] or not cfg["paths"]:
        return []
    found = find_repos(cfg)
    with ThreadPoolExecutor(max_workers=16) as ex:
        commons = list(ex.map(lambda p: git(p, "rev-parse", "--path-format=absolute", "--git-common-dir").strip(), found))
        groups = {}
        for p, c in zip(found, commons):
            groups.setdefault(c or p, []).append(p)
        keys = list(groups)
        trees = list(ex.map(lambda k: worktree_paths(groups[k][0]), keys))
        for k, t in zip(keys, trees):
            groups[k] = t or groups[k]
        every = sorted({p for ps in groups.values() for p in ps})
        info = dict(zip(every, ex.map(inspect, every)))
    repos = []
    for paths in groups.values():
        main = dict(info[paths[0]])
        main["worktrees"] = sorted((info[p] for p in paths[1:]), key=lambda r: r["time"], reverse=True)
        main["latest"] = max([main["time"]] + [w["time"] for w in main["worktrees"]])
        repos.append(main)
    return sorted(repos, key=lambda r: r["latest"], reverse=True)    # all of them: search covers every one

# ── rendering ────────────────────────────────────────────────────────────────
ESC = "\x1b["
RESET, BOLD, DIM = ESC + "0m", ESC + "1m", ESC + "2m"
ITALIC = ESC + "3m"
fg = lambda n: f"{ESC}38;5;{n}m"
ACCENT, ACCENT2, YELLOW, GREEN, GREY, TEXT = fg(141), fg(110), fg(179), fg(108), fg(244), fg(252)
SELBG, CHIPBG = ESC + "48;5;236m", ESC + "48;5;60m"
ICON = {"branch": ("", "⎇"), "commit": ("", "•"), "dirty": ("", "●"), "clean": ("", "✓"),
        "cmd": ("", ">"), "term": ("", ">"), "agent": ("\U000f06a9", "agent"), "folder": ("\uf413", ""), "worktree": ("\uf126", "+"),
        "dir": ("\uf413", "/"), "file": ("\uf4a5", "·"), "home": ("\uf46d", "~"), "disk": ("\uf472", "")}

def folder_info(path):
    """A folder's visible contents: counts, newest entries and free space (for command cards)."""
    try:
        entries = list(os.scandir(path))
    except OSError:
        return None
    dirs = files = 0
    recent = []
    for e in entries:
        if e.name.startswith("."):
            continue
        try:
            isdir, t = e.is_dir(), int(e.stat(follow_symlinks=False).st_mtime)
        except OSError:
            continue
        dirs, files = dirs + isdir, files + (not isdir)
        recent.append((t, e.name, isdir))
    recent.sort(reverse=True)
    try:
        free = shutil.disk_usage(path).free
    except OSError:
        free = None
    return dict(time=recent[0][0] if recent else 0, dirs=dirs, files=files, recent=recent[:3], free=free)

def plural(n, word):
    return f"{n} {word}" + ("" if n == 1 else "s")

def human(n):
    for unit in "BKMGT":
        if n < 1000 or unit == "T":
            return f"{n:.0f}{unit}" if unit == "B" or n >= 10 else f"{n:.1f}{unit}"
        n /= 1024

def width(s):
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 0 if unicodedata.combining(c) else 1 for c in s)

def fit(s, n):
    if n <= 0:
        return ""
    if width(s) <= n:
        return s + " " * (n - width(s))
    out = ""
    for c in s:
        if width(out + c) > n - 1:
            break
        out += c
    return out + "…" + " " * (n - 1 - width(out))

def ago(t):
    if not t:
        return "never"
    d = max(0, int(time.time()) - t)
    for unit, sec in (("y", 31536000), ("mo", 2592000), ("w", 604800), ("d", 86400), ("h", 3600), ("m", 60)):
        if d >= sec:
            return f"{d // sec}{unit} ago"
    return "just now"

# How recent, at a glance: fresh is green, today blue, this week gold, this month peach, older grey.
AGE_COLOURS = [(3600, 120, 108), (86400, 117, 110), (604800, 222, 179), (2592000, 216, 173), (None, 245, 241)]

def when(t, soft=False):
    """The 'ago' label coloured by age; soft is the quieter shade for detail rows."""
    d = max(0, int(time.time()) - t) if t else float("inf")
    _, bright, quiet = next(c for c in AGE_COLOURS if c[0] is None or d < c[0])
    return ago(t), fg(quiet if soft else bright)

def short(cfg, p):
    for r in cfg["paths"]:
        if p.startswith(r.rstrip(os.sep) + os.sep):
            rel = os.path.relpath(os.path.dirname(p), r)
            return "" if rel == "." else rel
    return os.path.dirname(p).replace(HOME, "~", 1)

MATCH = ESC + "4m" + fg(215)                 # matched letters while searching

def marked(text, positions, style):
    """Segments for text with the fuzzy-matched letters picked out."""
    if not positions:
        return [(text, style)]
    pos, out = set(positions), []
    for i, ch in enumerate(text):
        st = style + MATCH if i in pos else style
        if out and out[-1][1] == st:
            out[-1] = (out[-1][0] + ch, st)
        else:
            out.append((ch, st))
    return out


def build_items(cfg, repos, max_wt=0, cmds=None):
    """Repos get 1-9; letters are for typing a search. Esc (not an entry) leaves a plain shell.
    Up to max_wt worktrees per repository follow it as key-less items."""
    items = []
    for i, r in enumerate(repos):
        items.append(dict(kind="repo", key=str(i + 1) if i < 9 else "", repo=r, id=("path", r["path"]), hl=r.get("hl", ())))
        shown = r.get("worktrees", [])[:max_wt]
        for j, w in enumerate(shown):
            items.append(dict(kind="wt", key="", repo=w, id=("path", w["path"]), parent=("path", r["path"]),
                              last=j == len(shown) - 1, more=len(r["worktrees"]) - len(shown) if j == len(shown) - 1 else 0))
    n = min(len(repos), 9)
    for c in cfg["commands"] if cmds is None else cmds:
        n += 1
        items.append(dict(kind="cmd", key=str(n) if n <= 9 else "", cmd=c, id=("cmd", c["name"], c["run"], c["cwd"]), hl=c.get("hl", ())))
    return items


def fuzzy(query, text):
    """fzf-style subsequence match: (score, positions) or None. Rewards runs and word starts."""
    q, t = query.lower(), text.lower()
    if not q:
        return 0, ()
    best = None
    for start in [i for i, ch in enumerate(t) if ch == q[0]]:
        pos, i = [], start
        for ch in q:
            i = t.find(ch, i)
            if i < 0:
                break
            pos.append(i)
            i += 1
        if len(pos) < len(q):
            break                                      # later starts can't match either
        score = 0
        for n, p in enumerate(pos):
            score += 10
            if n and p == pos[n - 1] + 1:
                score += 8                             # consecutive letters
            if p == 0 or not t[p - 1].isalnum() or (text[p].isupper() and text[p - 1].islower()):
                score += 6                             # start of a word
        score -= (pos[-1] - pos[0] + 1 - len(pos))      # spread-out matches rank lower
        score -= pos[0] // 4
        if best is None or score > best[0]:
            best = (score, tuple(pos))
    return best

class Line:
    """One box row built from (text, style[, tag]) segments, with an optional right-aligned part.
    Tags mark clickable spans (e.g. an agent chip); render() reports where they ended up."""
    def __init__(self, left=(), right=(), item=None):
        self.left, self.right, self.item = list(left), list(right), item

    def width(self):
        return sum(width(s[0]) for s in self.left) + (1 + sum(width(s[0]) for s in self.right) if self.right else 0)

    def render(self, inner, bg):
        lw = sum(width(s[0]) for s in self.left)
        rw = sum(width(s[0]) for s in self.right)
        right = self.right if lw + rw + 1 <= inner or rw + 1 <= inner // 3 else []   # short right parts stay; left is cut
        room = inner - (rw + 1 if right else 0)
        out, used, spans = "", 0, []
        for seg in self.left:
            t, st = seg[0], seg[1]
            if used >= room:
                break
            t = fit(t, room - used).rstrip() if used + width(t) > room else t
            if len(seg) > 2:
                spans.append((used, used + width(t), seg[2]))
            out += st + t + RESET + bg
            used += width(t)
        out += " " * max(0, inner - used - (rw if right else 0))
        for seg in right:
            out += seg[1] + seg[0] + RESET + bg
        return out, spans

AGENT_COLORS = {"shell": 114, "claude": 209, "codex": 117, "cursor": 75, "opencode": 183, "pi": 221}
AGENT_ICONS = {"claude": "✻", "codex": "\uf121", "cursor": "\uf245", "opencode": "\uf44f", "pi": "π", "shell": "\uf489"}

class Cat:
    """A 14×4 tabby living in the header. It loops through a little routine forever: blinks,
    looks around, purrs with sparkles, sends a heart, naps, wakes with a start, chases a butterfly."""
    W, H = 14, 4
    CYCLE = 120                                      # ticks, 6 a second: a 20 s routine
    # True colour, so the cat stays vivid where a theme remaps the 256-colour palette.
    FUR, TAIL, EYE, NOSE, BEAN = (f"{ESC}38;2;{r};{g};{b}m" for r, g, b in
                                  ((255, 176, 92), (255, 128, 72), (120, 235, 140), (255, 110, 160), (255, 175, 205)))
    TAILS = [("  ,", " / ", "_/  "), ("  )", " | ", "__/ "), ("'  ", " \\ ", "__/ "), ("   ", "   ", "__) ")]
    FLICK = (0, 0, 1, 2, 2, 1, 0)

    def __init__(self):
        self.start = time.monotonic()
        self.pos = None
        self.last = ""

    @staticmethod
    def enabled():
        return os.getenv("DOTFILES_CAT", "1") != "0"

    def place(self, row, col, compact=False):
        self.pos = (row, col, compact) if self.enabled() else None
        self.last = ""
        return self.frame()

    def scene(self, t):
        """What the cat is doing at tick t: ears, eyes, gaze, tail pose, paws, sky [(col, text, colour)]."""
        t %= self.CYCLE
        ears, eyes, look, tail, paws, sky = "/\\_/\\", "o.o", 0, 0, '  (")(")', []
        flick = lambda s: self.FLICK[t - s] if 0 <= t - s < len(self.FLICK) else 0
        if t < 18:                                   # idle: blink, flick the tail
            eyes = "-.-" if t in (4, 15) else eyes
            tail = flick(8)
        elif t < 30:                                 # look around
            look = -1 if t < 23 else 0 if t < 25 else 1
            eyes = "-.-" if t == 24 else eyes
        elif t < 42:                                 # purr: ear twitch, happy eyes, sparkles
            ears = "/|_/\\" if t in (30, 31, 34) else ears
            if t >= 33:
                eyes = "^.^"
                stars = "·✦✧✦·"
                sky = [(1, stars[(t - 33) % 5], fg(221)), (6, stars[(t - 31) % 5], fg(183)),
                       (10, stars[(t - 35) % 5], fg(229))]
        elif t < 54:                                 # a heart floats up and away
            eyes = "^.^" if t < 50 else "o.o"
            k = t - 42
            sky = [(7 + k // 2, "♥" if k < 8 else "♡", fg(204))] if 7 + k // 2 < self.W else []
        elif t < 78:                                 # nap: loaf, z's drifting up
            eyes, tail = "-.-", 3                    # tail wrapped round the paws
            k = t - 54
            zs = [(8, "z", fg(110))] + ([(10, "Z", fg(111))] if k >= 8 else []) + ([(12, "z", fg(117))] if k >= 16 else [])
            sky = [(c + (k // 3) % 2 - 1 if i == (k // 4) % len(zs) else c, z, col) for i, (c, z, col) in enumerate(zs)]
        elif t < 84:                                 # wakes with a start
            eyes = "o.O" if t < 80 else "O.O" if t < 82 else "o.o"
            ears = "/|_/|" if 80 <= t < 82 else ears
            sky = [(9, "!", fg(203) + BOLD)] if 80 <= t < 82 else []
        elif t < 108:                                # a butterfly drifts by; eyes follow, then a swat
            k = t - 84
            x = 12 - k // 2
            if x >= 0:
                sky = [(x, "ʚɞ" if k % 4 < 2 else "}{", fg(177))]
                look = 1 if x > 8 else -1 if x < 4 else 0
            if 102 <= t < 106:
                eyes, paws = ">.<", '(")_(")_'
        else:                                        # settle: tail flick, blink, a twinkle
            tail = flick(109)
            eyes = "-.-" if t == 114 else eyes
            sky = [(2, "·✧·"[(t - 108) // 4], fg(229))] if t < 120 else []
        return ears, eyes, look, tail, paws, sky

    def eye_segs(self, eyes):
        return [(eyes[0], self.EYE), (eyes[1], self.NOSE), (eyes[2], self.EYE)]

    def frame(self):
        if not self.pos:
            return ""
        row, col, compact = self.pos
        tick = int((time.monotonic() - self.start) * 6)
        ears, eyes, look, tail_i, paws, sky = self.scene(tick)
        if compact:
            rows = [[("(=", self.FUR)] + self.eye_segs(eyes) + [("=)", self.FUR)]]
        else:
            tip, tail, base = self.TAILS[tail_i]
            gaze = {-1: ("", "  "), 0: (" ", " "), 1: ("  ", "")}[look]
            air = [[" ", ""] for _ in range(self.W)]
            for c, text, colour in sky:
                for j, ch in enumerate(text):
                    if 0 <= c + j < self.W:
                        air[c + j] = [ch, colour]
            rows = [[tuple(a) for a in air],
                    [("  " + ears + " ", self.FUR), (tip, self.TAIL)],
                    [(" (" + gaze[0], self.FUR)] + self.eye_segs(eyes) + [(gaze[1] + ") ", self.FUR), (tail, self.TAIL)],
                    [(ch, self.BEAN if ch == '"' else self.FUR) for ch in paws] + [(base, self.TAIL)]]
        art = ""
        for i, segs in enumerate(rows):
            used = sum(width(t) for t, _ in segs)
            art += f"{ESC}{row+i};{col}H" + "".join(c + t for t, c in segs) + RESET + " " * max(0, (0 if compact else self.W) - used)
        if art == self.last:
            return ""
        self.last = art
        return art

    def animating(self):
        return bool(self.pos)

class UI:
    def __init__(self, tty_f, cfg, repos, state):
        self.tty, self.cfg, self.all = tty_f, cfg, repos
        self.cat = Cat()
        self.limit = AUTO_MAX if cfg["count"] == "auto" else cfg["count"]
        self.query, self.cmds = "", cfg["commands"]
        self.repos = repos[: self.limit]
        self.items = build_items(cfg, self.repos)
        self.sel_id = (self.items[0]["id"] if self.items else None)
        self.hits = []                      # (row, col0, col1, action) for mouse clicks, 1-based screen cells
        names = [a["name"] for a in cfg["agents"]]
        saved = {"none": "shell"}.get(state.get("agent"), state.get("agent"))   # "none" was the old name
        default = 1 if len(names) > 1 else 0                                     # first real agent
        self.agent = names.index(saved) if saved in names else default

    def search(self, query):
        """Filter every found repository (not just the recent ones) and the commands, best match first."""
        self.query = query
        path = os.path.expanduser(query.strip())
        if not query.strip():
            self.repos, self.cmds = self.all[: self.limit], self.cfg["commands"]
        else:
            q = query.replace(" ", "")
            hits = []
            for rank, r in enumerate(self.all):
                name = os.path.basename(r["path"])
                m = fuzzy(q, name)
                if m is None:                          # also find it by its folder or a branch
                    others = [short(self.cfg, r["path"]) + "/" + name, r["branch"] or ""]
                    others += [os.path.basename(w["path"]) + " " + (w["branch"] or "") for w in r["worktrees"]]
                    scores = [s for s in (fuzzy(q, o) for o in others) if s]
                    m = (max(scores)[0] - 15, ()) if scores else None
                if m:
                    hits.append((-m[0], rank, dict(r, hl=m[1])))
            self.repos = [r for _, _, r in sorted(hits, key=lambda h: h[:2])][:AUTO_MAX]
            self.cmds = []
            for c in self.cfg["commands"]:
                m = fuzzy(q, c["name"])
                if m:
                    self.cmds.append(dict(c, hl=m[1]))
                elif not c["run"] and c["cwd"] == path:
                    self.cmds.append(c)
        self.items = build_items(self.cfg, self.repos, 0, self.cmds)
        self.sel_id = (self.items[0]["id"] if self.items else None)
        # Prefer an exact folder path over fuzzy matches in repository paths.
        if path:
            for item in self.items:
                cmd = item.get("cmd")
                if cmd and not cmd["run"] and cmd["cwd"] == path:
                    self.sel_id = item["id"]
                    break

    @property
    def sel(self):
        ids = [it["id"] for it in self.items]
        return ids.index(self.sel_id) if self.sel_id in ids else 0

    def move(self, d):
        if self.items:
            self.sel_id = self.items[(self.sel + d) % len(self.items)]["id"]

    def current(self):
        return self.items[self.sel] if self.items else None

    def ic(self, name):
        return ICON[name][0 if self.cfg["icons"] else 1]

    def kind_icon(self, kind):
        icon, color, plain = KIND.get(kind, KIND["git"])
        return (icon if self.cfg["icons"] else plain), fg(color)

    def item_lines(self, idx, it, detail, inner):
        """detail: 4 = recent commits and changed files, 3 = last commit, 2 = no commit row, 1 = single row."""
        sel = idx == self.sel
        b = BOLD if sel else ""
        head = [(("❯" if sel else " "), ACCENT), (" ", ""), (it["key"] or " ", ACCENT2), ("  ", "")]
        pad = [("       ", "")]                     # details sit 2 cells in from the icon
        if it["kind"] == "repo":
            r = it["repo"]
            icon, color = self.kind_icon(r["kind"])
            grp = short(self.cfg, r["path"])
            first = Line(head + [(icon, color), ("  ", "")] + marked(os.path.basename(r["path"]), it.get("hl"), BOLD + TEXT)
                         + ([("  " + grp, GREY)] if detail == 1 and grp else []),
                         [when(r["time"])], idx)
            if detail == 1:
                return [first]
            sync = (f" ↑{r['ahead']}" if r["ahead"] else "") + (f" ↓{r['behind']}" if r["behind"] else "")
            state = ([(self.ic("dirty") + f" {r['dirty']} changed", YELLOW)] if r["dirty"]
                     else [(self.ic("clean") + " clean", GREEN)])
            branch = pad + [(self.ic("branch") + " ", ACCENT), (r["branch"] or "?", ITALIC + ACCENT), (sync, ACCENT2)]
            together = Line(branch + [("  ", "")] + state, [(grp, GREY)] if grp else [], idx)
            if together.width() <= inner:
                lines = [first, together]
            else:                           # narrow screen: status and folder get their own row
                lines = [first, Line(branch, [], idx), Line(pad + state, [(grp, GREY)] if grp else [], idx)]
            if detail >= 4:
                for ts, subj in r["commits"]:
                    lines.append(Line(pad + [(self.ic("commit") + " ", GREY), (subj, DIM + GREY)], [when(ts, soft=True)], idx))
                for code, path in r["files"][:3]:
                    col = GREEN if code in ("A", "??") else fg(167) if "D" in code else YELLOW
                    lines.append(Line(pad + [(code.rjust(2) + " ", col), (path, GREY)], [], idx))
                if r["dirty"] > 3:
                    lines.append(Line(pad + [(f"+{r['dirty'] - 3} more files", DIM + GREY)], [], idx))
            elif detail >= 3 and r["subject"]:
                lines.append(Line(pad + [(self.ic("commit") + " ", GREY), (r["subject"], DIM + GREY)], [], idx))
            return lines
        if it["kind"] == "wt":
            w = it["repo"]
            branchy = "└" if it["last"] else "├"
            dirty = [("  " + self.ic("dirty") + f" {w['dirty']}", YELLOW)] if w["dirty"] else []
            more = [(f"+{it['more']} ", DIM + GREY)] if it["more"] else []    # worktrees left out for space
            return [Line([(("❯" if sel else " "), ACCENT), ("      ", ""), (branchy + " ", GREY),
                          (self.ic("worktree") + " ", ACCENT2), (os.path.basename(w["path"]), BOLD + TEXT),
                          ("  ", ""), (w["branch"] or "?", ITALIC + ACCENT)] + dirty,
                         more + [when(w["time"])], idx)]
        if it["kind"] == "cmd":
            c = it["cmd"]
            info = c.get("info")
            home = c["cwd"] == HOME and not c["run"]
            icon = self.ic("cmd" if c["run"] else "home" if home else "folder")
            first = Line(head + [(icon, fg(81) if home else ACCENT2), ("  ", "")] + marked(c["name"], it.get("hl"), BOLD + TEXT),
                         [when(info["time"])] if info and info["time"] else [], idx)
            if detail == 1:
                return [first]
            where = c["cwd"].replace(HOME, "~", 1)
            if c["run"]:
                lines = [first, Line(pad + [("$ ", ACCENT), (c["run"], ITALIC + ACCENT)], [(where, GREY)] if where else [], idx)]
            else:                           # same shape as a repository: where, what's in it, newest entries
                lines = [first]
                stats = [(self.ic("dir") + " ", ACCENT), (where, ITALIC + ACCENT)]
                if info:
                    stats += [("  ", ""), (plural(info["dirs"], "folder") + " · " + plural(info["files"], "file"), ACCENT2)]
                free = [(self.ic("disk") + " " + human(info["free"]) + " free", GREY)] if info and info["free"] is not None else []
                lines.append(Line(pad + stats, free, idx))
            if info and detail >= 3:
                for ts, name, isdir in info["recent"][: 3 if detail >= 4 else 1]:
                    lines.append(Line(pad + [(self.ic("dir" if isdir else "file") + " ", GREY), (name + ("/" if isdir else ""), DIM + GREY)],
                                      [when(ts, soft=True)], idx))
            return lines
        return []

    def agent_lines(self, inner):
        """The agent toggle: each agent has its own colour; the picked one is a filled pill.
        Chips wrap onto more rows when the screen is narrow."""
        icons = self.cfg["icons"]
        chips = []
        for i, a in enumerate(self.cfg["agents"]):
            icon = a.get("icon") or AGENT_ICONS.get(a["name"], ICON["agent"][0])
            col = AGENT_COLORS.get(a["name"], 146)
            # Nerd Font glyphs (private use area) draw past their cell, so they get an extra space.
            gap = "  " if any(0xE000 <= ord(ch) <= 0xF8FF or ord(ch) >= 0xF0000 for ch in icon) else " "
            tag = ("agent", i)
            if i == self.agent:
                pill = ESC + f"48;5;{col}m" + fg(234) + BOLD
                caps = ("", "") if icons else (" ", " ")
                chip = [(caps[0], fg(col), tag), ((f"{icon}{gap}" if icons else "") + a["name"], pill, tag), (caps[1], fg(col), tag)]
            else:                           # same width as the pill, so nothing shifts when you press tab
                chip = [(" ", "", tag)] + ([(f"{icon}{gap}", fg(col), tag)] if icons else [])
                chip += [(a["name"], GREY, tag), (" ", "", tag)]
            chips.append(chip)
        lead = [("  ", ""), ("open with", DIM + GREY), ("  ", "")]
        lines, cur = [], list(lead)
        for c in chips:
            if Line(cur + c).width() > inner and len(cur) > len(lead):
                lines.append(Line(cur))
                cur = [("  ", "")] + [(" " * width("open with  "), "")]
            cur += c + [(" ", "")]
        lines.append(Line(cur))
        return lines

    def search_rows(self, inner):
        """The type indicator: shown once you start typing."""
        if not self.query:
            return []
        n = len(self.repos) + len(self.cmds)
        icon = "\uf002 " if self.cfg["icons"] else "/ "
        bar = Line([("  ", ""), (" " + icon, CHIPBG + ACCENT), (self.query, CHIPBG + BOLD + TEXT), ("▏ ", CHIPBG + ACCENT)],
                   [(f"{n} match" + ("" if n == 1 else "es") if n else "no matches", YELLOW if not n else GREY)])
        return [[(0, inner, bar)], []]

    GAP = 3                                                # columns between cards

    def geometry(self, cols, most=3):
        """Box width and number of card columns (at most 'most'): wide screens can hold a grid."""
        n = max(1, len(self.repos) + len(self.cmds))
        ncol = max(1, min(most, n, (cols - 4 + self.GAP) // (54 + self.GAP)))
        if ncol == 1:
            return max(30, min(96, cols - 4)), 1, max(30, min(96, cols - 4))
        card = min(88, (cols - 4 - self.GAP * (ncol - 1)) // ncol)
        return card * ncol + self.GAP * (ncol - 1), ncol, card

    def layout(self, rows, inner, ncol, card, header=0):
        """Rows of cells (offset, width, Line); [] is a blank row. Picks the richest plan that fits.
        With count: auto, a big screen also shows more repositories (full grid rows first)."""
        budget = rows - 4                                  # borders + hint line
        total = len(self.repos)
        base = min(total, AUTO_BASE) if self.cfg["count"] == "auto" else total
        more = [n for n in range(total, base, -1) if (n + len(self.cmds)) % ncol == 0 or n == total]
        fewer = list(range(base - 1, 0, -1))               # tiny screens: drop repositories before overflowing
        # Worktrees count for more than commit subjects and spacing, so those go first.
        plans = [(4, True, 99), (4, True, 3)]
        plans += [(d, g, w) for d, g in ((3, True), (2, True), (2, False)) for w in (99, 3, 2, 1)]
        plans += [(d, g, 0) for d, g in ((3, True), (2, True), (3, False), (2, False), (1, True), (1, False))]
        rich = [p for p in plans if p[0] >= 3 and p[1]]    # extra repositories only while cards keep detail
        tries = [(n, p) for n in more for p in rich] + [(base, p) for p in plans] + [(n, plans[-1]) for n in fewer]
        full = lambda l: [(0, inner, l)]
        for plan, (n, (detail, gap, max_wt)) in enumerate(tries):
            self.plan = plan
            self.items = build_items(self.cfg, self.repos[:n], max_wt, self.cmds)
            if self.sel_id not in [it["id"] for it in self.items]:     # hidden: fall back to its repo, or the top
                parent = next((it.get("parent") for it in build_items(self.cfg, self.repos, 99)
                               if it["id"] == self.sel_id), None)
                self.sel_id = parent if parent in [it["id"] for it in self.items] else (self.items[0]["id"] if self.items else None)
            out = [[]] + [full(l) for l in self.agent_lines(inner)]
            out += [[]] * max(1, header - len(out))     # room for the cat, plus a blank row under it
            self.header_len = len(out)
            out += self.search_rows(inner)
            # repositories (each with its worktrees), then commands, as cards, ncol per row
            cards = []
            for idx, it in enumerate(self.items):
                if it["kind"] == "wt":
                    cards[-1] += self.item_lines(idx, it, detail, card)
                else:
                    cards.append(self.item_lines(idx, it, detail, card))
            for start in range(0, len(cards), ncol):
                group = cards[start:start + ncol]
                if start and (gap or ncol > 1):
                    out.append([])
                for r in range(max(len(c) for c in group)):
                    out.append([(k * (card + self.GAP), card, c[r] if r < len(c) else Line([], [], c[-1].item))
                                for k, c in enumerate(group)])
            out.append([])
            self.quality = (len(out) <= budget, min(n, base), detail, gap, max_wt)
            if len(out) <= budget:
                return out
        return out

    def columns(self, cols, rows):
        """Fill downwards first: the fewest columns that show as much as the widest grid would."""
        widest = self.geometry(cols)
        self.layout(rows, *widest)
        target = self.quality
        for most in range(1, widest[1]):
            geo = self.geometry(cols, most)
            self.layout(rows, *geo)
            if self.quality >= target:
                return geo
        return widest

    def draw(self):
        cols, rows = os.get_terminal_size(self.tty.fileno())
        inner, ncol, card = self.columns(cols, rows)
        # The cat gets its own rows beside the agent chips, unless that would cost the cards detail.
        roomy = Cat.enabled() and max(line.width() for line in self.agent_lines(inner)) + Cat.W + 2 <= inner
        grid = self.layout(rows, inner, ncol, card)
        if roomy:
            plain = self.plan
            with_cat = self.layout(rows, inner, ncol, card, Cat.H + 1)
            if self.plan == plain and len(with_cat) + 4 <= rows:
                grid = with_cat
            else:
                roomy = False
                grid = self.layout(rows, inner, ncol, card)
        if self.cfg["paths"] and self.cfg["count"] and not self.all:
            grid.insert(self.header_len, [(0, inner, Line([("  no git repositories found", DIM)]))])
        bar = GREY + "│" + RESET
        title = f" {self.cfg['title']} "
        out_lines = [GREY + "╭─" + RESET + ACCENT + BOLD + title + RESET + GREY + "─" * max(0, inner - 1 - width(title)) + "╮" + RESET]
        left = max(0, (cols - inner - 2) // 2)
        top = max(0, (rows - len(grid) - 4) // 2)
        x0 = left + 2                                      # first cell inside the box
        self.hits = []
        for cells in grid:
            row = top + len(out_lines) + 1
            text, used = "", 0
            for off, w, l in cells:
                text += " " * (off - used)
                if l is None:
                    text += " " * w
                else:
                    bg = SELBG if l.item is not None and l.item == self.sel else ""
                    t, spans = l.render(w - 2, bg)     # one cell of padding on each side
                    text += bg + " " + t + " " + RESET
                    if l.item is not None:
                        self.hits.append((row, x0 + off - (1 if off == 0 else 0), x0 + off + w - 1, ("item", l.item)))
                    for a, z, tag in spans:
                        self.hits.append((row, x0 + off + 1 + a, x0 + off + z, tag))
                used = off + w
            out_lines.append(bar + text + " " * (inner - used) + bar)
        out_lines.append(GREY + "╰" + "─" * inner + "╯" + RESET)
        pairs = ([("⏎", "open"), ("⌫", "edit"), ("esc", "clear"), ("←↑↓→", "move"), ("⇥", "agent")] if self.query else
                 [("type", "to search"), ("←↑↓→", "move"), ("⇥", "agent"), ("tap/⏎", "open"), ("esc", "shell")])
        while pairs and sum(width(k) + width(d) + 5 for k, d in pairs) - 2 > cols:
            pairs.pop()                                    # narrow screen: drop hints from the end
        keys = "  ".join(f" {k} " + " " + d for k, d in pairs)
        styled = "  ".join(f"{SELBG}{fg(222)}{BOLD} {k} {RESET} {GREY}{d}{RESET}" for k, d in pairs)
        out = [ESC + "2J" + ESC + "H"]
        out += [f"{ESC}{top + i + 1};{left + 1}H{l}" for i, l in enumerate(out_lines)]
        out.append(f"{ESC}{top + len(out_lines) + 2};{max(0, (cols - width(keys)) // 2) + 1}H{styled}")
        # Use the padding above and below the chips. Never displace an agent or a repo.
        self.cat.pos = None
        if inner + 2 <= cols and len(grid) + 4 <= rows:
            if roomy:
                out.append(self.cat.place(top + 2, x0 + inner - Cat.W - 1))
            elif width(title) + 14 <= inner:
                out.append(self.cat.place(top + 1, x0 + inner - 10, compact=True))
        self.tty.write("".join(out))
        self.tty.flush()

    def step(self, d):
        """Arrow keys move by screen position, so in the grid ←→ cross columns and ↑↓ cross rows."""
        box = {}
        for row, c0, c1, action in self.hits:
            if action[0] == "item":
                t, b, l, r = box.get(action[1], (row, row, c0, c1))
                box[action[1]] = (min(t, row), max(b, row), min(l, c0), max(r, c1))
        cur = box.get(self.sel)
        if cur is None:
            return self.move(-1 if d in ("up", "left") else 1)
        t, b, l, r = cur
        best = None
        for i, (t2, b2, l2, r2) in box.items():
            if i == self.sel:
                continue
            vlap = min(b, b2) >= max(t, t2)            # share a row
            hlap = min(r, r2) >= max(l, l2)            # share a column
            if d == "down" and t2 > b:
                score = (not hlap, t2 - b, abs(l2 - l))
            elif d == "up" and b2 < t:
                score = (not hlap, t - b2, abs(l2 - l))
            elif d == "right" and l2 > r:
                score = (not vlap, l2 - r, abs(t2 - t))
            elif d == "left" and r2 < l:
                score = (not vlap, l - r2, abs(t2 - t))
            else:
                continue
            if best is None or score < best[0]:
                best = (score, i)
        if best and (best[0][0] is False or d in ("up", "down")):
            self.sel_id = self.items[best[1]]["id"]
        elif d in ("up", "down"):
            self.move(-1 if d == "up" else 1)    # wrap around
        elif best is None:                        # single column: ←→ step like ↑↓
            self.move(-1 if d == "left" else 1)

    def hit(self, x, y):
        for row, c0, c1, action in self.hits:
            if row == y and c0 <= x <= c1 and action[0] == "agent":
                return action
        for row, c0, c1, action in self.hits:
            if row == y and c0 <= x <= c1:
                return action
        return None

MOUSE_ON = ESC + "?1003h" + ESC + "?1006h"            # report clicks and movement, SGR coordinates
MOUSE_OFF = ESC + "?1006l" + ESC + "?1003l"

def debug(*args):
    """START_MENU_DEBUG=/path/to/file logs raw input there, for diagnosing terminals."""
    path = os.environ.get("START_MENU_DEBUG")
    if path:
        with open(path, "a") as f:
            f.write(" ".join(map(repr, args)) + "\n")


def read_key(fd):
    b = os.read(fd, 1)
    if b == b"\x1b":
        seq = b""
        # A lone ESC is the escape key; after "[" or "O" wait longer, since a mouse report can
        # arrive in pieces over a remote link, and a cut-off one would be read as keystrokes.
        while select.select([fd], [], [], 0.5 if seq[:1] in (b"[", b"O") else 0.05)[0]:
            seq += os.read(fd, 1)
            if seq[:1] not in (b"[", b"O"):
                break
            if len(seq) > 1 and 0x40 <= seq[-1] <= 0x7E:     # final byte of the sequence
                break
        debug("key", seq)
        m = re.fullmatch(rb"\[<(\d+);(\d+);(\d+)([Mm])", seq)
        if m:                                           # SGR mouse: button;x;y, M = press, m = release
            return ("mouse", int(m.group(1)), int(m.group(2)), int(m.group(3)), m.group(4) == b"M")
        return {b"[A": "up", b"OA": "up", b"[B": "down", b"OB": "down",
                b"[C": "right", b"OC": "right", b"[D": "left", b"OD": "left", b"[Z": "backtab"}.get(seq, "esc" if not seq else "")
    debug("key", b)
    return {b"\r": "enter", b"\n": "enter", b"\x03": "quit", b"\x04": "quit", b"\x7f": "backspace",
            b"\x08": "backspace", b"\x15": "clear"}.get(b, b.decode(errors="ignore"))

@contextmanager
def screen(mouse=False):
    try:
        tty_f = open(os.open("/dev/tty", os.O_RDWR | os.O_NOCTTY), "w", encoding="utf-8")
    except OSError:
        yield None
        return
    fd = tty_f.fileno()
    old = termios.tcgetattr(fd)
    resize = signal.getsignal(signal.SIGWINCH)
    try:
        tty.setcbreak(fd, termios.TCSANOW)
        mode = termios.tcgetattr(fd)
        mode[3] &= ~(termios.ECHO | termios.ICANON | termios.ISIG)
        termios.tcsetattr(fd, termios.TCSANOW, mode)
        tty_f.write(ESC + "?1049h" + ESC + "?25l" + (MOUSE_ON if mouse else "") + ESC + "2J")
        tty_f.flush()
        yield tty_f
    finally:
        signal.signal(signal.SIGWINCH, resize)
        termios.tcsetattr(fd, termios.TCSADRAIN, old)
        tty_f.write((MOUSE_OFF if mouse else "") + ESC + "?25h" + ESC + "?1049l")
        tty_f.close()

def run_menu(cfg):
    choice = None
    state = load_state()
    with screen(mouse=True) as tty_f:
        if tty_f is None:
            return None
        fd = tty_f.fileno()
        for c in cfg["commands"]:
            c["info"] = folder_info(c["cwd"]) if c["cwd"] else None
        ui = UI(tty_f, cfg, load_repos(cfg), state)
        signal.signal(signal.SIGWINCH, lambda *_: ui.draw())
        n_agents = len(cfg["agents"])
        redraw = True
        while True:
            if redraw:
                ui.draw()
            while ui.cat.animating() and not select.select([fd], [], [], 1/6)[0]:
                frame = ui.cat.frame()
                if frame:
                    tty_f.write(frame)
                    tty_f.flush()
            redraw = True
            try:
                k = read_key(fd)
            except InterruptedError:
                continue
            if isinstance(k, tuple):                    # mouse
                _, btn, x, y, press = k
                if btn & 32:                            # movement: hovering highlights the entry
                    action = ui.hit(x, y)
                    if not (action and action[0] == "item" and action[1] != ui.sel):
                        redraw = False
                        continue
                    ui.sel_id = ui.items[action[1]]["id"]
                elif btn in (64, 65):                   # wheel
                    ui.move(1 if btn == 65 else -1)
                elif press and btn & 3 == 0:            # left click / tap
                    action = ui.hit(x, y)
                    debug("tap", x, y, action)
                    if action and action[0] == "agent":
                        ui.agent = action[1]
                    elif action and action[0] == "item":
                        choice = ui.items[action[1]]
                        break
            elif k in ("up", "down", "left", "right"):
                ui.step(k)
            elif k == "backtab":
                ui.agent = (ui.agent - 1) % n_agents
            elif k == "\t":
                ui.agent = (ui.agent + 1) % n_agents
            elif k == "enter":
                choice = ui.current()
                break
            elif k == "esc" and ui.query:
                ui.search("")
            elif k in ("esc", "quit"):
                break
            elif k == "backspace":
                ui.search(ui.query[:-1])
            elif k == "clear":
                ui.search("")
            elif not ui.query and k in (keymap := {it["key"]: it for it in ui.items if it["key"]}):
                choice = keymap[k]                      # 1-9 pick directly until you start typing
                break
            elif len(k) == 1 and k.isprintable() and (ui.query or k != " "):
                ui.search(ui.query + k)
    agent = cfg["agents"][ui.agent]["name"]
    if state.get("agent") != agent:
        state["agent"] = agent
        save_state(state)
    if not choice:
        return None
    agent_run = cfg["agents"][ui.agent]["run"]
    if choice["kind"] in ("repo", "wt"):
        return choice["repo"]["path"], agent_run
    return choice["cmd"]["cwd"], choice["cmd"]["run"] or agent_run

# ── dotfiles update offer ────────────────────────────────────────────────────
def duration(seconds):
    for suffix, unit in (("d", 86400), ("h", 3600), ("m", 60)):
        if seconds and seconds % unit == 0:
            return f"{seconds // unit}{suffix}"
    return f"{seconds}s"

def offer_card(size, cat, commits, count, snooze, preview):
    cols, rows = size
    inner = min(78, cols - 4)
    room = inner - 6
    label = " dotfiles " + ("· preview " if preview else "")
    border = GREY + "│" + RESET
    lines = [GREY + "╭─" + ACCENT + BOLD + label + RESET + GREY + "─" * (inner - width(label) - 1) + "╮" + RESET]

    def row(*parts):
        lines.append(border + "   " + Line(parts).render(room, "")[0] + "   " + border)

    row()
    row(("Update available", BOLD + TEXT))
    row((f"{count} new commit" + ("" if count == 1 else "s"), ACCENT2), (" on main", GREY))
    row()
    # Keep the newest subject readable, with a hanging indent on its second line.
    budget = rows - 11
    for i, commit in enumerate(commits):
        if budget <= 0:
            break
        sha, _, subject = commit.partition(" ")
        prefix = sha + "  "
        limit = room - width(prefix)
        if width(subject) > limit and budget > len(commits) - i:
            head = fit(subject, limit).rstrip()[:-1].rstrip()
            head = head.rpartition(" ")[0] or head
            row((prefix, YELLOW), (head, TEXT))
            prefix, subject = " " * width(prefix), subject[len(head):].lstrip()
            budget -= 1
        row((prefix, YELLOW), (subject, TEXT))
        budget -= 1
    row()
    row((" Y ", CHIPBG + BOLD + TEXT), (" Pull & install   ", TEXT),
        (" N ", SELBG + BOLD + TEXT), (f" Snooze {duration(snooze)}", TEXT))
    row()
    lines.append(GREY + "╰" + "─" * inner + "╯" + RESET)
    top, left = (rows - len(lines) - 2) // 2 + 1, (cols - inner - 2) // 2 + 1
    card = ESC + "2J" + "".join(f"{ESC}{top+i};{left}H{s}" for i, s in enumerate(lines))
    card += cat.place(top + 1, left + inner - 14)
    return card, f"{ESC}{top+len(lines)+1};{left+1}H"

def update_offer(count, snooze, preview):
    # Git supplies the log, never terminal control sequences.
    commits = ["".join(c if c.isprintable() else " " for c in line.rstrip()) for line in sys.stdin]
    with screen() as out:
        if out is None:
            return None
        fd, cat = out.fileno(), Cat()
        deadline = time.monotonic() + 10
        size = seconds = None
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return "later"
            current = os.get_terminal_size(fd)
            if current.columns < 48 or current.lines < 12:
                # Start small panes in plain Zsh. Resizing mustn't restart the timer.
                return None if size is None else "later"
            if size != current:
                size, seconds = current, None
                card, footer = offer_card(size, cat, commits, count, snooze, preview)
                out.write(card)
            else:
                out.write(cat.frame())
            if seconds != int(remaining) + 1:
                seconds = int(remaining) + 1
                hint = "Preview only" if preview else "Esc · ask next shell"
                meter = ACCENT + "━" * seconds + GREY + "─" * (10 - seconds)
                out.write(f"{footer}{meter}  {TEXT}{seconds:2}s   {GREY}{hint}{RESET}")
            out.flush()
            if select.select([fd], [], [], min(remaining, 1/6))[0]:
                key = read_key(fd)
                if key in ("y", "Y"):
                    return "y"
                if key in ("n", "N", "enter"):
                    return "n"
                return "later"

# ── auto-open check ──────────────────────────────────────────────────────────
def should_open():
    """In Rex, open only in the first pane of a tab (new tabs and sessions, not splits)."""
    block = os.environ.get("REX_BLOCK")
    if not block:
        return True
    for attempt in range(5):
        try:
            out = subprocess.run(["rex", "block", "ls", "--json"], stdin=subprocess.DEVNULL,
                                 capture_output=True, text=True, timeout=8).stdout
            blocks = json.loads(out).get("blocks", [])
        except Exception:
            return False
        if len(blocks) == 1:        # a brand-new session (its tab may not be placed yet)
            return True
        mine = next((b for b in blocks if b.get("block_id") == block), None)
        if mine and mine.get("window_id"):
            return sum(1 for b in blocks if b.get("window_id") == mine["window_id"]) == 1
        time.sleep(0.2)             # not listed or placed yet
    return False

def main(argv):
    if argv[:1] == ["--update-offer"]:
        answer = update_offer(int(argv[1]), int(argv[2]), "--preview" in argv)
        if answer is None:
            return 2
        print(answer)
        return 0
    if not os.path.isfile(CONFIG):
        if "--should-open" not in argv:
            print(f"start-menu: no config at {CONFIG}", file=sys.stderr)
        return 1
    if "--should-open" in argv:
        return 0 if should_open() else 1
    try:
        cfg = load_config()
    except ConfigError as e:
        print(f"start-menu: {e}", file=sys.stderr)
        return 2
    picked = run_menu(cfg)
    if not picked:
        return 1
    print(picked[0])
    print(picked[1])
    # Opened automatically in a new tab: close it once the agent or command exits.
    if "--auto" in argv and picked[1] and cfg["close"]:
        print("close")
    return 0

if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
