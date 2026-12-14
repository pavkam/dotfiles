"""JSON in the exact bytes the Lua store wrote, so board documents, their
fingerprints and replies stay identical across the port.

Board documents and state are pretty-printed with sorted keys and two-space
indents; wire replies are compact with sorted keys. Comment front matter keeps
decoded member order.
"""
import json
import re


class Error(ValueError):
    pass


def _constant(name):
    raise Error("Non-finite JSON number")


def _float(literal):
    value = float(literal)
    if value in (float("inf"), float("-inf")):
        raise Error("JSON number out of range")
    return value


def decode(text):
    if isinstance(text, bytes):
        try:
            text = text.decode("utf-8")
        except UnicodeDecodeError:
            raise Error("Invalid UTF-8 in JSON string")
    if not isinstance(text, str):
        raise Error("Expected JSON text")
    try:
        value = json.loads(text, parse_constant=_constant, parse_float=_float)
    except json.JSONDecodeError as error:
        raise Error("%s at byte %d" % (error.msg, error.pos + 1))
    if _SURROGATE.search(text):
        _check_text(value)
    return value


# An escaped surrogate must be half of a pair; json accepts lone ones.
_SURROGATE = re.compile(r"\\u[dD][89a-fA-F]")


def _check_text(value):
    if isinstance(value, str):
        try:
            value.encode("utf-8")
        except UnicodeEncodeError:
            raise Error("Unexpected surrogate in JSON string")
    elif isinstance(value, list):
        for entry in value:
            _check_text(entry)
    elif isinstance(value, dict):
        for key, entry in value.items():
            _check_text(key)
            _check_text(entry)


def encode(value, pretty=False):
    try:
        if pretty:
            return json.dumps(value, indent=2, sort_keys=True, ensure_ascii=False, allow_nan=False)
        return json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
    except ValueError as error:
        raise Error(str(error))


def inline(value):
    """One line with ", " and ": ", keeping decoded member order."""
    return json.dumps(value, ensure_ascii=False, allow_nan=False)


def is_object(value):
    return isinstance(value, dict)
