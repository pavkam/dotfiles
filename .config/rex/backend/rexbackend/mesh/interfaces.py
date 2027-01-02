"""What this computer offers to the mesh: the tools that config.yaml names, their schemas, caller rules and parameters.

The design is docs/mesh-interfaces.md. This module only asks, reads and checks. invoke.py runs what it describes.

  load(config=None) -> Catalog
      Reads mesh.interfaces from the given settings dict (the whole config, as settings.load gives it) or from
      config.yaml, runs `TOOL --schema` of each entry (synchronously: call it from a worker thread, never from the
      event loop) and validates what the tool says about itself. One bad entry never raises: it is left out and listed
      in Catalog.errors, a list of {"entry", "error"}. Catalog.stamp changes when the config or a file of a tool
      changed and Catalog.fresh() tells whether the catalog is still current, by looking at files only. A tool that
      did not change is not asked twice.
  check(config) -> [str]
      The problems of every entry, for `settings check`, with tool, method and parameter names. It runs the tools.
  check_tool(command) -> {"ok", "problems", "interface"}
      One tool on its own, for `mesh interface check`: runs its --schema and validates it the way load() does.

  Catalog
      names(), interface(name), find(interface, method) -> Method (raises InterfaceError),
      allows(caller, interface, host) -> True, or a string that says why not. Test the result with `is True`:
          a reason is text and so it is truthy.
      direct(interface) -> bool   the entry says `direct: true`: only a computer that is a direct link of this one may
          call it. The wiring enforces it, with the verification over that link; False for an unknown interface.
      summary(remote=True)  [{"name", "description", "methods": N}], for what other computers may see
      public(remote=True)   every method with parameters, types, defaults, timeouts and max_running. No command, no
                            variable, no rule, no `direct` and no folder
      describe_local()      the same for the user of this computer, with the command, the rule, `direct` and the
                            variables' names

  Method.validate(params) -> dict    coerced values with defaults; raises InterfaceError naming the parameter
  Method.payload(params, vars, caller, call_id) -> bytes
      The JSON object that the tool reads on standard input: call, method, params, vars (only those the tool lists)
      and caller. Nothing of it is ever an argument or an environment variable.

Schema and config entry are as in the design. A method has description, params, timeout (seconds, default 60, at most
86400) and max_running. mode, result, ok_codes and notify do not exist: a schema that carries them is refused as unknown
fields. The entry takes command, callers, methods, direct, vars and max_per_hour.

A caller is {"address": "agent@host", "host": "host", "agent": "agent", "human": False} or {"human": True}.
caller_key(caller) names it for the audit, and caller_clean(caller) is the plain JSON form that the records keep.
A human who calls from another computer must carry {"human": True, "host": that computer}: a human without a
host is the user at this computer. `host` given to allows() is this computer's own name.
"""
import contextlib
import hashlib
import json
import math
import os
import re
import selectors
import shutil
import signal
import subprocess
import tempfile
import threading
import time
from urllib.parse import urlsplit

from . import Refused
from .. import settings

NAME = re.compile(r"[a-z0-9][a-z0-9_-]{0,31}")
VARIABLE = re.compile(r"[A-Za-z_][A-Za-z0-9_]{0,31}")
HOST = re.compile(r"[a-z0-9][a-z0-9._-]{0,62}")
PATTERN = re.compile(r"[A-Za-z0-9._@*-]{1,128}")
ADDRESS = re.compile(r"([^@\s]+)@([^@\s]+)")
SITE = re.compile(r"[A-Za-z0-9.-]+(?::[0-9]{1,5})?|\[[0-9A-Fa-f:.]+\](?::[0-9]{1,5})?")
MAX_ENTRIES = 16
MAX_METHODS = 32
MAX_PARAMS = 16
MAX_ARGS = 64
SCHEMA_TIMEOUT = 10.0
SCHEMA_MAX = 256 * 1024
SCHEMA_STDERR = 4096
PROTOCOL = 1
CACHE_SIZE = 64
LARGE = 10 ** 18
MAX_TEXT = 1 << 20
MAX_TIMEOUT = 86400
DEFAULT_TIMEOUT = 60
TYPES = ("string", "text", "integer", "number", "boolean", "enum", "url", "path")
COMMON = {"type", "required", "default", "description"}
EXTRA = {"string": {"pattern", "min_length", "max_length", "allow_dash"}, "text": {"max_length"},
         "integer": {"min", "max"}, "number": {"min", "max"}, "boolean": set(), "enum": {"values"},
         "url": {"schemes", "hosts"}, "path": {"root", "must_exist"}}
SCHEMA_KEYS = {"protocol", "interface", "version", "description", "vars", "methods"}
METHOD_KEYS = {"description", "params", "timeout", "max_running"}
ENTRY_KEYS = {"command", "callers", "methods", "direct", "vars", "max_per_hour"}
NUMBER = re.compile(r"-?[0-9]{1,18}(?:\.[0-9]{1,18})?")
WHOLE = re.compile(r"-?[0-9]{1,18}")


class InterfaceError(Refused):
    """A file, an entry or a call that is not right. The message names the file, method or parameter."""


def caller_key(caller):
    """Who the audit record and the receipts name: the address, or human, or human@host of another computer."""
    who = _who(caller)
    if who is None:
        return "?"
    if who[0] == "human":
        return "human" + ("@" + who[2] if who[2] else "")
    return f"{who[1]}@{who[2]}"


def is_human(caller):
    who = _who(caller)
    return bool(who and who[0] == "human")


def _who(caller):
    """("human", None, host or None) or ("agent", agent, host). None for anything else."""
    if not isinstance(caller, dict):
        return None
    if caller.get("human") is True:
        host = caller.get("host")
        if host is not None and not (isinstance(host, str) and HOST.fullmatch(host.casefold())):
            return None
        return ("human", None, host.casefold() if host else None)
    address = caller.get("address")
    found = ADDRESS.fullmatch(address) if isinstance(address, str) else None
    if not found or caller.get("agent", found.group(1)) != found.group(1) or caller.get("host", found.group(2)) != found.group(2):
        return None
    return ("agent", found.group(1), found.group(2).casefold())


def caller_clean(caller):
    """The caller as the audit and the replies keep it, with nothing of what else a message may have carried."""
    who = _who(caller)
    if who is None:
        return {"address": "?", "host": None, "human": False}
    if who[0] == "human":
        return {"human": True, "host": who[2]}
    return {"address": f"{who[1]}@{who[2]}", "host": who[2], "agent": who[1], "human": False}


def caller_payload(caller):
    """The caller as the tool is told about it."""
    who = _who(caller)
    if who is None:
        return {"address": "?", "host": None, "human": False}
    return {"address": caller_key(caller), "host": who[2], "human": who[0] == "human"}


def _fail(where, message):
    return InterfaceError(f"{where}: {message}" if where else message)


def _only(mapping, allowed, where):
    for key in mapping:
        if key not in allowed:
            raise _fail(where, f"unknown field '{key}' (expected {', '.join(sorted(allowed))})")


def _line(value, where, label, limit=256, empty=True):
    if value is None:
        value = ""
    if not isinstance(value, str) or len(value) > limit or not value.isprintable() or (not empty and not value.strip()):
        raise _fail(where, f"{label} must be one printable line of up to {limit} characters")
    return value


def _flag(value, where, label):
    if not isinstance(value, bool):
        raise _fail(where, f"{label} must be true or false")
    return value


def _int(value, where, label, low, high):
    if isinstance(value, bool) or not isinstance(value, int) or not low <= value <= high:
        raise _fail(where, f"{label} must be a whole number from {low} to {high}")
    return value


def _number(value, where, label, whole):
    """A limit from the schema: a JSON number."""
    if isinstance(value, bool) or not isinstance(value, (int, float)) or abs(value) > LARGE or not math.isfinite(value) \
            or (whole and (int(value) != value)):
        raise _fail(where, f"{label} must be a {'whole ' if whole else ''}number")
    return int(value) if whole else value


def _names(value, where, label, pattern, fold=False):
    if not isinstance(value, list) or not value or len(value) > 256:
        raise _fail(where, f"{label} must be a list of names")
    out = []
    for item in value:
        if not isinstance(item, str) or not pattern.fullmatch(item.casefold() if fold else item):
            raise _fail(where, f"{label} has an invalid name {str(item)[:40]!r}")
        out.append(item)
    return out


class Param:
    """One typed parameter. check() coerces a value or raises."""

    def __init__(self, name, spec, where):
        here = f"{where}, parameter '{name}'"
        if not isinstance(spec, dict):
            raise _fail(here, 'expected an object such as {"type": "string"}')
        kind = spec.get("type")
        if kind not in TYPES:
            raise _fail(here, f"type must be one of {', '.join(TYPES)}")
        _only(spec, COMMON | EXTRA[kind], here)
        self.name, self.type = name, kind
        self.required = _flag(spec.get("required", False), here, "required")
        self.description = _line(spec.get("description"), here, "description")
        self.pattern = self.root = None
        self.allow_dash = self.must_exist = False
        self.min = self.max = None
        self.min_length = 0
        self.max_length = 65536 if kind == "text" else 1024
        self.values = self.hosts = ()
        self.schemes = ("https",)
        getattr(self, "_setup_" + kind)(spec, here)
        self.has_default = spec.get("default") is not None
        self.default = None
        # A path default is resolved for use. The public catalog keeps the words of the file.
        self.listed = spec.get("default")
        if self.has_default:
            if self.required:
                raise _fail(here, "a required parameter takes no default")
            try:
                self.default = self.check(spec["default"], exists=False)
            except InterfaceError as error:
                raise _fail(here, f"default: {error}") from None

    def _setup_string(self, spec, here):
        self.max_length = _int(spec.get("max_length", 1024), here, "max_length", 1, 4096)
        self.min_length = _int(spec.get("min_length", 0), here, "min_length", 0, self.max_length)
        self.allow_dash = _flag(spec.get("allow_dash", False), here, "allow_dash")
        if spec.get("pattern") is not None:
            text = spec["pattern"]
            if not isinstance(text, str) or len(text) > 512:
                raise _fail(here, "pattern must be a regular expression of up to 512 characters")
            try:
                self.pattern = re.compile(text)
            except re.error as error:
                raise _fail(here, f"pattern is not valid: {error}") from None

    def _setup_text(self, spec, here):
        self.max_length = _int(spec.get("max_length", 65536), here, "max_length", 1, MAX_TEXT)

    def _setup_integer(self, spec, here):
        self.min = _number(spec["min"], here, "min", True) if spec.get("min") is not None else None
        self.max = _number(spec["max"], here, "max", True) if spec.get("max") is not None else None

    def _setup_number(self, spec, here):
        self.min = _number(spec["min"], here, "min", False) if spec.get("min") is not None else None
        self.max = _number(spec["max"], here, "max", False) if spec.get("max") is not None else None

    def _setup_boolean(self, spec, here):
        pass

    def _setup_enum(self, spec, here):
        values = spec.get("values")
        if not isinstance(values, list) or not values or len(values) > 256:
            raise _fail(here, "values must be a list of the allowed values")
        if any(isinstance(v, bool) or not isinstance(v, (str, int)) for v in values):
            raise _fail(here, "values must be text or whole numbers")
        self.values = tuple(_line(str(v), here, "a value", 256, empty=False) for v in values)

    def _setup_url(self, spec, here):
        if spec.get("schemes") is not None:
            self.schemes = tuple(s.lower() for s in _names(spec["schemes"], here, "schemes", re.compile(r"[A-Za-z][A-Za-z0-9+.-]{0,15}")))
        if spec.get("hosts") is not None:
            self.hosts = tuple(h.casefold() for h in _names(spec["hosts"], here, "hosts", re.compile(r"[A-Za-z0-9.-]{1,253}")))

    def _setup_path(self, spec, here):
        root = spec.get("root")
        if not isinstance(root, str) or not root:
            raise _fail(here, "a path parameter needs a root: the folder it must stay inside")
        root = os.path.expanduser(root)
        if not os.path.isabs(root) or not root.isprintable():
            raise _fail(here, "root must be an absolute folder (or start with ~)")
        self.root = root
        self.must_exist = _flag(spec.get("must_exist", False), here, "must_exist")

    def reject(self, message):
        return InterfaceError(f"Parameter '{self.name}' {message}")

    def check(self, value, exists=True):
        return getattr(self, "_check_" + self.type)(value, exists)

    def _check_string(self, value, exists):
        if not isinstance(value, str):
            raise self.reject("must be text")
        if not value.isprintable():
            raise self.reject("must be one line of printable text")
        if not self.min_length <= len(value) <= self.max_length:
            raise self.reject(f"must have {self.min_length} to {self.max_length} characters")
        if value.startswith("-") and not self.allow_dash:
            raise self.reject("must not start with a dash")
        if self.pattern and not self.pattern.fullmatch(value):
            raise self.reject(f"does not match {self.pattern.pattern}")
        return value

    def _check_text(self, value, exists):
        if not isinstance(value, str) or any(not c.isprintable() and c not in "\n\t\r" for c in value):
            raise self.reject("must be text without control characters")
        if len(value) > self.max_length:
            raise self.reject(f"is longer than {self.max_length} characters")
        return value

    def _limits(self, number):
        if number < 0 and not (self.min is not None and self.min < 0):
            raise self.reject("must not be negative")
        if self.min is not None and number < self.min:
            raise self.reject(f"must be at least {self.min}")
        if self.max is not None and number > self.max:
            raise self.reject(f"must be at most {self.max}")
        return number

    def _check_integer(self, value, exists):
        if isinstance(value, str) and WHOLE.fullmatch(value):
            value = int(value)
        if isinstance(value, bool) or not isinstance(value, int) or abs(value) > LARGE:
            raise self.reject("must be a whole number")
        return self._limits(value)

    def _check_number(self, value, exists):
        if isinstance(value, str) and NUMBER.fullmatch(value):
            value = float(value) if "." in value else int(value)
        if isinstance(value, bool) or not isinstance(value, (int, float)) or abs(value) > LARGE or not math.isfinite(value):
            raise self.reject("must be a number")
        return self._limits(value + 0.0 if value == 0 else value)

    def _check_boolean(self, value, exists):
        if isinstance(value, str) and value.lower() in ("true", "false"):
            return value.lower() == "true"
        if not isinstance(value, bool):
            raise self.reject("must be true or false")
        return value

    def _check_enum(self, value, exists):
        if isinstance(value, bool) or not isinstance(value, (str, int)) or str(value) not in self.values:
            raise self.reject("must be one of " + ", ".join(self.values))
        return str(value)

    def _check_url(self, value, exists):
        if (not isinstance(value, str) or not value or len(value) > 2048 or not value.isascii()
                or not value.isprintable() or " " in value or "\\" in value):
            raise self.reject("must be an absolute URL of printable ASCII without spaces")
        try:
            parts = urlsplit(value)
            port = parts.port
        except ValueError:
            raise self.reject("is not a valid URL") from None
        if parts.scheme.lower() not in self.schemes:
            raise self.reject("must use " + " or ".join(self.schemes))
        if not SITE.fullmatch(parts.netloc) or not parts.hostname or (port is not None and not 0 < port < 65536):
            raise self.reject("needs a plain host name, without a user name or password")
        if self.hosts and parts.hostname.casefold() not in self.hosts:
            raise self.reject("must name one of the allowed hosts")
        return value

    def _check_path(self, value, exists):
        if not isinstance(value, str) or not value or len(value) > 4096 or not value.isprintable():
            raise self.reject("must be a path on one printable line")
        root = os.path.realpath(self.root)
        full = os.path.realpath(os.path.join(root, value))
        if full != root and not full.startswith(root.rstrip(os.sep) + os.sep):
            raise self.reject("must stay inside the folder this method allows")
        if self.must_exist and exists and not os.path.exists(full):
            raise self.reject("does not exist")
        return full

    def public(self, local=False):
        out = {"name": self.name, "type": self.type, "required": self.required}
        if self.has_default:
            out["default"] = self.listed if self.type == "path" else self.default
        if self.description:
            out["description"] = self.description
        if self.type == "string":
            out.update(max_length=self.max_length)
            if self.min_length:
                out["min_length"] = self.min_length
            if self.pattern:
                out["pattern"] = self.pattern.pattern
            if self.allow_dash:
                out["allow_dash"] = True
        elif self.type == "text":
            out["max_length"] = self.max_length
        elif self.type in ("integer", "number"):
            out.update({k: v for k, v in (("min", self.min), ("max", self.max)) if v is not None})
        elif self.type == "enum":
            out["values"] = list(self.values)
        elif self.type == "url":
            out["schemes"] = list(self.schemes)
            if self.hosts:
                out["hosts"] = list(self.hosts)
        elif self.type == "path":
            out["must_exist"] = self.must_exist
            if local:
                out["root"] = self.root
        return out


class Method:
    def __init__(self, interface, name, spec, where):
        here = f"{where}, method '{name}'"
        if not isinstance(spec, dict):
            raise _fail(here, "expected an object")
        _only(spec, METHOD_KEYS, here)
        self.interface, self.name = interface, name
        self.description = _line(spec.get("description"), here, "description")
        raw = spec.get("params")
        if raw is not None and (not isinstance(raw, dict) or len(raw) > MAX_PARAMS):
            raise _fail(here, f"params must be an object of up to {MAX_PARAMS} parameters")
        self.params = {}
        for key, item in (raw or {}).items():
            if not isinstance(key, str) or not NAME.fullmatch(key):
                raise _fail(here, f"invalid parameter name {str(key)[:40]!r}")
            self.params[key] = Param(key, item, here)
        self.timeout = _int(spec.get("timeout", DEFAULT_TIMEOUT), here, "timeout", 1, MAX_TIMEOUT)
        self.max_running = _int(spec.get("max_running", 1), here, "max_running", 1, 8)

    def validate(self, params):
        if params is None:
            params = {}
        if not isinstance(params, dict):
            raise InterfaceError("Parameters must be a mapping of names to values.")
        for key in params:
            if not isinstance(key, str) or key not in self.params:
                taken = ", ".join(self.params) or "none"
                raise InterfaceError(f"Unknown parameter {str(key)[:40]!r}. {self.interface.name}.{self.name} takes: {taken}.")
        out = {}
        for name, param in self.params.items():
            if params.get(name) is not None:
                out[name] = param.check(params[name])
            elif param.required:
                raise InterfaceError(f"Missing required parameter '{name}'.")
            elif param.has_default:
                out[name] = param.check(param.default)
        return out

    def shown(self, checked):
        """Validated parameters as a caller may see them: a path relative to its root, which stays on this computer."""
        out = dict(checked)
        for name, param in self.params.items():
            if param.type == "path" and name in out:
                out[name] = os.path.relpath(out[name], os.path.realpath(param.root))
        return out

    def payload(self, params, vars, caller, call_id):
        """What the tool reads on standard input. Only the variables that its schema lists go with it."""
        body = {"call": call_id, "method": self.name, "params": params,
                "vars": {name: vars[name] for name in sorted(self.interface.needs) if name in vars},
                "caller": caller_payload(caller)}
        return json.dumps(body, allow_nan=False).encode()

    def public(self, local=False):
        return {"name": self.name, "description": self.description, "params": [p.public(local) for p in self.params.values()],
                "timeout": self.timeout, "max_running": self.max_running}


class Rule:
    """Who may call an interface: the callers field of its entry."""

    def __init__(self, spec, where):
        self.local = self.linked = self.human = False
        self.hosts, self.agents = (), ()
        self.spec = spec
        if spec in (None, "local"):
            self.local, self.spec = True, "local"
        elif spec == "linked":
            self.linked = True
        elif isinstance(spec, dict):
            _only(spec, {"hosts", "agents", "human"}, where)
            self.human = _flag(spec.get("human", False), where, "human") if "human" in spec else False
            if spec.get("hosts") is not None:
                self.hosts = tuple(h.casefold() for h in _names(spec["hosts"], where, "hosts", HOST, fold=True))
            if spec.get("agents") is not None:
                patterns = _names(spec["agents"], where, "agents", PATTERN)
                # A pattern with an @ is matched against the whole address, any other against the agent name.
                self.agents = tuple((re.compile(".*".join(map(re.escape, p.casefold().split("*"))), re.S), "@" in p)
                                    for p in patterns)
            if not (self.human or self.hosts or self.agents):
                raise _fail(where, "callers needs at least one of hosts, agents or human: true")
        else:
            raise _fail(where, "callers must be local, linked, or a mapping with hosts, agents and human")

    @property
    def remote(self):
        """Whether another computer might be allowed to call."""
        return not self.local

    def allows(self, caller, host):
        who = _who(caller)
        if who is None:
            return "The caller is not a registered agent or the user."
        kind, agent, where = who
        here = host.casefold()
        if self.local:
            if where in (None, here):
                return True
            return "Only callers on this computer may use it."
        if self.linked:
            return True
        if kind == "human":
            return True if self.human else "The user may not call it."
        if self.hosts and where not in self.hosts:
            return "Callers on that computer may not use it."
        if self.agents:
            address = f"{agent}@{where}".casefold()
            if not any(pattern.fullmatch(address if whole else agent.casefold()) for pattern, whole in self.agents):
                return "That agent may not use it."
        elif not self.hosts:
            return "Agents may not use it."
        return True


class Interface:
    def __init__(self, data, entry, command, home, strict=True):
        """data: what the tool said. entry: its config.yaml entry. strict=False is a check of the tool alone."""
        where = ""
        if not isinstance(data, dict):
            raise _fail(where, "the schema must be a JSON object")
        _only(data, SCHEMA_KEYS, where)
        protocol = data.get("protocol")
        if isinstance(protocol, bool) or protocol != PROTOCOL or not isinstance(protocol, int):
            raise _fail(where, f"protocol must be {PROTOCOL}")
        name = data.get("interface")
        if not isinstance(name, str) or not NAME.fullmatch(name):
            raise _fail(where, "interface must be lowercase letters, digits, - and _, up to 32, starting with a letter or digit")
        self.name, self.command = name, command
        where = f"interface '{name}'"
        self.version = _int(data.get("version", 1), where, "version", 1, 1000000)
        self.description = _line(data.get("description"), where, "description")
        raw = data.get("methods")
        if not isinstance(raw, dict) or not raw or len(raw) > MAX_METHODS:
            raise _fail(where, f"methods must be an object of 1 to {MAX_METHODS} methods")
        methods = {}
        for key, spec in raw.items():
            if not isinstance(key, str) or not NAME.fullmatch(key):
                raise _fail(where, f"invalid method name {str(key)[:40]!r}")
            methods[key] = Method(self, key, spec, where)
        listed = data.get("vars")
        self.needs = set(_names(listed, where, "vars", VARIABLE)) if listed else set()
        if listed is not None and not isinstance(listed, list):
            raise _fail(where, "vars must be a list of names")
        self.methods = methods
        self.rule, self.limit, self.vars, self.direct = Rule(None, ""), 60, {}, False
        if strict:
            self._entry(entry, home)

    def _entry(self, entry, home):
        here = "config.yaml entry"
        self.rule = Rule(entry.get("callers"), f"{here}, callers")
        chosen = entry.get("methods")
        if chosen is not None:
            chosen = _names(chosen, here, "methods", NAME)
            missing = [m for m in chosen if m not in self.methods]
            if missing:
                raise _fail(here, f"methods names {', '.join(missing)}, which {self.name} does not have")
            self.methods = {m: self.methods[m] for m in chosen}
        self.limit = _int(entry.get("max_per_hour", 60), here, "max_per_hour", 1, 100000)
        self.direct = _flag(entry.get("direct", False), here, "direct")
        given = entry.get("vars")
        if given is not None and not isinstance(given, dict):
            raise _fail(here, "vars must be a mapping of names to values")
        for key, value in (given or {}).items():
            if not isinstance(key, str) or not VARIABLE.fullmatch(key):
                raise _fail(here, f"invalid variable name {str(key)[:40]!r}")
            if isinstance(value, bool) or not isinstance(value, (str, int)) or not str(value).isprintable() or len(str(value)) > 1024:
                raise _fail(here, f"variable '{key}' must be a printable string")
            self.vars[key] = _home(str(value), home)
        missing = sorted(self.needs - set(self.vars))
        if missing:
            raise _fail(here, f"variable {', '.join(missing)} is not set: add it under vars")

    def describe(self):
        """What a check of the tool shows: the interface and every method, with parameters and limits."""
        return {"name": self.name, "version": self.version, "description": self.description, "vars": sorted(self.needs),
                "methods": [m.public(local=True) for m in self.methods.values()]}


class Catalog:
    """The interfaces this computer offers right now. Rebuild it with load() when fresh() says it is stale."""

    def __init__(self, interfaces, errors, stamp, watch):
        self.interfaces = interfaces
        self.errors = errors
        self.stamp = stamp
        self._watch = watch

    def fresh(self):
        return _stamp(*self._watch) == self.stamp

    def names(self):
        return sorted(self.interfaces)

    def interface(self, name):
        found = self.interfaces.get(name) if isinstance(name, str) else None
        if not found:
            raise InterfaceError(f"No such interface: {str(name)[:40]}.")
        return found

    def find(self, interface, method):
        found = self.interface(interface).methods.get(method) if isinstance(method, str) else None
        if not found:
            raise InterfaceError(f"{interface} has no method {str(method)[:40]}.")
        return found

    def allows(self, caller, interface, host):
        found = self.interfaces.get(interface) if isinstance(interface, str) else None
        if not found:
            return "No such interface."
        return found.rule.allows(caller, host)

    def direct(self, interface):
        """Whether the entry takes calls only from a computer that is a direct link of this one. False when unknown."""
        found = self.interfaces.get(interface) if isinstance(interface, str) else None
        return bool(found and found.direct)

    def _shown(self, remote):
        return [self.interfaces[n] for n in self.names() if not remote or self.interfaces[n].rule.remote]

    def summary(self, remote=True):
        return [{"name": i.name, "description": i.description, "methods": len(i.methods)} for i in self._shown(remote)]

    def public(self, remote=True):
        return [{"name": i.name, "version": i.version, "description": i.description,
                 "methods": [m.public() for m in i.methods.values()]} for i in self._shown(remote)]

    def describe_local(self):
        return [{"name": i.name, "version": i.version, "description": i.description, "command": list(i.command),
                 "callers": i.rule.spec, "direct": i.direct, "max_per_hour": i.limit, "vars": sorted(i.vars),
                 "methods": [m.public(local=True) for m in i.methods.values()]}
                for i in self._shown(False)]


def _home(value, home):
    return home + value[1:] if value == "~" or value.startswith("~/") else value


def command_of(value, home):
    """The argument list of a tool from its config entry: one program, or a list that starts with the program."""
    if isinstance(value, str):
        value = [value]
    if not isinstance(value, list) or not value or len(value) > MAX_ARGS:
        raise InterfaceError(f"a command is the tool's program, or a list of the program and up to {MAX_ARGS - 1} arguments")
    # The YAML reader turns -1 into a number, so a number is written as it was.
    if any(isinstance(item, bool) or not isinstance(item, (str, int)) for item in value):
        raise InterfaceError("a command holds only strings (put quotes around true, false and null)")
    command = [_home(str(item), home) for item in value]
    if any(len(item) > 4096 or "\x00" in item or not item.isprintable() for item in command):
        raise InterfaceError("a command element is too long or holds a control character")
    first = command[0]
    if not first or first.startswith("-") or ("/" in first and not first.startswith("/")):
        raise InterfaceError("the program must be a name looked up on the PATH, or an absolute path")
    return command


def search_path():
    """The PATH of a tool: what Mesh searches for rex and codex, each folder once, and only absolute ones."""
    from .service import search_path as found
    seen = []
    for entry in found().split(os.pathsep):
        if entry.startswith("/") and entry not in seen:
            seen.append(entry)
    return os.pathsep.join(seen)


def language():
    current = os.environ.get("LANG", "")
    return current if re.fullmatch(r"[A-Za-z_]+\.[Uu][Tt][Ff]-?8", current) else "C.UTF-8"


def resolve(program):
    """The file that a command starts, or None."""
    if "/" in program:
        return program if os.path.isfile(program) and os.access(program, os.X_OK) else None
    return shutil.which(program, path=search_path())


def _stat(path):
    try:
        info = os.stat(path)
        return (path, info.st_mtime_ns, info.st_size)
    except OSError:
        return (path, None, None)


def _files(command):
    """What a change of the tool shows in: the program as found on the PATH, and the arguments that are files."""
    found = resolve(command[0])
    files = [found] if found else []
    files += [item for item in command[1:] if item.startswith("/") and os.path.isfile(item)]
    return [found, *map(_stat, files)]


def _watch(command):
    return (tuple(command), *_files(command))


def _stamp(source, config, commands):
    head = _stat(source) if source else ("config", hashlib.sha256(json.dumps(config, sort_keys=True, default=str).encode()).hexdigest())
    return (head, *map(_watch, commands))


def _kill_group(pid):
    with contextlib.suppress(ProcessLookupError, PermissionError):
        os.killpg(pid, signal.SIGKILL)


def _refuse_constant(text):
    raise ValueError(f"{text} is not JSON")


def _pairs(items):
    found = {}
    for key, value in items:
        if key in found:
            raise ValueError(f"the name {key[:40]!r} appears twice")
        found[key] = value
    return found


def _ask(command):
    """Run `TOOL --schema` and return its standard output, or raise InterfaceError. The tool gets no input, an empty
    scratch folder, a minimal environment and ten seconds. Its process group never outlives the answer."""
    if resolve(command[0]) is None:
        raise InterfaceError(f"the program {command[0]} was not found or cannot be run")
    scratch = tempfile.mkdtemp(prefix="mesh-schema-")
    try:
        env = {"PATH": search_path(), "HOME": os.path.expanduser("~"), "LANG": language(), "TMPDIR": scratch}
        try:
            proc = subprocess.Popen([*command, "--schema"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, cwd=scratch, env=env, start_new_session=True)
        except OSError as error:
            raise InterfaceError(f"--schema could not start the tool: {error.strerror or error}") from None
        out, err, problem = bytearray(), bytearray(), None
        try:
            deadline = time.monotonic() + SCHEMA_TIMEOUT
            with selectors.DefaultSelector() as pipes:
                pipes.register(proc.stdout, selectors.EVENT_READ, out)
                pipes.register(proc.stderr, selectors.EVENT_READ, err)
                while pipes.get_map() and problem is None:
                    left = deadline - time.monotonic()
                    if left <= 0:
                        problem = f"--schema did not answer within {SCHEMA_TIMEOUT:g} seconds"
                        break
                    events = pipes.select(min(left, 0.1))
                    for key, _ in events:
                        chunk = os.read(key.fd, 65536)
                        if not chunk:
                            pipes.unregister(key.fileobj)
                            continue
                        key.data.extend(chunk)
                        if key.data is err:
                            del err[:-SCHEMA_STDERR]
                        elif len(out) > SCHEMA_MAX:
                            problem = f"--schema printed more than {SCHEMA_MAX // 1024} KiB"
                    # The tool has ended and nothing more is coming: a child that holds the pipe ends with the group.
                    if not events and proc.poll() is not None:
                        break
            if problem is None:
                try:
                    proc.wait(timeout=max(deadline - time.monotonic(), 0.05))
                except subprocess.TimeoutExpired:
                    problem = f"--schema did not answer within {SCHEMA_TIMEOUT:g} seconds"
        finally:
            _kill_group(proc.pid)
            proc.wait()
            proc.stdout.close()
            proc.stderr.close()
        if problem:
            raise InterfaceError(problem)
        if proc.returncode != 0:
            last = next((line for line in reversed(err.decode(errors="replace").splitlines()) if line.strip()), "")
            how = f"exited with code {proc.returncode}" if proc.returncode > 0 else f"was ended by signal {-proc.returncode}"
            raise InterfaceError(f"--schema {how}" + (f": {last.strip()[:200]}" if last else ""))
        return bytes(out)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def _parse(raw):
    try:
        return json.loads(raw.decode(), parse_constant=_refuse_constant, object_pairs_hook=_pairs)
    except (ValueError, RecursionError) as error:
        raise InterfaceError(f"--schema did not print one JSON object ({str(error)[:120]})") from None


_cache, _lock = {}, threading.Lock()


def schema_of(command, cached=True):
    """The tool's schema as parsed JSON. A tool whose files did not change is not run again."""
    key = _watch(command)
    if cached:
        with _lock:
            if key in _cache:
                return _cache[key]
    data = _parse(_ask(command))
    with _lock:
        while len(_cache) >= CACHE_SIZE:
            _cache.pop(next(iter(_cache)))
        _cache[key] = data
    return data


def _label(command):
    return " ".join(command)[:160]


def load(config=None):
    errors, source = [], None
    if config is None:
        source = settings.path()
        try:
            config = settings.load()
        except settings.ConfigError as error:
            errors.append({"entry": "config.yaml", "error": str(error)})
            config = {}
    mesh = config.get("mesh") if isinstance(config, dict) else None
    entries = mesh.get("interfaces") if isinstance(mesh, dict) else None
    interfaces, commands = {}, []
    if entries is not None and not isinstance(entries, list):
        errors.append({"entry": "mesh.interfaces", "error": "must be a list of entries with a command"})
        entries = []
    home = os.path.expanduser("~")
    for position, entry in enumerate(entries or []):
        label = f"mesh.interfaces[{position}]"
        try:
            if not isinstance(entry, dict):
                raise InterfaceError("an entry is a mapping with a command")
            if entry.get("command") is None:
                raise InterfaceError("an entry needs a command: the tool")
            command = command_of(entry["command"], home)
            label = _label(command)
            commands.append(command)
            if position >= MAX_ENTRIES:
                raise InterfaceError(f"more than {MAX_ENTRIES} interfaces are not offered")
            _only(entry, ENTRY_KEYS, "")
            item = Interface(schema_of(command), entry, command, home)
            if item.name in interfaces:
                raise InterfaceError(f"the interface '{item.name}' is offered twice")
            interfaces[item.name] = item
        except InterfaceError as error:
            errors.append({"entry": label, "error": str(error)})
    return Catalog(interfaces, errors, _stamp(source, config, commands), (source, config, commands))


def check(config):
    """What is wrong with mesh.interfaces in this settings dict, one line each. It runs every tool."""
    return [f"mesh.interfaces {item['entry']}: {item['error']}" for item in load(config).errors]


def check_tool(command):
    """Ask one tool for its schema and validate it as the daemon will. A tool is a program, or a list with its arguments.
    Returns {"ok": bool, "problems": [text], "interface": what it offers, or None}. It always runs the tool again."""
    home = os.path.expanduser("~")
    try:
        argv = command_of(command, home)
        item = Interface(schema_of(argv, cached=False), {}, argv, home, strict=False)
    except InterfaceError as error:
        return {"ok": False, "problems": [str(error)], "interface": None}
    return {"ok": True, "problems": [], "interface": item.describe()}
