"""One settings file for the whole setup: ~/.dotfiles/config.yaml (local, never committed).

  settings path                 where the file is
  settings show                 every setting as JSON
  settings get KEY.PATH         one setting (JSON), exit 1 when it is not set
  settings check                parse the file and report what is wrong
  settings refresh              rewrite the files that zsh and Lua read (see DERIVED)

Sections: menu, mesh, tasks, shell. See config.example.yaml in the dotfiles. Code reads
settings with get(), or with env_or() where an environment variable may still override one.
Only the standard library is used, so any python3 can run this.
"""
import json
import os
import re
import sys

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
    return os.environ.get("DOTFILES_CONFIG") or os.path.join(HOME, ".dotfiles", "config.yaml")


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
    if mesh.get("autostart") is not None and not isinstance(mesh["autostart"], bool):
        found.append("mesh.autostart must be true or false")
    found.extend(_interface_problems(data, mesh.get("interfaces")))
    return found


def _interface_problems(data, entries):
    """mesh.interfaces: the list itself here, each entry and the schema of the tool it names in mesh/interfaces.py.
    That runs every tool's --schema, so it belongs to checking and never to loading settings."""
    if entries is None:
        return []
    if not isinstance(entries, list):
        return ["mesh.interfaces must be a list of entries"]
    try:
        from .mesh import interfaces
    except ImportError:
        return [f"mesh.interfaces[{n}] must be a mapping with a command" for n, e in enumerate(entries)
                if not isinstance(e, dict) or not isinstance(e.get("command"), (str, list))]
    return interfaces.check(data)


# ── command line ─────────────────────────────────────────────────────────────
def main(args):
    op = args[0] if args else ""
    if op == "path":
        print(path())
        return 0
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
    sys.stderr.write("Usage: settings <path|show|get KEY|check|refresh>\n")
    return 2
