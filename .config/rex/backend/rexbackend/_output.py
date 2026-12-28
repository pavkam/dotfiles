"""One way for the command line tools to print: JSON by default, --human for people.

JSON is plain text with no colors, even on a terminal. --human prints something readable
that is colored only on a real terminal, never with NO_COLOR set or TERM=dumb.

    from rexbackend import _output as output
    output.add_flags(parser)               # on the root parser and on each subparser
    args, human = output.parse(parser)     # a usage error is a JSON error unless --human is given
    output.emit(data, human=human, text=styled_text)

Only the standard library is used.
"""
import argparse
import json
import os
import re
import sys
import unicodedata

ROLES = {"label": "36", "heading": "1", "ok": "32", "warn": "33", "error": "31", "muted": "2", "value": "94"}
_ESCAPES = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)?|\x1b[ -~]?")
_BREAKS = re.compile(r"[\t\n\r\v\f\x85\u2028\u2029]+")
_STYLES = re.compile(r"\x1b\[[0-9;]*m")


def add_flags(parser):
    """--human and --json on this parser. Their defaults are suppressed, so a flag given at
    any level is seen, and none given leaves the namespace without them."""
    parser.add_argument("--human", dest="output_human", action="store_true", default=argparse.SUPPRESS,
                        help="print readable text, colored on a terminal, instead of JSON")
    parser.add_argument("--json", dest="output_json", action="store_true", default=argparse.SUPPRESS,
                        help="accepted and ignored: JSON is the default, and --human wins")


def human(namespace):
    """True when --human was given at any level. --json is an alias of the default and never changes
    anything, so --human wins whatever the order."""
    return bool(getattr(namespace, "output_human", False))


def requested(argv):
    """Whether --human is among the arguments before a lone --, for an error that came before parsing."""
    arguments = list(argv)
    return "--human" in (arguments[:arguments.index("--")] if "--" in arguments else arguments)


def colored(stream):
    """Whether styles go to this stream: a terminal, without NO_COLOR and not with TERM=dumb."""
    if os.environ.get("NO_COLOR") or os.environ.get("TERM") == "dumb":
        return False
    try:
        return bool(stream.isatty())
    except (AttributeError, ValueError):
        return False


def clean(text):
    """Text from outside as one safe line: escape sequences, control and format characters
    (bidirectional overrides too, but not the zero width joiner) are removed, and white space becomes one space."""
    text = _BREAKS.sub(" ", _ESCAPES.sub("", str(text)))
    # The zero width joiner stays: emoji sequences need it.
    return "".join(c for c in text if c == "\u200d" or unicodedata.category(c) not in ("Cc", "Cf", "Cs", "Co", "Zl", "Zp"))


def paint(text, role="label", *, stream=None):
    """The text, cleaned, in the role's style when the stream (stdout by default) takes colors."""
    if role not in ROLES:
        raise ValueError("unknown role: %s" % role)
    text = clean(text)
    if not text or not colored(sys.stdout if stream is None else stream):
        return text
    return "\x1b[%sm%s\x1b[0m" % (ROLES[role], text)


def render(data, *, stream=None, indent=0):
    """Any JSON-like value as readable text: keys as labels, nested values indented."""
    pad, lines = "  " * indent, []

    def leaf(value):
        if isinstance(value, str) and ("\n" in value or "\r" in value):
            # Line breaks stay: each line is cleaned and painted alone, continuations are indented.
            shown = [paint(line, "value", stream=stream) for line in value.replace("\r\n", "\n").replace("\r", "\n").split("\n")]
            return ("\n" + pad + "  ").join(shown)
        if value is None or value in ([], {}, ()):
            return paint("-" if value is None else "none", "muted", stream=stream)
        if isinstance(value, bool):
            return paint("yes" if value else "no", "ok" if value else "muted", stream=stream)
        return paint(value, "value", stream=stream)

    def nested(value):
        return isinstance(value, (dict, list, tuple)) and len(value) > 0

    if not data and isinstance(data, (dict, list, tuple)):
        return pad + paint("none", "muted", stream=stream)
    items = data.items() if isinstance(data, dict) else [(None, item) for item in data] \
        if isinstance(data, (list, tuple)) else [(None, data)]
    for key, value in items:
        head = paint(key, "label", stream=stream) + ":" if key is not None else "-" if isinstance(data, (list, tuple)) else ""
        if nested(value):
            lines += [pad + head, render(value, stream=stream, indent=indent + 1)]
        else:
            lines.append(pad + (head + " " if head else "") + leaf(value))
    return "\n".join(lines)


def emit(data, *, human=False, text=None, error=False):
    """Print the data as one line of JSON on stdout, or with human the styled text (the generic
    rendering of the data without it), on stderr for an error. Output is flushed. The status is the caller's."""
    if not human:
        stream, output = sys.stdout, json.dumps(data, allow_nan=False)
    else:
        stream = sys.stderr if error else sys.stdout
        output = render(data, stream=stream) if text is None else str(text)
        if not colored(stream):
            output = _STYLES.sub("", output)
    print(output, file=stream, flush=True)


class UsageError(Exception):
    pass


class Parser(argparse.ArgumentParser):
    """An argument parser whose errors raise UsageError, for parse() to report. Subparsers inherit it."""

    def error(self, message):
        raise UsageError(message)


def fail(parser, message, human=False, status=2):
    """Report a usage error found after parsing, in the format asked for, and exit with the status."""
    message = clean(message)
    emit({"error": message}, human=human, error=True,
         text=paint("%s: error: %s" % (parser.prog, message), "error", stream=sys.stderr))
    raise SystemExit(status)


def parse(parser, argv=None, *, status=2):
    """(namespace, human). A usage error prints {"error": ...} on
    stdout, or a line on stderr with --human, and exits with the status. --help still prints text."""
    arguments = list(sys.argv[1:] if argv is None else argv)
    try:
        namespace = parser.parse_args(arguments)
        return namespace, human(namespace)
    except UsageError as failure:
        fail(parser, failure, requested(arguments), status)
