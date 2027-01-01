"""Start menu: recent repositories, agent sessions and your own entries for new shells.

  start_menu list           what the menu shows, from the last scan (JSON)
  start_menu scan           the same after a fresh scan, which it caches
  start_menu pick [--auto]  the choice as JSON on stdin; remembers it and prints lines:
                            the folder, the command to run there and "close" when the
                            shell should exit after it (--auto, see close_on_exit)

The Rex viewer (plugins/start_menu) runs these. The terminal menu for shells outside Rex
(shell/start-menu.py) imports the same functions. Settings: the menu section of config.yaml (config.example.yaml).
"""
from concurrent.futures import ThreadPoolExecutor
import glob
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time

from . import settings
from .settings import ConfigError, parse_yaml

HOME = os.path.expanduser("~")
DOTFILES = settings.DOTFILES
CONFIG = settings.path()

# ── config ───────────────────────────────────────────────────────────────────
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

# Names for the colors of items: the 256-colour numbers the repositories' icons use.
COLORS = {"red": 167, "orange": 209, "yellow": 185, "green": 114, "teal": 80, "cyan": 80, "blue": 75,
          "purple": 141, "magenta": 176, "pink": 211, "gray": 245, "grey": 245}
# Icon names an entry can use: the Nerd Font glyph and a plain marker. The Rex viewer knows them too.
ICON_NAMES = {
    "home": ("\uf015", "~"), "folder": ("\uf07b", "/"), "folder_open": ("\uf07c", "/"), "file": ("\uf016", "-"),
    "run": ("\uf04b", ">"), "process": ("\uf489", ">"), "link": ("\uf0c1", "@"), "pin": ("\uf08d", "*"),
    "history": ("\uf1da", "h"), "time": ("\uf017", "t"), "search": ("\uf002", "/"), "refresh": ("\uf021", "r"),
    "git": ("\uf1d3", "G"), "branch": ("\ue725", "Y"), "repo": ("\uf401", "R"), "github": ("\uf09b", "G"),
    "gitlab": ("\uf296", "L"), "worktree": ("\uf1bb", "W"), "issue": ("\uf41b", "I"), "review": ("\uf407", "P"),
    "host": ("\uf233", "@"), "local": ("\uf109", "~"), "remote": ("\uf233", "@"), "storage": ("\uf0a0", "B"),
    "port": ("\uf1e6", ":"), "info": ("\uf05a", "i"), "warning": ("\uf071", "!"), "success": ("\uf00c", "+"),
    "error": ("\uf057", "x"), "help": ("\uf059", "?"), "rocket": ("\uf135", "^"), "claude": ("\uf069", "*"),
    "codex": ("\uf121", "C"), "opencode": ("\uf1b2", "O"), "cursor": ("\uf245", ">"), "shell": ("\uf489", ">"),
    "agent": ("\uf007", "@"), "pi": ("\u03c0", "p"),
}
# Agents are drawn by their program, as everywhere in Rex (ui.program_kind): claude-max that runs claude
# shows the claude icon. The glyphs are the toolkit's registry (lib/ui/theme.lua) and a test keeps them equal.
PROGRAM_ALIASES = {"cursor-agent": "cursor", "claude-code": "claude", "codex-cli": "codex"}

def program_of(run, name=""):
    words = str(run or "").split()
    program = os.path.basename(words[0]).lower() if words else name
    return PROGRAM_ALIASES.get(program, program) or "shell"

POSITIONS = ("top", "bottom")
SHORTCUTS = "Shortcuts"

def menu_section():
    """The menu: part of config.yaml, or FileNotFoundError while there is none (the menu is opt-in)."""
    if not os.path.exists(CONFIG):
        raise FileNotFoundError(CONFIG)
    data = settings.load()
    if "menu" not in data:
        raise FileNotFoundError(CONFIG)
    menu = data["menu"] if data["menu"] is not None else {}
    if not isinstance(menu, dict):
        raise ConfigError(f"{CONFIG}: 'menu' must be a mapping")
    return menu

def parse_item(c, where):
    if isinstance(c, str):
        c = {"name": c, "run": c}
    if not isinstance(c, dict) or not (c.get("run") or c.get("cwd")):
        raise ConfigError(f"{CONFIG}: {where} needs a 'run' or 'cwd' value")
    cwd = expand(c["cwd"]) if c.get("cwd") else ""
    color = c.get("color")
    if color is not None:
        color = COLORS.get(str(color).lower()) if not isinstance(color, int) else color
        if color is None or not 0 <= color <= 255:
            raise ConfigError(f"{CONFIG}: {where}.color must be one of {', '.join(COLORS)} or 0-255")
    return {"name": str(c.get("name") or c.get("run") or c["cwd"]), "run": str(c.get("run") or ""), "cwd": cwd,
            "key": str(c.get("key") or "")[:1], "description": clean(c.get("description"), 160),
            "icon": str(c.get("icon") or "")[:8], "color": color, "tag": clean(c.get("tag"), 12)}

def parse_groups(cfg):
    """Groups of the menu's own entries: menu.groups, and menu.items as the group "Shortcuts".
    Home and the dotfiles are always listed, so an entry that only opens them is dropped."""
    groups = []
    loose = as_list(cfg.get("items", cfg.get("commands")))        # "commands" is the older name
    for i, g in enumerate(([{"title": SHORTCUTS, "items": loose}] if loose else []) + as_list(cfg.get("groups"))):
        where = f"groups[{i}]" if i >= (1 if loose else 0) else "items"
        if not isinstance(g, dict):
            raise ConfigError(f"{CONFIG}: {where} must be a mapping with a title and items")
        position = str(g.get("position") or "top")
        if position not in POSITIONS:
            raise ConfigError(f"{CONFIG}: {where}.position must be top or bottom")
        items = []
        for j, c in enumerate(as_list(g.get("items"))):
            item = parse_item(c, f"{where}.items[{j}]")
            if not item["run"] and os.path.realpath(item["cwd"]) in (os.path.realpath(HOME), DOTFILES):
                continue
            items.append(item)
        if items:
            groups.append({"title": str(g.get("title") or SHORTCUTS), "icon": str(g.get("icon") or "")[:8],
                           "position": position, "items": items})
    return groups

def load_config():
    cfg = menu_section()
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
    groups = parse_groups(cfg)
    # Agents: "shell" (just cd) first, then the configured list (or the defaults), keeping installed ones.
    agents = []
    for i, a in enumerate(as_list(cfg.get("agents")) or [{"name": n, "run": r} for n, r in DEFAULT_AGENTS]):
        if isinstance(a, str):
            a = {"name": a.split()[0], "run": a}
        if not isinstance(a, dict) or not a.get("run"):
            raise ConfigError(f"{CONFIG}: agents[{i}] needs a 'run' value")
        if installed(str(a["run"])):
            agents.append({"name": str(a.get("name") or a["run"]), "run": str(a["run"]),
                           "program": program_of(a.get("program") or a["run"]), "resume": str(a.get("resume") or "")})
    legacy = repos.get("command")         # older configs: repositories.command
    if legacy and not any(a["run"] == legacy for a in agents):
        agents.insert(0, {"name": str(legacy).split()[0], "run": str(legacy), "program": program_of(legacy)})
    agents.insert(0, {"name": "shell", "run": "", "program": "shell"})
    sessions, hide = cfg.get("sessions", "auto"), []
    if isinstance(sessions, dict):
        try:
            hide = [re.compile(str(h)) for h in as_list(sessions.get("hide"))]
        except re.error as e:
            raise ConfigError(f"{CONFIG}: sessions.hide: {e}")
        sessions = sessions.get("count", "auto")
    sessions = 0 if sessions is False else "auto" if sessions is None or sessions is True else sessions
    if sessions != "auto" and (not isinstance(sessions, int) or sessions < 0):
        raise ConfigError(f"{CONFIG}: sessions must be 'auto', false or a whole number")
    # Session stores are read for agents in the toggle that run claude or codex; resuming uses that entry.
    session_agents = {}
    for a in agents:
        exe = os.path.basename(a["run"].split()[0]) if a["run"] else ""
        if exe in RESUME:
            session_agents.setdefault(exe, a)
    return {
        "title": str(cfg.get("title") or "start"),
        "close": cfg.get("close_on_exit", True) is not False,
        "icons": cfg.get("icons", True) is not False,
        "paths": [expand(p) for p in as_list(repos.get("paths"))],
        "count": count if count == "auto" else min(AUTO_MAX, count),
        "depth": depth,
        "exclude": set(str(x) for x in as_list(repos.get("exclude", ["node_modules"]))),
        "agents": agents,
        "pinned": [{"name": "Home", "run": "", "cwd": HOME, "key": "", "description": "", "icon": "", "color": None,
                    "tag": "", "pinned": True}],
        "groups": groups,
        "sessions": sessions if sessions == "auto" else min(9, sessions),
        "session_agents": session_agents,
        "hide": hide,
    }

def load_state():
    try:
        with open(STATE, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}

def save_state(state):
    """Why it could not be saved, or ''."""
    try:
        os.makedirs(os.path.dirname(STATE), exist_ok=True)
        tmp = STATE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(state, f)
        os.replace(tmp, STATE)
    except OSError as e:
        return e.strerror or str(e)
    return ""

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

    def has(*xs):
        return any(x in names for x in xs)

    def ext(*es):
        return any(n.endswith(es) for n in names)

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
        m = re.search(r"ahead (\d+)", head)
        ahead = int(m.group(1)) if m else 0
        m = re.search(r"behind (\d+)", head)
        behind = int(m.group(1)) if m else 0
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
    """The dotfiles and the configured repositories, each with its other worktrees (newest first)
    under 'worktrees'. Checkouts that share a git directory are grouped under the main one."""
    found = find_repos(cfg) if cfg["count"] else []
    if os.path.exists(os.path.join(DOTFILES, ".git")):
        found.append(DOTFILES)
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

# ── agent sessions ───────────────────────────────────────────────────────────
# Recent interactive Claude Code and Codex sessions, read from their own stores (tails only:
# session logs grow large) and resumed with the agent that wrote them.
CLAUDE_DIR = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(HOME, ".claude")
CODEX_DIR = os.environ.get("CODEX_HOME") or os.path.join(HOME, ".codex")
RESUME = {"claude": "{run} --resume {id}", "codex": "{exe} resume {args}{id}"}
SESS_BASE, SESS_MAX, SESS_POOL = 3, 6, 40     # sessions: auto shows 3, more when there's room

def clean(s, n=200):
    """One printable line: session files are data, never terminal control sequences."""
    return "".join(c for c in " ".join(str(s or "").split()) if c.isprintable())[:n]

def read_edge(path, size, tail=True):
    """Whole lines from the last (newest first) or first size bytes of a file."""
    try:
        with open(path, "rb") as f:
            end = f.seek(0, 2)
            f.seek(max(0, end - size) if tail else 0)
            data = f.read(size)
    except OSError:
        return []
    lines = data.split(b"\n")
    if end > size:
        lines = lines[1:] if tail else lines[:-1]
    return lines[::-1] if tail else lines

def jload(raw):
    try:
        d = json.loads(raw)
    except ValueError:
        return None
    return d if isinstance(d, dict) else None

def prompt_text(content):
    """A typed prompt; tool results, command echoes and system notes don't count."""
    if isinstance(content, list):
        content = " ".join(c.get("text", "") for c in content if isinstance(c, dict) and c.get("type") in ("text", "input_text"))
    text = content.strip() if isinstance(content, str) else ""
    text = re.sub(r"</?pasted_content[^>]*>", "", text).strip()     # pasted text is still the prompt
    return "" if not text or text.startswith(("<", "[Request interrupted")) else clean(text)

def claude_session(path):
    info = {}
    def scan(lines):
        for raw in lines:
            if b'-title"' in raw:
                d = jload(raw) or {}
                if d.get("type") == "custom-title":
                    info.setdefault("custom", d.get("customTitle") or d.get("title"))
                elif d.get("type") == "ai-title":
                    info.setdefault("ai", d.get("aiTitle"))
            elif b'"cwd"' in raw and ("cwd" not in info or "prompt" not in info) and len(raw) < 1 << 20:
                d = jload(raw) or {}
                if d.get("cwd") and "cwd" not in info:
                    info.update(cwd=d["cwd"], branch=d.get("gitBranch") or "", entry=d.get("entrypoint") or "")
                if ("prompt" not in info and d.get("type") == "user"
                        and not (d.get("isMeta") or d.get("isVirtual") or d.get("isSidechain"))):
                    text = prompt_text((d.get("message") or {}).get("content"))
                    if text:
                        info["prompt"] = text
    scan(read_edge(path, 1 << 18))
    if not ((info.get("custom") or info.get("ai")) and "cwd" in info and "prompt" in info):
        scan(read_edge(path, 1 << 22))         # big tool output can push them further back
    last = info.pop("prompt", "")
    scan(read_edge(path, 1 << 20, tail=False))   # the opening prompt (and cwd, if still missing)
    first = info.get("prompt", "")
    if not info.get("cwd") or info.get("entry") == "sdk-cli":     # claude -p runs aren't conversations
        return None
    branch = "" if info.get("branch") == "HEAD" else info.get("branch", "")
    return dict(agent="claude", id=os.path.basename(path)[:-6], cwd=info["cwd"], branch=branch,
                title=clean(info.get("custom") or info.get("ai") or last or first, 120), prompt=last or first, first=first)

def codex_session(path):
    try:
        with open(path, "rb") as f:
            meta = (jload(f.readline(1 << 20)) or {}).get("payload") or {}
    except OSError:
        return None
    if meta.get("source") not in ("cli", "vscode") or not meta.get("cwd"):    # skip exec runs and subagents
        return None
    def user_prompt(lines):
        for raw in lines:
            if b'"user"' in raw and len(raw) < 1 << 20:
                p = (jload(raw) or {}).get("payload") or {}
                if p.get("type") == "user_message":
                    text = prompt_text(p.get("message"))
                elif p.get("type") == "message" and p.get("role") == "user":
                    text = prompt_text(p.get("content"))
                else:
                    continue
                if text and not text.startswith("# AGENTS.md"):    # injected instructions aren't prompts
                    return text
        return ""
    prompt, first = user_prompt(read_edge(path, 1 << 18)), user_prompt(read_edge(path, 1 << 18, tail=False))
    git_info = meta.get("git") if isinstance(meta.get("git"), dict) else {}
    return dict(agent="codex", id=str(meta.get("id") or meta.get("session_id") or ""), cwd=meta["cwd"],
                branch=str(git_info.get("branch") or ""), title=(prompt or first)[:120], prompt=prompt or first, first=first)

def load_sessions(cfg, known=None):
    """Recent sessions newest first, plus per-file results for the cache. known: the cached
    results, reused while a file keeps its size and mtime."""
    kinds = cfg["session_agents"]
    if not cfg["sessions"] or not kinds:
        return [], {}
    known, files = known or {}, []
    globs = {"claude": os.path.join(CLAUDE_DIR, "projects", "*", "*.jsonl"),
             "codex": os.path.join(CODEX_DIR, "sessions", "*", "*", "*", "rollout-*.jsonl")}
    for kind in kinds:
        for p in glob.glob(globs[kind]):
            try:
                st = os.stat(p)
            except OSError:
                continue
            files.append((int(st.st_mtime), st.st_size, p, kind))
    files.sort(reverse=True)
    files = files[: SESS_POOL * 3]
    parse = {"claude": claude_session, "codex": codex_session}
    def one(f):
        t, size, p, kind = f
        old = known.get(p)
        if old and old["m"] == t and old["s"] == size:
            return p, old
        return p, {"m": t, "s": size, "e": parse[kind](p)}
    with ThreadPoolExecutor(max_workers=8) as ex:
        results = dict(ex.map(one, files))
    names = {}
    if "codex" in kinds:                    # thread names Codex gave its sessions (latest wins)
        for raw in read_edge(os.path.join(CODEX_DIR, "session_index.jsonl"), 1 << 21):
            d = jload(raw) or {}
            if d.get("id") and d.get("thread_name"):
                names.setdefault(d["id"], clean(d["thread_name"], 120))
    sessions = []
    for p, r in results.items():
        e = r["e"]
        if e and any(h.search(e.get("first") or e["prompt"]) for h in cfg["hide"]):
            continue                        # e.g. agents another agent started for a subtask
        if e and e["id"] and os.path.isdir(e["cwd"]):
            e = dict(e, time=r["m"], title=names.get(e["id"]) or e["title"] or "untitled session")
            sessions.append(e)
    sessions.sort(key=lambda s: s["time"], reverse=True)
    return sessions[:SESS_POOL], results

def mark_live(sessions):
    """Flag Claude sessions whose process is still running."""
    live = set()
    for p in glob.glob(os.path.join(CLAUDE_DIR, "sessions", "*.json")):
        try:
            with open(p, encoding="utf-8") as f:
                d = json.load(f)
            os.kill(int(d["pid"]), 0)
        except PermissionError:
            pass
        except (OSError, ValueError, KeyError, TypeError):
            continue
        live.add(d.get("sessionId"))
    for s in sessions:
        s["live"] = s["agent"] == "claude" and s["id"] in live

def resume_cmd(cfg, s):
    a = cfg["session_agents"].get(s["agent"]) or {"run": s["agent"], "resume": ""}
    exe, _, args = a["run"].partition(" ")
    return (a.get("resume") or RESUME[s["agent"]]).format(run=a["run"], exe=exe, args=args + " " if args else "",
                                                          id=shlex.quote(s["id"]))

def blend(repos, sessions, state):
    """Put the dotfiles first and order the rest by the newest of: a change in git, an agent
    session there, or opening it here."""
    opened = state.get("opened") or {}
    for r in repos:
        paths = [r["path"]] + [w["path"] for w in r["worktrees"]]
        r["pinned"] = DOTFILES in paths
        s = next((s for s in sessions if any(s["cwd"] == p or s["cwd"].startswith(p + os.sep) for p in paths)), None)
        r["session"] = {"agent": s["agent"], "time": s["time"]} if s else None
        r["rank"] = max([r["latest"], s["time"] if s else 0] + [int(opened.get(p, 0)) for p in paths])
    repos.sort(key=lambda r: (r["pinned"], r["rank"]), reverse=True)

# ── cache ────────────────────────────────────────────────────────────────────
# The last scan is drawn at once and refreshed in the background, so big trees open instantly.
CACHE = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.join(HOME, ".cache"), "start-menu", "cache.json")
CACHE_VERSION = 7

def cache_key(cfg):
    return [CACHE_VERSION, DOTFILES, cfg["paths"], cfg["depth"], sorted(cfg["exclude"]), bool(cfg["count"]),
            bool(cfg["sessions"]), sorted(cfg["session_agents"]), [h.pattern for h in cfg["hide"]]]

def load_cache(cfg):
    try:
        with open(CACHE, encoding="utf-8") as f:
            cache = json.load(f)
    except (OSError, ValueError):
        return None
    return cache if isinstance(cache, dict) and cache.get("key") == cache_key(cfg) else None

def save_cache(cfg, repos, sessions, files):
    try:
        os.makedirs(os.path.dirname(CACHE), exist_ok=True)
        tmp = f"{CACHE}.{os.getpid()}.tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"key": cache_key(cfg), "repos": repos, "sessions": sessions, "files": files}, f)
        os.replace(tmp, CACHE)
    except (OSError, TypeError, ValueError):
        pass

def gather(cfg, cache=None):
    """Scan repositories and sessions side by side."""
    with ThreadPoolExecutor(max_workers=2) as ex:
        repos = ex.submit(load_repos, cfg)
        sessions = ex.submit(load_sessions, cfg, (cache or {}).get("files"))
        return (repos.result(),) + sessions.result()

# ── folders ──────────────────────────────────────────────────────────────────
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

def short(cfg, p):
    for r in cfg["paths"]:
        if p.startswith(r.rstrip(os.sep) + os.sep):
            rel = os.path.relpath(os.path.dirname(p), r)
            return "" if rel == "." else rel
    return os.path.dirname(p).replace(HOME, "~", 1)


# ── choosing ─────────────────────────────────────────────────────────────────
def pick(cfg, state, agent, choice):
    """Remember the agent, also for the opened repository or folder. choice is None (just leave) or
    has a kind: repo (path, and repo: the main checkout of a worktree), session (agent, id, cwd)
    or cmd (cwd, run). Returns (folder, command) or None."""
    if choice and "\n" in choice.get("path", choice.get("cwd", "")):
        raise ConfigError("The folder's name has a line break, so the shell can't open it")
    changed = state.get("agent") != agent
    state["agent"] = agent
    run = next((a["run"] for a in cfg["agents"] if a["name"] == agent), "")
    if not choice:
        picked = None
    elif choice["kind"] == "repo":
        picked = choice["path"], run
        opened = state.get("opened") if isinstance(state.get("opened"), dict) else {}
        opened[choice["path"]] = int(time.time())    # opening a repository here counts as using it
        state["opened"] = dict(sorted(opened.items(), key=lambda kv: kv[1], reverse=True)[:100])
        remember_agent(state, choice.get("repo") or choice["path"], agent)
        changed = True
    elif choice["kind"] == "session":
        picked = choice["cwd"], resume_cmd(cfg, choice)
    else:
        picked = choice["cwd"], choice["run"] or run
        if not choice["run"]:
            remember_agent(state, choice["cwd"], agent)
            changed = True
    problem = save_state(state) if changed else ""
    # Opening goes on without it. When leaving, the agent is all there is to save.
    if problem and not choice:
        raise ConfigError(f"{os.path.basename(STATE)}: {problem}")
    return picked

def folder_agents(state):
    """The agent each repository or folder was last opened with, oldest first."""
    return state["agents"] if isinstance(state.get("agents"), dict) else {}

def remember_agent(state, folder, agent):
    agents = {f: a for f, a in folder_agents(state).items() if f != folder}
    state["agents"] = dict([*agents.items(), (folder, agent)][-500:])

def agent_for(cfg, state, folder=None):
    """The agent that opens folder: its own, else the one used last, else the first real one."""
    names = [a["name"] for a in cfg["agents"]]
    last = {"none": "shell"}.get(state.get("agent"), state.get("agent"))   # "none" was the old name
    return next((a for a in (folder_agents(state).get(folder), last) if a in names), names[1 if len(names) > 1 else 0])

def folders_problem(cfg, repos):
    """Why only the dotfiles are listed, or ''."""
    if not cfg["count"] or any(not r["pinned"] for r in repos):
        return ""
    where = "menu.repositories.paths in " + tilde(CONFIG)
    missing = next((p for p in cfg["paths"] if not os.path.isdir(p)), None)
    if missing:
        return f"No folder at {tilde(missing)}. Check {where}"
    if any(DOTFILES == p or DOTFILES.startswith(p + os.sep) for p in map(os.path.realpath, cfg["paths"])):
        return ""
    return f"No other repositories found. Set {where}"

def tilde(path):
    return "~" + path[len(HOME):] if path == HOME or path.startswith(HOME + os.sep) else path

# ── requests from the Rex viewer ─────────────────────────────────────────────
def view(cfg, repos, sessions, state, scanned):
    """What the viewer draws. scanned is False before the first scan of these settings."""
    def repo(r):
        icon, color, plain = KIND.get(r["kind"], KIND["git"])
        keep = ("path", "time", "branch", "dirty", "ahead", "behind", "commits", "files")
        return dict({k: r[k] for k in keep}, name=os.path.basename(r["path"]), folder=short(cfg, r["path"]),
                    icon=icon if cfg["icons"] else plain, color=color)
    return {
        "title": cfg["title"], "icons": cfg["icons"], "home": HOME, "scanned": scanned,
        # Used last, and per repository or folder.
        "agent": agent_for(cfg, state), "folder_agents": {f: agent_for(cfg, state, f) for f in folder_agents(state)},
        "agents": [{"name": a["name"], "program": a["program"]} for a in cfg["agents"]],
        # Fewest and most rows before a search: auto grows with the pane, a number stays as it is.
        "limits": {"repos": [AUTO_BASE, AUTO_MAX] if cfg["count"] == "auto" else [cfg["count"]] * 2,
                   "sessions": [SESS_BASE, SESS_MAX] if cfg["sessions"] == "auto" else [cfg["sessions"]] * 2},
        "problem": folders_problem(cfg, repos) if scanned else "",
        "repos": [dict(repo(r), pinned=r["pinned"], session=r["session"], worktrees=[repo(w) for w in r["worktrees"]]) for r in repos],
        "pinned": [dict(c, info=folder_info(c["cwd"])) for c in cfg["pinned"]],
        "groups": [dict(g, id=f"group:{i}", items=[dict(c, info=folder_info(c["cwd"]) if c["cwd"] else None)
                                                   for c in g["items"]]) for i, g in enumerate(cfg["groups"], 1)],
        "sessions": sessions,
    }

def main(args):
    op = args[0] if args else ""
    if op not in ("list", "scan", "pick"):
        sys.stderr.write("Usage: start_menu <list|scan|pick [--auto]>\n")
        return 2
    try:
        cfg = load_config()
    except FileNotFoundError:
        sys.stderr.write(f"No menu section in {CONFIG}\n")
        return 1
    except (ConfigError, OSError) as e:
        sys.stderr.write(f"{e}\n")
        return 1
    state = load_state()
    if op == "pick":
        request = json.load(sys.stdin)
        try:
            picked = pick(cfg, state, request["agent"], request.get("choice"))
        except ConfigError as e:
            sys.stderr.write(f"{e}\n")
            return 1
        if picked:
            close = "--auto" in args and picked[1] and cfg["close"]
            print(*picked, *(["close"] if close else []), sep="\n")
        return 0
    cache = load_cache(cfg)
    if op == "scan":
        repos, sessions, files = gather(cfg, cache)
        save_cache(cfg, repos, sessions, files)
    elif cache:
        repos, sessions = cache["repos"], cache["sessions"]
    else:
        repos, sessions = load_repos(dict(cfg, count=0)), []    # just the dotfiles, which is quick
    mark_live(sessions)
    blend(repos, sessions, state)
    json.dump(view(cfg, repos, sessions, state, bool(cache) or op == "scan"), sys.stdout)
    return 0
