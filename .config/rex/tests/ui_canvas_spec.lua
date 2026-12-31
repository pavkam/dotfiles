-- Rows of boxes side by side: layouts, the search bar, overlays and transitions
-- all go through the canvas in lib/ui/compose.lua.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")

describe("The canvas", function()
  local ui, old_rex, old_clock, clock

  local function plain(text) return (text:gsub("\27%[[%d;]*m", "")) end
  before_each(function()
    old_rex, old_clock, clock = rawget(_G, "rex"), os.clock, 100
    _G.rex = { args = {} }
    ui = dofile(tasks.root .. "/lib/ui.lua")
    ui.set_motion(true)
    os.clock = function() return clock end
  end)
  after_each(function() _G.rex, os.clock = old_rex, old_clock end)

  local function blinking(text)
    return ui.widget({ focusable = false, text = text }, {
      draw = function(self) return { self.text } end,
      overlay = function(self, lines)
        lines[1] = self.lit or lines[1]
        return self.lit ~= nil
      end,
    })
  end

  it("fills gaps, missing lines and the end of a row", function()
    local canvas = ui.canvas()
    canvas:put({ x = 3, y = 1, w = 2, h = 2 }, { "ab" })
    canvas:put({ x = 6, y = 1, w = 1, h = 1 }, { "c" })
    assert.are.equal("  ab c", canvas:line(1))
    assert.are.equal("  ab c  ", canvas:line(1, 8))
    assert.are.equal("    ", canvas:line(2))
    assert.are.equal("", canvas:line(3))
    assert.are.equal("   ", canvas:line(3, 3))
  end)

  it("changes one box and leaves its neighbours, or a row that something else has written", function()
    local canvas, frame = ui.canvas(true), {}
    local left, right = { x = 1, y = 1, w = 2, h = 2 }, { x = 4, y = 1, w = 2, h = 2 }
    canvas:put(left, { "aa", "aa" })
    canvas:put(right, { "bb", "bb" })
    canvas:write(frame)
    assert.is_true(canvas:replace(frame, right, 1, "cc"))
    assert.is_false(canvas:replace(frame, right, 1, "cc"))
    assert.is_true(canvas:replace(frame, left, 2, nil))
    assert.are.same({ "aa cc", "   bb" }, frame)
    frame[1] = "notice"
    assert.is_false(canvas:replace(frame, left, 1, "dd"))
    assert.are.equal("notice", frame[1])
  end)

  it("draws an overlay beside another widget, and puts the drawn cells back", function()
    local left = blinking("on ")
    left.width = 3
    local app = ui.app{ body = ui.row{ left, ui.label{ text = "still" } } }
    local frame = app:frame(9, 3)
    assert.are.equal("on still ", plain(frame[1]))
    left.lit = "off"
    assert.is_true(app:animate(frame, clock))
    assert.are.equal("offstill ", plain(frame[1]))
    left.lit = nil
    assert.is_true(app:animate(frame, clock))
    assert.are.equal("on still ", plain(frame[1]))
  end)

  it("puts the search bar on a row of its own or at the end of the header", function()
    for _, inline in ipairs({ false, true }) do
      local list = ui.list{ items = { { id = 1, label = "alpha" }, { id = 2, label = "beta" } } }
      local header = ui.label{ text = "Header", height = 1, search_header = inline }
      local app = ui.app{ body = ui.column{ header, list }, focus = list, search = list, icons = false }
      app:frame(40, 8)
      app:handle("insert", "a")
      for _, w in ipairs({ 1, 7, 8, 20, 40, 90 }) do
        local frame = app:frame(w, 8)
        for y = 1, app.footer_offset do assert.are.equal(w, ui.width(plain(frame[y] or "")), w .. " cells, row " .. y) end
        if w >= 20 then
          assert.are.equal(inline, plain(frame[1]):find("Header", 1, true) ~= nil)
          assert.truthy(plain(frame[1]):find("a", app.search_x, true))
        end
      end
    end
  end)

  it("tints only the widget that changed", function()
    local left, right = ui.label{ text = "one", width = 5 }, ui.label{ text = "two" }
    local app, motion = ui.app{ body = ui.row{ left, right } }, ui.transitions()
    local frame = app:frame(12, 3)
    motion:observe(app, 12, 3, clock)
    left.text = "new"
    clock = clock + 1
    frame = app:frame(12, 3)
    motion:observe(app, 12, 3, clock)
    local shown = motion:paint(frame, clock)
    assert.are_not.equal(frame[1], shown[1])
    assert.are.equal(plain(frame[1]), plain(shown[1]))
    local cells = ui.compose(right, 7, 1)[1]
    assert.are.equal(cells, shown[1]:sub(-#cells))
  end)
end)
