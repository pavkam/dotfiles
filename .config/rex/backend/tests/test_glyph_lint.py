"""The start menu's Python code writes no symbol of its own: icons, marks, arrows and key caps are kinds of the
registry in lib/ui/theme.lua (rexbackend/glyphs.py), as tests/glyph_lint_spec.lua demands of the Lua views.

Allowed in code: ASCII, the typography of prose (… — – “ ” ‘ ’), box drawing and block elements (U+2500-259F) and
braille (U+2800-28FF), which are drawing primitives, and the cat, which is a drawing. Comments and docstrings may say
anything. Escapes such as "\\uf002" count as the character they spell."""

import ast
import codecs
import io
from pathlib import Path
import re
import tokenize
import unicodedata
import unittest

DOTFILES = Path(__file__).resolve().parents[4]
FILES = ["shell/start-menu.py", ".config/rex/backend/rexbackend/start_menu.py"]
PROSE = set("…—–“”‘’")
ESCAPE = re.compile(r"\\(?:u[0-9a-fA-F]{4}|U[0-9a-fA-F]{8}|x[0-9a-fA-F]{2}|N\{[^}]+\})")


def drawing(char):
    code = ord(char)
    return 0x2500 <= code <= 0x259F or 0x2800 <= code <= 0x28FF or code == 0xFE0F


def allowed(char):
    return ord(char) < 0x80 or char in PROSE or drawing(char)


def spelled(text):
    """The characters a string token spells with escapes, and those it writes."""
    for match in ESCAPE.finditer(text):
        escape = match.group()
        yield unicodedata.lookup(escape[3:-1]) if escape[1] == "N" else codecs.decode(escape, "unicode_escape")
    yield from text


def skipped_lines(tree):
    """The lines of docstrings and of the cat's drawing."""
    lines = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)) and node.body:
            first = node.body[0]
            if isinstance(first, ast.Expr) and isinstance(first.value, ast.Constant) and isinstance(first.value.value, str):
                lines.update(range(first.lineno, first.end_lineno + 1))
        if isinstance(node, ast.ClassDef) and node.name == "Cat":
            lines.update(range(node.lineno, node.end_lineno + 1))
    return lines


def problems(source, name="source"):
    found, skip = [], skipped_lines(ast.parse(source))
    for token in tokenize.generate_tokens(io.StringIO(source).readline):
        if token.type == tokenize.COMMENT or token.start[0] in skip and token.end[0] in skip:
            continue
        if token.type in (tokenize.STRING, getattr(tokenize, "FSTRING_MIDDLE", -1)):
            for char in spelled(token.string):
                if not allowed(char):
                    found.append(f"{name}:{token.start[0]} writes {char!r} (U+{ord(char):04X}); use rexbackend.glyphs")
    return found


class GlyphLintTests(unittest.TestCase):
    def test_the_start_menu_takes_its_symbols_from_the_registry(self):
        for path in FILES:
            with self.subTest(path=path):
                self.assertEqual(problems((DOTFILES / path).read_text(encoding="utf-8"), path), [])

    def test_the_lint_sees_a_symbol_in_code_an_escape_and_an_f_string(self):
        self.assertEqual(len(problems('mark = "❯"\n')), 1)
        self.assertEqual(len(problems('mark = "\\uf002"\n')), 1)
        self.assertEqual(len(problems('mark = "\\U000f06a9"\n')), 1)
        self.assertEqual(len(problems('mark = "\\N{BULLET}"\n')), 1)
        self.assertEqual(len(problems('n = 1\nmark = f"{n} ↑"\n')), 1)

    def test_the_lint_lets_prose_drawing_comments_docstrings_and_the_cat_through(self):
        source = '''"""Docstring with ❯ and ⏎."""
# a comment with ● and ↑
line = "╭─ … “quoted” — ━ ⠙ ▏"
class Cat:
    """A cat ♥."""
    stars = "·✦✧"
def f():
    """Says → too."""
    return "ascii"
'''
        self.assertEqual(problems(source), [])


if __name__ == "__main__":
    unittest.main()
