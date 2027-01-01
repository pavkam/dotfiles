"""glyphs.py reads the one table of symbols, the registry in lib/ui/theme.lua: it must agree with what Lua makes of it."""

import json
from pathlib import Path
import shutil
import subprocess
import sys
import unittest

BACKEND = Path(__file__).resolve().parents[1]
REX = BACKEND.parent
sys.path.insert(0, str(BACKEND))

from rexbackend import glyphs  # noqa: E402

DUMP = r"""
local ui = dofile("lib/ui.lua")
local function codepoints(text)
  local list = {}
  for _, code in utf8.codes(text) do list[#list + 1] = code end
  return "[" .. table.concat(list, ",") .. "]"
end
local kinds = {}
for kind in pairs(ui.icons) do kinds[#kinds + 1] = kind end
table.sort(kinds)
local out = {}
for _, kind in ipairs(kinds) do
  local glyphs, space = ui.icons[kind], ui.icon_space[kind]
  out[#out + 1] = string.format('"%s":{"glyphs":[%s,%s,%s],"space":{"nerd":[%d,%d],"unicode":[%d,%d],"ascii":[%d,%d]}}', kind,
    codepoints(glyphs[1]), codepoints(glyphs[2]), codepoints(glyphs[3]),
    space.nerd[1], space.nerd[2], space.unicode[1], space.unicode[2], space.ascii[1], space.ascii[2])
end
io.write("{", table.concat(out, ","), "}")
"""


def registry_source(body):
    return "for kind, glyphs in pairs({\n" + body + "\n}) do ui.register_icon(kind, glyphs[1])"


class ParserTests(unittest.TestCase):
    def parse(self, body):
        return glyphs.parse(registry_source(body))

    def test_a_number_is_a_nerd_font_codepoint_and_the_rest_are_strings(self):
        kind = self.parse('codex = { 0xF121, "⌘", "C", room = 1 },')["codex"]
        self.assertEqual(kind.glyphs, {"nerd": "\uf121", "unicode": "⌘", "ascii": "C"})
        self.assertEqual(kind.codepoint, 0xF121)
        self.assertIsNone(self.parse('pi = { "π", "π", "p" },')["pi"].codepoint)

    def test_codepoints_beyond_the_plane_are_one_character(self):
        self.assertEqual(self.parse('tcp = { 0xF0200, "⇄", "T" },')["tcp"].glyphs["nerd"], "\U000f0200")

    def test_a_name_may_be_quoted_for_a_lua_keyword(self):
        kinds = self.parse('["local"] = { 0xF109, "⌂", "~" }, host = { 0xF233, "⌂", "@" },')
        self.assertEqual(list(kinds), ["local", "host"])

    def test_decimal_escapes_spell_utf8_bytes(self):
        kind = self.parse(r'new_folder = { "\243\176\137\151", "⊞", "+" },')["new_folder"]
        self.assertEqual(kind.glyphs["nerd"], "\U000f0257")

    def test_other_escapes_and_emoji_with_selectors(self):
        kinds = self.parse(r'x = { "\u{1F4CB}", "\x41\n", "\"" }, pencil_tip = { "✏️", "✏️", "e" },')
        self.assertEqual(list(kinds["x"].glyphs.values()), ["\U0001f4cb", "A\n", '"'])
        self.assertEqual(kinds["pencil_tip"].glyphs["nerd"], "\u270f\ufe0f")

    def test_an_entry_may_span_lines_and_comments_are_skipped(self):
        kinds = self.parse('''
  -- Marks that stand in text: "● 3", { 0xF000, "x", "y" }
  dirty = { "●", "*",
            "*" },   -- trailing comment with a = { sign
  running = {
    "●", "●", "*", after = 2,
  },
''')
        self.assertEqual(list(kinds), ["dirty", "running"])
        self.assertEqual(kinds["running"].space["ascii"], (1, 2))

    def test_spacing_defaults_to_one_each_side(self):
        kind = self.parse('folder = { 0xF07B, "▸", "/" },')["folder"]
        self.assertEqual(kind.space, {"nerd": (1, 1), "unicode": (1, 1), "ascii": (1, 1)})

    def test_room_is_older_spelling_of_nerd_after(self):
        kinds = self.parse('codex = { 0xF121, "⌘", "C", room = 1 }, big = { 0xF000, "x", "y", room = 2 },')
        self.assertEqual(kinds["codex"].space, {"nerd": (1, 2), "unicode": (1, 1), "ascii": (1, 1)})
        self.assertEqual(kinds["big"].space["nerd"], (1, 3))

    def test_a_key_cap_sits_tight_with_after_zero(self):
        kinds = self.parse('key_ctrl = { "⌃", "⌃", "^", after = 0 }, key_alt = { "⌥", "⌥", "Alt+", after = 0 },')
        for name in ("key_ctrl", "key_alt"):
            self.assertEqual(kinds[name].space, {"nerd": (1, 0), "unicode": (1, 0), "ascii": (1, 0)})

    def test_nerd_spacing_and_before_are_spelled_apart(self):
        kinds = self.parse('a = { 0xE0B0, "›", ">", before = 0, after = 0 }, b = { 0xF000, "x", "y", nerd_before = 2, nerd_after = 3 },')
        self.assertEqual(kinds["a"].space["nerd"], (0, 0))
        self.assertEqual(kinds["b"].space, {"nerd": (2, 3), "unicode": (1, 1), "ascii": (1, 1)})

    def test_nerd_after_wins_over_room(self):
        self.assertEqual(self.parse('a = { 0xF000, "x", "y", room = 1, nerd_after = 0 },')["a"].space["nerd"], (1, 0))

    def test_a_glyph_is_needed_in_every_set(self):
        with self.assertRaises(ValueError):
            self.parse('a = { 0xF000, "x" },')
        with self.assertRaises(ValueError):
            self.parse('a = { 0xF000, "", "y" },')

    def test_an_escape_it_cannot_read_is_an_error(self):
        with self.assertRaises(ValueError):
            self.parse(r'a = { "\q", "x", "y" },')


class ApiTests(unittest.TestCase):
    def test_text_pad_join_and_between_follow_the_spacing_of_the_kind(self):
        self.assertEqual(glyphs.text("codex", "nerd"), "\uf121")
        self.assertEqual(glyphs.pad("codex", "nerd"), "\uf121  ")
        self.assertEqual(glyphs.pad("codex", "unicode"), "⌘ ")
        self.assertEqual(glyphs.join("codex", "Fix it", "ascii"), "C Fix it")
        self.assertEqual(glyphs.join("key_ctrl", "R", "nerd"), "⌃R")
        self.assertEqual(glyphs.between("sep", "a", "b", "unicode"), "a · b")
        self.assertEqual(glyphs.between("arrow_right", "a", "b", "ascii"), "a -> b")

    def test_a_kind_or_set_that_does_not_exist_is_an_error(self):
        with self.assertRaises(KeyError):
            glyphs.text("nonsense")
        with self.assertRaises(ValueError):
            glyphs.text("codex", "emoji")

    def test_an_icon_is_a_registry_name_or_a_glyph_as_it_is(self):
        self.assertEqual(glyphs.icon("folder", "unicode"), "▸")
        self.assertEqual(glyphs.icon("\uf019", "nerd"), "\uf019")
        self.assertEqual(glyphs.icon("zz", "nerd"), "zz")

    def test_the_icons_setting_chooses_nerd_or_unicode(self):
        self.assertEqual((glyphs.icon_set(True), glyphs.icon_set(False)), ("nerd", "unicode"))

    def test_the_projects_of_the_start_menu_have_their_plain_markers_in_both_plain_sets(self):
        plain = dict(expo="rn", typescript="ts", javascript="js", rust="rs", go="go", python="py", dotnet="cs", swift="sw",
                     kotlin="kt", java="jv", ruby="rb", php="php", terraform="tf", c="c", docker="dk", docs="md", git="git")
        for name, marker in plain.items():
            with self.subTest(kind=name):
                self.assertEqual((glyphs.text("proj_" + name, "unicode"), glyphs.text("proj_" + name, "ascii")), (marker, marker))
                self.assertEqual(glyphs.pad("proj_" + name, "unicode"), marker + "  ")
                self.assertIsNotNone(glyphs.kind("proj_" + name).codepoint)

    def test_every_kind_has_the_three_sets(self):
        self.assertIn("codex", glyphs.KINDS)
        for name, kind in glyphs.REGISTRY.items():
            self.assertEqual(set(kind.glyphs), set(glyphs.SETS), name)


@unittest.skipUnless(shutil.which("lua"), "needs lua")
class RegistryTests(unittest.TestCase):
    """The parser and Lua's own table agree on every kind, in every set."""

    @classmethod
    def setUpClass(cls):
        run = subprocess.run(["lua", "-e", DUMP], cwd=REX, capture_output=True, text=True, timeout=60)
        if run.returncode != 0:
            raise unittest.SkipTest("lua can't load lib/ui.lua: " + run.stderr.strip()[:200])
        cls.lua = json.loads(run.stdout)

    def test_the_same_kinds(self):
        self.assertEqual(sorted(glyphs.REGISTRY), sorted(self.lua))
        self.assertGreater(len(self.lua), 200)

    def test_the_same_glyphs_in_every_set(self):
        for name, expected in self.lua.items():
            with self.subTest(kind=name):
                theirs = [glyphs.text(name, s) for s in glyphs.SETS]
                self.assertEqual(theirs, ["".join(map(chr, cps)) for cps in expected["glyphs"]])

    def test_the_same_room_in_every_set(self):
        for name, expected in self.lua.items():
            with self.subTest(kind=name):
                self.assertEqual({s: list(glyphs.space(name, s)) for s in glyphs.SETS}, expected["space"])

    def test_a_number_is_the_first_character_of_the_nerd_glyph(self):
        for name, kind in glyphs.REGISTRY.items():
            if kind.codepoint is not None:
                self.assertEqual(ord(kind.glyphs["nerd"]), kind.codepoint, name)
                self.assertEqual(len(kind.glyphs["nerd"]), 1, name)


if __name__ == "__main__":
    unittest.main()
