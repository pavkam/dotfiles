"""One settings file for the whole setup: ~/.dotfiles/config.yaml (local, never committed).

  settings path                 where the file is
  settings show                 every setting as JSON
  settings get KEY.PATH         one setting (JSON), exit 1 when it is not set
  settings check                parse the file and report what is wrong
  settings migrate [--dry-run]  build config.yaml from the older places (menu.yaml, ~/.zshenv.local,
                                mesh/openclaw.json, rex/task-boards.json) and move them to a backup
  settings refresh              rewrite the files that zsh and Lua read (see DERIVED)

Sections: menu, mesh, tasks, shell. See config.example.yaml in the dotfiles. Code reads
settings with get(), or with env_or() where an environment variable may still override one.
Only the standard library is used, so any python3 can run this.
"""
import json
import os
import re
import shutil
import sys
import time

HOME = os.path.expanduser("~")
HERE = os.path.dirname(os.path.realpath(__file__))


def _checkout():
    """The dotfiles checkout this code runs from. A bundle has none, so it looks in ~/.dotfiles."""
    guess = os.path.realpath(os.path.join(HERE, *[os.pardir] * 4))
    if os.path.isfile(os.path.join(guess, "install.sh")):
        return guess
    return os.path.join(HOME, ".dotfiles")


DOTFILES = _checkout()


def path():
    """DOTFILES_CONFIG names another file, for tests and one-off runs."""
    return os.environ.get("DOTFILES_CONFIG") or os.path.join(DOTFILES, "config.yaml")


# Derived files, rewritten when config.yaml changes: zsh sources the first and Lua reads the second.
def cache_dir():
    return os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.join(HOME, ".cache"), "dotfiles")


DERIVED = ("config.zsh", "config.json")

# ── minimal YAML (mappings, lists, scalars, inline [lists] and {maps}) ───────
class ConfigError(Exception):
    pass


def _unescape(match):
    code = match.group(1)
    if code[0] in "uU" and len(code) > 1:
        return chr(int(code[1:], 16))
    return {"n": "\n", "t": "\t"}.get(code, code)


def _scalar(v):
    v = v.strip()
    if not v:
        return None
    if v[0] in "\"'" and v[-1] == v[0] and len(v) > 1:
        s = v[1:-1]
        if v[0] == '"':
            return re.sub(r'\\(u[0-9a-fA-F]{4}|U[0-9a-fA-F]{8}|.)', _unescape, s)
        return s.replace("''", "'")
    if v.startswith("[") and v.endswith("]"):
        inner = v[1:-1].strip()
        return [_scalar(x) for x in _split_inline(inner)] if inner else []
    if v.startswith("{") and v.endswith("}"):
        inner, out = v[1:-1].strip(), {}
        for part in _split_inline(inner) if inner else []:
            key, sep, value = part.partition(":")
            if not sep:
                raise ValueError(f"expected 'key: value' inside {{ }}, got {part.strip()!r}")
            out[key.strip().strip("\"'")] = _scalar(value)
        return out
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
    out, cur, q, depth = [], "", None, 0
    for c in s:
        if q:
            cur += c
            if c == q:
                q = None
        elif c in "\"'":
            q = c
            cur += c
        elif c in "[{":
            depth += 1
            cur += c
        elif c in "]}":
            depth -= 1
            cur += c
        elif c == "," and depth == 0:
            out.append(cur)
            cur = ""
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
            m = re.match(r"((?:\"[^\"]*\"|'[^']*'|[^:\"'])+?)\s*:(?:\s+(.*))?$", s)
            if not m:
                raise ValueError(f"line {n}: expected 'key: value'")
            key, val = m.group(1).strip().strip("\"'"), (m.group(2) or "").strip()
            pos += 1
            if val:
                try:
                    out[key] = _scalar(val)
                except ValueError as e:
                    raise ValueError(f"line {n}: {e}")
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
            elif re.match(r"[^\"'\[{][^:]*:(\s|$)", rest):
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


def _plain(text):
    return bool(re.fullmatch(r"[A-Za-z0-9_./~@+=-][A-Za-z0-9_ ./~@+=()-]*", text)) and not text.endswith(" ") and \
        text.lower() not in ("true", "false", "yes", "no", "on", "off", "null") and not re.fullmatch(r"-?\d+", text)


def _quote(value):
    if isinstance(value, bool):
        return "true" if value else "false"
    if value is None:
        return "null"
    if isinstance(value, int):
        return str(value)
    text = str(value)
    if _plain(text):
        return text
    if "'" not in text and text.isprintable():
        return "'" + text + "'"
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def dump_yaml(value, indent=0):
    """The lines of value as YAML that parse_yaml reads back."""
    pad, out = " " * indent, []
    if isinstance(value, dict):
        for key, item in value.items():
            if isinstance(item, dict) and item:
                out.append(f"{pad}{key}:")
                out.extend(dump_yaml(item, indent + 2))
            elif isinstance(item, list) and item and any(isinstance(x, (dict, list)) for x in item):
                out.append(f"{pad}{key}:")
                out.extend(dump_yaml(item, indent + 2))
            elif isinstance(item, list):
                out.append(f"{pad}{key}: [" + ", ".join(_quote(x) for x in item) + "]")
            elif isinstance(item, dict):
                out.append(f"{pad}{key}: {{}}")
            else:
                out.append(f"{pad}{key}: {_quote(item)}")
    elif isinstance(value, list):
        for item in value:
            if isinstance(item, dict) and item:
                inner = dump_yaml(item, indent + 2)
                out.append(f"{pad}- " + inner[0][indent + 2:])
                out.extend(inner[1:])
            else:
                out.append(f"{pad}- {_quote(item)}")
    return out


# ── reading ──────────────────────────────────────────────────────────────────
_cache = {}


def load(file=None):
    """Every setting as a dict; {} when there is no file. Parsed again only when the file changes."""
    file = file or path()
    try:
        stamp = os.stat(file)
        key = (file, stamp.st_mtime_ns, stamp.st_size)
    except OSError:
        return {}
    if key in _cache:
        return _cache[key]
    try:
        with open(file, encoding="utf-8") as handle:
            data = parse_yaml(handle.read())
    except ValueError as e:
        raise ConfigError(f"{file}: {e}")
    except OSError as e:
        raise ConfigError(f"{file}: {e.strerror or e}")
    if not isinstance(data, dict):
        raise ConfigError(f"{file}: expected a mapping at the top level")
    _cache.clear()
    _cache[key] = data
    return data


def get(key, default=None, file=None):
    """A setting by dotted path, such as "mesh.host". A bad file counts as not set here: check() says why."""
    node = load_quiet(file)
    for part in key.split("."):
        if not isinstance(node, dict) or part not in node:
            return default
        node = node[part]
    return default if node is None else node


def load_quiet(file=None):
    try:
        return load(file)
    except ConfigError:
        return {}


def env_or(variable, key, default=None):
    """The environment variable when it is set, else the setting."""
    if variable in os.environ:
        return os.environ[variable]
    return get(key, default)


def has(key, file=None):
    node = load_quiet(file)
    for part in key.split("."):
        if not isinstance(node, dict) or part not in node:
            return False
        node = node[part]
    return True


def shown(value):
    """A path with the home folder as ~."""
    return "~" + value[len(HOME):] if value == HOME or value.startswith(HOME + os.sep) else value


# ── derived files ────────────────────────────────────────────────────────────
# Setting -> variable the shell scripts read. Only settings that are present are exported, and a
# variable that is already set wins.
SHELL_VARIABLES = (
    ("shell.update_check", "DOTFILES_UPDATE_CHECK", lambda v: "1" if v else "0"),
    ("shell.update_interval", "DOTFILES_UPDATE_INTERVAL", str),
    ("shell.update_snooze", "DOTFILES_UPDATE_SNOOZE", str),
    ("shell.cat", "DOTFILES_CAT", lambda v: "1" if v else "0"),
)


def _zsh_quote(text):
    return "'" + str(text).replace("'", "'\\''") + "'"


def derived(data):
    lines = ["# Generated from config.yaml. Edit that file."]
    for key, variable, convert in SHELL_VARIABLES:
        node = data
        for part in key.split("."):
            node = node.get(part) if isinstance(node, dict) else None
        if node is not None:
            lines.append(f"export {variable}=${{{variable}-{_zsh_quote(convert(node))}}}")
    return {"config.zsh": "\n".join(lines) + "\n", "config.json": json.dumps(data, sort_keys=True)}


def refresh(force=False):
    """Rewrite the derived files unless they are newer than config.yaml. Returns whether it wrote."""
    file = path()
    directory = cache_dir()
    try:
        source = os.stat(file).st_mtime_ns
    except OSError:
        return False
    try:
        if not force and all(os.stat(os.path.join(directory, n)).st_mtime_ns >= source for n in DERIVED):
            return False
    except OSError:
        pass
    try:
        files = derived(load(file))
        os.makedirs(directory, exist_ok=True)
        for name, text in files.items():
            tmp = os.path.join(directory, f".{name}.{os.getpid()}")
            with open(tmp, "w", encoding="utf-8") as handle:
                handle.write(text)
            os.replace(tmp, os.path.join(directory, name))
    except (ConfigError, OSError):
        return False
    return True


# ── migration ────────────────────────────────────────────────────────────────
ENV_SETTINGS = {
    "MESH_HOST": ("mesh.host", str),
    "MESH_HOSTS": ("mesh.hosts", lambda v: re.findall(r"[^\s,]+", v)),
    "MESH_MACHINE": ("mesh.machine", json.loads),
    "REX_TASKS_MASTER": ("tasks.master", str),
    "DOTFILES_UPDATE_CHECK": ("shell.update_check", lambda v: v != "0"),
    "DOTFILES_UPDATE_INTERVAL": ("shell.update_interval", int),
    "DOTFILES_UPDATE_SNOOZE": ("shell.update_snooze", int),
    "DOTFILES_CAT": ("shell.cat", lambda v: v != "0"),
}


def _put(tree, key, value):
    *parents, last = key.split(".")
    for part in parents:
        tree = tree.setdefault(part, {})
    tree[last] = value


def legacy_paths():
    config = os.environ.get("XDG_CONFIG_HOME") or os.path.join(HOME, ".config")
    return {
        "menu": os.environ.get("START_MENU_CONFIG") or os.path.join(config, "start-menu", "menu.yaml"),
        "env": os.path.join(os.environ.get("ZDOTDIR") or HOME, ".zshenv.local"),
        "openclaw": os.path.join(config, "mesh", "openclaw.json"),
        "tasks": os.path.join(config, "rex", "task-boards.json"),
    }


def _read(file):
    try:
        with open(file, encoding="utf-8") as handle:
            return handle.read()
    except OSError:
        return None


def collect_legacy():
    """(settings, notes, rewrites, used): what the older places say, what happened to it, the new text of
    ~/.zshenv.local without the exports that moved and the files that were read whole."""
    import shlex
    found, notes, rewrites, places, used = {}, [], {}, legacy_paths(), []
    text = _read(places["menu"])
    if text is not None:
        try:
            menu = parse_yaml(text)
        except ValueError as e:
            notes.append(f"{shown(places['menu'])}: {e}; left where it is")
        else:
            if isinstance(menu, dict):
                if "commands" in menu and "items" not in menu:
                    menu["items"] = menu.pop("commands")
                items = menu.get("items")
                if isinstance(items, list):        # Home and the dotfiles are always listed
                    menu["items"] = [i for i in items if not (
                        isinstance(i, dict) and not i.get("run") and os.path.realpath(os.path.expanduser(str(i.get("cwd", "")))) in (
                            os.path.realpath(HOME), DOTFILES))] or None
                    if menu["items"] is None:
                        del menu["items"]
                found["menu"] = menu
                used.append(places["menu"])
    text = _read(places["env"])
    if text is not None:
        kept = []
        for line in text.splitlines():
            m = re.match(r"^\s*(?:export\s+)?([A-Z_]+)=(.*)$", line)
            if m and m.group(1) in ("NOTIFY_SERVER", "NOTIFY_HOST", "MESH_COCKPIT"):
                # The backup retains obsolete remote addresses. Only the local listener hosts a mailbox.
                literal = re.fullmatch(r"""(?:([a-zA-Z0-9._:-]+)|'([^']*)'|"([^"$`\\]*)")(?:\s+#.*)?\s*""", m.group(2))
                if not literal:
                    kept.append(line)
                elif m.group(1) == "MESH_COCKPIT":
                    mailbox = next(group for group in literal.groups() if group is not None)
                    if re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}", mailbox):
                        found.setdefault("mesh", {})["cockpit"] = "human" if mailbox.lower() == "me" else mailbox
                    else:
                        kept.append(line)
                elif m.group(1) == "NOTIFY_SERVER" and "local" in literal.groups():
                    found.setdefault("mesh", {}).setdefault("cockpit", "human")
                continue
            if not m or m.group(1) not in ENV_SETTINGS:
                kept.append(line)
                continue
            key, convert = ENV_SETTINGS[m.group(1)]
            try:
                words = shlex.split(m.group(2), comments=True)
                _put(found, key, convert(words[0] if words else ""))
            except (ValueError, IndexError):
                notes.append(f"{m.group(1)} in {shown(places['env'])} is not plain text; left where it is")
                kept.append(line)
        if kept != text.splitlines():
            rewrites[places["env"]] = "\n".join(kept) + "\n"
    for name, target, fields in (("openclaw", "mesh.openclaw", None),
                                 ("tasks", "tasks", ("origin", "master", "ssh_config"))):
        text = _read(places[name])
        if text is None:
            continue
        try:
            data = json.loads(text)
            if not isinstance(data, dict):
                raise ValueError("expected an object")
        except ValueError as e:
            notes.append(f"{shown(places[name])}: {e}; left where it is")
            continue
        unknown = sorted(set(data) - set(fields or data))
        if unknown:
            notes.append(f"{shown(places[name])}: ignored {', '.join(unknown)}")
        _put(found, target, {k: v for k, v in data.items() if not fields or k in fields})
        used.append(places[name])
    return found, notes, rewrites, used


SECTION_NOTES = {
    "menu": "The start menu: see config.example.yaml for every option.",
    "mesh": "Mesh: this computer's name, which Rex hosts to link, what it may start, the OpenClaw agents.",
    "tasks": "Agent Tasks: this host's name in block IDs, the host that holds the boards, the ssh config.",
    "shell": "Shell behavior: the update check (seconds) and the cat in the menus and the installer.",
}
ORDER = ("menu", "mesh", "tasks", "shell")


def render(data):
    out = ["# Local settings for this computer, read by the start menu, Mesh, Tasks and the shell.",
           "# Not committed (see .gitignore). Reference: config.example.yaml. Check it with: dot config check", ""]
    for section in [k for k in ORDER if k in data] + [k for k in data if k not in ORDER]:
        out.append(f"# {SECTION_NOTES.get(section, section)}")
        out.append(f"{section}:")
        out.extend(dump_yaml(data[section], 2) if data[section] else ["  {}"])
        out.append("")
    return "\n".join(out)


def _merge(base, extra, path=""):
    """Add what base lacks from extra. Returns (added paths, paths where base says something else)."""
    added, differs = [], []
    for key, value in extra.items():
        here = f"{path}.{key}" if path else key
        if key not in base or base[key] is None:
            base[key] = value
            added.append(here)
        elif isinstance(base[key], dict) and isinstance(value, dict):
            more, other = _merge(base[key], value, here)
            added += more
            differs += other
        elif base[key] != value:
            differs.append(here)
    return added, differs


def _backup_dir():
    directory = os.path.join(HOME, ".dotfiles.backup", "config-" + time.strftime("%Y%m%d-%H%M%S"))
    os.makedirs(directory, exist_ok=True)
    return directory


def migrate(dry_run=False, out=sys.stdout):
    """Fill config.yaml from the older places: all of it when there is no file, else what it lacks.
    What moved is taken out of its old place (kept in ~/.dotfiles.backup)."""
    target = path()
    found, notes, rewrites, used = collect_legacy()
    for note in notes:
        out.write(note + "\n")
    exists = os.path.exists(target)
    try:
        current = dict(load(target)) if exists else {}
    except ConfigError as e:
        out.write(f"{e}\nFix it first.\n")
        return 1
    legacy = current.get("notify")
    retire = isinstance(legacy, dict) and not set(legacy) - {"server", "host"}
    if retire:
        current.pop("notify")
        if legacy.get("server") == "local":
            found.setdefault("mesh", {}).setdefault("cockpit", "human")
    if isinstance(current.get("mesh"), dict) and current["mesh"].get("cockpit") == "me":
        current["mesh"]["cockpit"] = "human"
        retire = True
    if not (found or rewrites or retire):
        out.write("No older settings found.\n" if not os.path.exists(target) else
                  f"{shown(target)} has everything; no older settings are left.\n")
        return 0
    merged = json.loads(json.dumps(current))
    added, differs = _merge(merged, found)
    for key in differs:
        out.write(f"{key}: config.yaml keeps its value over the older one\n")
    sections_only = not retire and all(a.split(".")[0] not in current for a in added)
    if exists and not added and not retire:
        text = None
    elif exists and sections_only:
        text = "\n" + render({k: merged[k] for k in merged if k not in current})
    else:
        text = render(merged)
    if text is not None:
        parse_yaml(text if not exists or not sections_only else open(target, encoding="utf-8").read() + text)
    if dry_run:
        out.write(text if text is not None else "Nothing to add to config.yaml.\n")
        return 0
    backup = _backup_dir()
    moved = []
    for file in used:
        shutil.move(file, os.path.join(backup, os.path.basename(os.path.dirname(file)) + "-" + os.path.basename(file)))
        moved.append(file)
    for file, body in rewrites.items():
        shutil.copy2(file, os.path.join(backup, os.path.basename(file)))
        with open(file, "w", encoding="utf-8") as handle:
            handle.write(body)
        moved.append(file)
    if text is not None:
        if exists:
            shutil.copy2(target, os.path.join(backup, "config.yaml"))
        body = open(target, encoding="utf-8").read() + text if exists and sections_only else text
        tmp = target + ".tmp"
        with open(tmp, "w", encoding="utf-8") as handle:
            handle.write(body)
        os.chmod(tmp, 0o600)
        os.replace(tmp, target)
    refresh(force=True)
    out.write(f"Updated {shown(target)} from {len(moved)} older place{'s' if len(moved) != 1 else ''}; "
              f"the originals are in {shown(backup)}.\n")
    return 0


# ── checking ─────────────────────────────────────────────────────────────────
def problems(data):
    found = []
    known = {"menu", "mesh", "tasks", "shell"}
    for key in data:
        if key not in known:
            found.append(f"unknown section '{key}' (expected {', '.join(sorted(known))})")
    for section in known & set(data):
        if data[section] is not None and not isinstance(data[section], dict):
            found.append(f"'{section}' must be a mapping")
    mesh = data.get("mesh") if isinstance(data.get("mesh"), dict) else {}
    if "cockpit" in mesh and (not isinstance(mesh["cockpit"], str)
                              or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}", mesh["cockpit"])):
        found.append("mesh.cockpit must be a mailbox name")
    if "hosts" in mesh and mesh["hosts"] is not None and not isinstance(mesh["hosts"], list):
        found.append("mesh.hosts must be a list (or [] to link no host)")
    return found


# ── command line ─────────────────────────────────────────────────────────────
def main(args):
    op = args[0] if args else ""
    if op == "path":
        print(path())
        return 0
    if op == "migrate":
        return migrate("--dry-run" in args[1:])
    if op == "refresh":
        refresh(force=True)
        return 0
    if op in ("show", "get", "check"):
        try:
            data = load()
        except ConfigError as e:
            sys.stderr.write(f"{e}\n")
            return 1
        if op == "show":
            json.dump(data, sys.stdout, indent=2)
            print()
            return 0
        if op == "get" and len(args) == 2:
            value = get(args[1])
            if value is None:
                return 1
            json.dump(value, sys.stdout)
            print()
            return 0
        if op == "check":
            if not os.path.exists(path()):
                sys.stderr.write(f"No settings file at {path()}\n")
                return 1
            issues = problems(data)
            for issue in issues:
                sys.stderr.write(f"{shown(path())}: {issue}\n")
            print("ok" if not issues else f"{len(issues)} problem{'s' if len(issues) != 1 else ''}")
            return 1 if issues else 0
    sys.stderr.write("Usage: settings <path|show|get KEY|check|migrate [--dry-run]|refresh>\n")
    return 2
