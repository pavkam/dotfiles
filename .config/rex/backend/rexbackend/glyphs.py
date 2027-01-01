"""The glyph registry of lib/ui/theme.lua, read for Python.

There is one table of symbols: the kinds registered in theme.lua, each with a Nerd Font, a unicode and an ascii
glyph and the room it wants around it (lib/ui/glyph.lua). Lua views draw them through ui.glyphs. Python reads
the same file, so the terminal menu and the Rex viewer show the same symbol for the same kind.

  text("branch", "nerd")             the bare glyph
  pad("branch", "nerd")              the glyph and the room it wants after it
  join("branch", "main", "nerd")     glyph, room, text
  between("sep", "a", "b", "unicode")  text, room, glyph, room, text: "a · b"
  icon("folder", "nerd")             a registry name as its glyph, anything else as the literal glyph it is
  icon_set(True)                     "nerd" for icons: true, "unicode" for icons: false

Only the standard library is used: the registry is parsed, not run. Kinds and sets are spelled as in Lua.
"""
import os

from . import settings

SETS = ("nerd", "unicode", "ascii")
THEME = os.path.join(settings.DOTFILES, ".config", "rex", "lib", "ui", "theme.lua")
_START, _END = "for kind, glyphs in pairs({", "}) do ui.register_icon("
_ESCAPES = {"n": 10, "t": 9, "r": 13, "a": 7, "b": 8, "f": 12, "v": 11, "\\": 92, '"': 34, "'": 39, "\n": 10}


class Kind:
    """One registered kind: its glyph in each set, the spaces around it, and the Nerd Font codepoint if it has one."""

    def __init__(self, name, nerd, unicode, ascii, spec):
        self.name = name
        self.codepoint = nerd if isinstance(nerd, int) else None
        self.glyphs = {"nerd": chr(nerd) if isinstance(nerd, int) else nerd, "unicode": unicode, "ascii": ascii}
        for glyph in self.glyphs.values():
            if not isinstance(glyph, str) or not glyph:
                raise ValueError(f"Icon {name} needs a glyph in every set")
        before, after = _field(spec, "before", 1), _field(spec, "after", 1)
        nerd_after = spec.get("nerd_after")
        if nerd_after is None:
            nerd_after = 1 + spec["room"] if spec.get("room") is not None else after
        self.space = {"nerd": (_field(spec, "nerd_before", before), nerd_after), "unicode": (before, after), "ascii": (before, after)}

    def __repr__(self):
        return f"Kind({self.name!r}, {self.glyphs!r}, {self.space!r})"


def _field(spec, name, default):
    return default if spec.get(name) is None else spec[name]


def _lua_string(source, at):
    """The string literal at source[at] (a quote) and where it ends. Escapes may spell UTF-8 bytes."""
    quote, data, i = source[at], bytearray(), at + 1
    while source[i] != quote:
        c = source[i]
        if c != "\\":
            data += c.encode("utf-8")
            i += 1
            continue
        c = source[i + 1]
        if c.isdigit():                              # \ddd: a byte, up to three digits
            j = i + 1
            while j < i + 4 and source[j].isdigit():
                j += 1
            data.append(int(source[i + 1:j]))
            i = j
        elif c == "x":
            data.append(int(source[i + 2:i + 4], 16))
            i += 4
        elif c == "u":                               # \u{XXX}
            end = source.index("}", i)
            data += chr(int(source[i + 3:end], 16)).encode("utf-8")
            i = end + 1
        elif c in _ESCAPES:
            data.append(_ESCAPES[c])
            i += 2
        else:
            raise ValueError(f"Unsupported escape \\{c} in theme.lua")
    return data.decode("utf-8"), i + 1


def _skip(source, i):
    """Past blanks, commas and comments."""
    while i < len(source):
        if source[i] in " \t\r\n,":
            i += 1
        elif source.startswith("--", i):
            i = source.find("\n", i)
            i = len(source) if i < 0 else i
        else:
            break
    return i


def _value(source, i):
    if source[i] in "\"'":
        return _lua_string(source, i)
    end = i
    while end < len(source) and (source[end].isalnum() or source[end] in "_.-"):
        end += 1
    word = source[i:end]
    if not word:
        raise ValueError(f"Unexpected {source[i]!r} in theme.lua")
    try:
        return int(word, 16 if word.lower().startswith(("0x", "-0x")) else 10), end
    except ValueError:
        raise ValueError(f"Unsupported value {word} in theme.lua") from None


def _key(source, i):
    """The name of an entry: kind = or ["kind"] =, where it ends."""
    if source[i] == "[":
        name, i = _lua_string(source, i + 1)
        i = _skip(source, i)
        if source[i] != "]":
            raise ValueError("Expected ] in theme.lua")
        i += 1
    else:
        end = i
        while source[end].isalnum() or source[end] == "_":
            end += 1
        name, i = source[i:end], end
    i = _skip(source, i)
    if source[i] != "=":
        raise ValueError(f"Expected = after {name} in theme.lua")
    return name, _skip(source, i + 1)


def parse(source):
    """The registry in theme.lua's source: {kind: Kind}, in the order of the file."""
    start = source.index(_START) + len(_START)
    end = source.index(_END, start)
    body, i, found = source[start:end], 0, {}
    while True:
        i = _skip(body, i)
        if i >= len(body):
            return found
        name, i = _key(body, i)
        if body[i] != "{":
            raise ValueError(f"Expected {{ after {name} in theme.lua")
        i, positional, spec = _skip(body, i + 1), [], {}
        while body[i] != "}":
            if body[i] in "\"'" or body[i].isdigit():
                value, i = _value(body, i)
                positional.append(value)
            else:
                field, i = _key(body, i)
                spec[field], i = _value(body, i)
            i = _skip(body, i)
        i += 1
        if len(positional) != 3:
            raise ValueError(f"Icon {name} needs three glyphs")
        found[name] = Kind(name, *positional, spec)


_cache = {}


def registry():
    """Every registered kind by name, read from theme.lua once."""
    if not _cache:
        with open(THEME, encoding="utf-8") as f:
            _cache.update(parse(f.read()))
    return _cache


def __getattr__(name):
    if name == "REGISTRY":
        return registry()
    if name == "KINDS":
        return tuple(registry())
    raise AttributeError(name)


def kind(name):
    try:
        return registry()[name]
    except KeyError:
        raise KeyError(f"Unknown icon {name}") from None


def icon_set(icons):
    """The set for a menu's icons setting: true is the Nerd Font set, false the unicode one."""
    return "nerd" if icons else "unicode"


def _set(value):
    if value not in SETS:
        raise ValueError(f"Expected an icon set: {', '.join(SETS)}")
    return value


def text(name, set="nerd"):
    """The bare glyph of a kind."""
    return kind(name).glyphs[_set(set)]


def space(name, set="nerd"):
    """(before, after): the spaces a glyph wants around it."""
    return kind(name).space[_set(set)]


def _blanks(n):
    return " " * max(0, min(n, 3))


def pad(name, set="nerd"):
    """The glyph and the room it wants after it."""
    return text(name, set) + _blanks(space(name, set)[1])


def join(name, string, set="nerd"):
    """Glyph, room, text."""
    return pad(name, set) + str(string)


def between(name, left, right, set="nerd"):
    """Text, room, glyph, room, text."""
    before, after = space(name, set)
    return str(left) + _blanks(before) + text(name, set) + _blanks(after) + str(right)


def icon(value, set="nerd"):
    """What a setting's icon is: a registry name gives its glyph, anything else is a glyph to show as it is."""
    return text(value, set) if value in registry() else str(value)
