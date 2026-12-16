"""Values shared by the file-backed tracker and its projections."""


class Failure(Exception):
    """A request error whose message reaches the caller as is."""


def fail(message):
    raise Failure(message)


def is_int(value):
    return type(value) is int


def number(value, name):
    if not is_int(value) or value <= 0:
        fail(name + " must be a positive integer")
    return value


def page_size(args):
    limit = args.get("limit")
    if limit is None:
        return 30
    number(limit, "limit")
    if limit > 100:
        fail("limit must be between 1 and 100")
    return limit


def version(item, args):
    if args.get("version") is not None and number(args["version"], "version") != item.get("version"):
        fail("Version changed. Read the item and retry")


MAX_INTEGER = 2 ** 63 - 1


def next_id(last):
    if last == MAX_INTEGER:
        fail("No more IDs available")
    return last + 1


def same(a, b):
    """Lua equality: numbers compare by value, booleans equal only booleans,
    tables (lists, objects) only themselves."""
    if a is None or b is None:
        return a is b
    if isinstance(a, bool) or isinstance(b, bool):
        return type(a) is type(b) and a == b
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return a == b
    if isinstance(a, (list, dict)) or isinstance(b, (list, dict)):
        return a is b
    return type(a) is type(b) and a == b


def assign(row, key, value):
    """row[key] = value, where a nil value removes the key as in Lua."""
    if value is None:
        row.pop(key, None)
    else:
        row[key] = value


def ordered(rows, less):
    """rows sorted by a Lua-style less-than function."""
    import functools

    def compare(a, b):
        if less(a, b):
            return -1
        if less(b, a):
            return 1
        return 0
    return sorted(rows, key=functools.cmp_to_key(compare))


def copy(row):
    return dict(row)


def pair(before, after):
    return [before, after]


def first(value, default):
    """Lua's `value or default` for values that are never false: only nil falls back."""
    return default if value is None else value


DEFAULTS = {
    "title": "", "description": "", "icon": "", "color": "", "status": "",
    "owner_block": "", "owner_agent": "", "owner_pane_name": "", "owner_program": "", "effective_status": "",
    "satisfied": 0, "completed": 0, "total": 0, "deleted": 0, "version": 0,
    "block_id": "", "agent": "", "pane_name": "", "pane_program": "", "priority": 0,
}

ITEM_NULLABLE = ("project", "lane", "parent", "superseded_by")
EVENT_NULLABLE = ("project", "lane", "parent")


def item_record(row):
    item = dict(row)
    for key in ITEM_NULLABLE:
        item[key] = row.get(key)
    return item


def event_row(row):
    event = dict(row)
    for key in EVENT_NULLABLE:
        event[key] = row.get(key)
    event["pane_name"] = first(event.get("pane_name"), "")
    return event


def event_record(row):
    event = event_row(row)
    event["changes"] = {
        key: {"before": change[0], "after": change[1]}
        for key, change in (row.get("changes") or {}).items()
    }
    return event


class Events:
    """Events by ID in order, and per item, rebuilt when the board changes."""

    def __init__(self):
        self.source, self.revision, self.all, self.by_item = None, None, [], {}


def events(db, item=None):
    index = db.index
    if index.source is not db.events or index.revision != db.revision:
        index.source, index.revision = db.events, db.revision
        index.all = sorted(db.events.values(), key=lambda e: e["id"])
        index.by_item = {}
        for event in index.all:
            index.by_item.setdefault(event.get("item"), []).append(event)
    if item is not None:
        return index.by_item.get(item, [])
    return index.all


def add_event(db, event):
    index = db.index
    if index.source is db.events and index.revision == db.revision:
        index.all.append(event)
        index.by_item.setdefault(event.get("item"), []).append(event)
        index.revision = event["id"]
    db.events[event["id"]] = event
    db.revision = event["id"]


WHITESPACE = frozenset(
    [32, 0x85, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000]
    + list(range(9, 14)) + list(range(28, 32)) + list(range(0x2000, 0x200B))
)
_SPACES = "".join(chr(c) for c in sorted(WHITESPACE))


def trim(text):
    return text.strip(_SPACES)


def collapse(text):
    return " ".join(_split(text))


def _split(text):
    words, word = [], []
    for char in text:
        if ord(char) in WHITESPACE:
            if word:
                words.append("".join(word))
                word = []
        else:
            word.append(char)
    if word:
        words.append("".join(word))
    return words


def prefix(text, length):
    if len(text) > length:
        return text[:length], True
    return text, False


def has_control(text):
    return any(ord(c) < 32 or 127 <= ord(c) <= 159 for c in text)


def clean(value, key):
    if not isinstance(value, str):
        fail(key + " must be text")
    if key == "pane_name":
        out, in_control = [], False
        for char in value:
            code = ord(char)
            control = code < 32 or 127 <= code <= 159
            if not control:
                out.append(char)
            elif not in_control:
                out.append(" ")
            in_control = control
        value = trim("".join(out))
        if len(value) > 1 and 0x2800 <= ord(value[0]) <= 0x28FF and ord(value[1]) in WHITESPACE:
            return trim(value[1:])
    elif key in ("title", "agent", "icon"):
        value = trim(value)
        if has_control(value):
            fail(key + " must be a single line")
        if key != "icon" and value == "":
            fail(key + " cannot be empty")
    elif key == "color" and value != "" and not _color(value):
        fail("color must be #RRGGBB or empty")
    return value


def _color(value):
    return len(value) == 7 and value[0] == "#" and all(c in "0123456789abcdefABCDEF" for c in value[1:])


def casefold(text):
    if text.isascii():
        return text.lower()
    return text.casefold()


def lua_string(value):
    """tostring() as Lua 5.4 writes numbers and booleans."""
    if value is True:
        return "true"
    if value is False:
        return "false"
    if value is None:
        return "nil"
    if isinstance(value, float):
        if value != value:
            return "nan" if str(value) == "nan" else "-nan"
        if value in (float("inf"), float("-inf")):
            return "inf" if value > 0 else "-inf"
        text = "%.14g" % value
        if all(c in "-0123456789" for c in text):
            text += ".0"
        return text
    return str(value)


def utf8_ok(data):
    try:
        data.decode("utf-8")
        return True
    except UnicodeDecodeError:
        return False
