-- Glyph objects: the one way views put a symbol before, after or between text.
-- Run with: busted (from .config/rex)
local ui = dofile("lib/ui.lua")

describe("Glyph", function()
  local G = ui.glyphs
  local codex = utf8.char(0xF121)
  after_each(function() ui.set_icons(nil) end)

  it("is in a table by name, for every registered kind", function()
    for kind in pairs(ui.icons) do assert.is_true(ui.is_glyph(G[kind]), kind) end
    assert.equal(G.codex, ui.Glyph("codex"))
    assert.has_error(function() return G.nonsense end)
  end)

  it("brings its own room to the text after it", function()
    ui.set_icons("nerd")
    assert.equal(codex .. "  Fix it", G.codex + "Fix it") -- overhangs its cell in a Nerd Font
    assert.equal(utf8.char(0xF07B) .. " src", G.folder + "src")
    assert.equal("● 3", G.dirty + 3)
  end)

  it("needs no extra room in the other icon sets", function()
    ui.set_icons("unicode")
    assert.equal("⌘ Fix it", G.codex + "Fix it")
    ui.set_icons("ascii")
    assert.equal("C Fix it", G.codex + "Fix it")
  end)

  it("sits tight where it is registered so, as a key cap does", function()
    ui.set_icons("nerd")
    assert.equal("⌃R", G.key_ctrl + "R")
    ui.set_icons("ascii")
    assert.equal("^R", G.key_ctrl + "R")
  end)

  it("puts room on both sides between two texts, and carries on with a third", function()
    ui.set_icons("nerd")
    assert.equal("Title · Detail", "Title" + G.sep + "Detail")
    assert.equal("a → b · c", "a" + G.arrow_right + "b" + G.sep + "c")
    assert.equal("a ·", "a" + G.sep) -- nothing follows: no trailing room
  end)

  it("carries on even when the right side makes joins of its own", function()
    ui.set_icons("nerd")
    assert.equal("a · b → c", "a" + G.sep + ("b" + G.arrow_right + "c"))
    assert.equal("a · ⌃R to go", "a" + G.sep + (G.key_ctrl + "R to go"))
  end)

  it("keeps ordinary string arithmetic for numbers", function()
    assert.equal(5, "2" + "3")
    assert.has_error(function() return "a" + "b" end)
  end)

  it("follows the icon set when it was made before the set was chosen", function()
    local early = G.ahead
    ui.set_icons("ascii")
    assert.equal("^2", early .. 2)
    ui.set_icons("nerd")
    assert.equal("↑2", early .. 2)
  end)

  it("knows how wide it is, emoji included", function()
    ui.set_icons("nerd")
    assert.equal(2, G.clipboard:width())
    assert.equal(1, G.sep:width())
    assert.equal("📋 Tasks", G.clipboard + "Tasks")
  end)

  it("joins with .. without any room", function()
    ui.set_icons("nerd")
    assert.equal("↑2 ↓1", G.ahead .. 2 .. " " .. G.behind .. 1)
  end)

  it("gives a row that adds one space itself only the room beyond it", function()
    ui.set_icons("nerd")
    assert.equal(codex .. " ", G.codex:lead())
    assert.equal(utf8.char(0xF07B), G.folder:lead())
    assert.equal(codex .. "  ", G.codex:pad())
  end)

  it("is what ui.icon and the agent views use", function()
    ui.set_icons("nerd")
    assert.equal(G.codex:pad(), ui.icon("codex"))
    assert.equal(G.codex:pad() .. "planner", ui.identity("planner", "codex"))
  end)
end)
