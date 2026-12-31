-- Eased values go away with the widget that shows them. Rex runs GopherLua, which
-- has no weak tables, so the toolkit is loaded here without them too.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")

describe("Eased values", function()
  local ui, clock, real_os, real_rex

  before_each(function()
    real_os, real_rex, clock = os, rawget(_G, "rex"), 100
    local weak = setmetatable
    _G.rex = { args = {} }
    _G.os = setmetatable({ clock = function() return clock end }, { __index = real_os })
    _G.setmetatable = function(t, meta)
      if type(meta) == "table" and rawget(meta, "__mode") then return t end
      return weak(t, meta)
    end
    local ok, loaded = pcall(dofile, tasks.root .. "/lib/ui.lua")
    _G.setmetatable = weak
    assert(ok, loaded)
    ui = loaded
    ui.set_motion(true)
  end)
  after_each(function() _G.os, _G.rex = real_os, real_rex end)

  local function count(t)
    collectgarbage()
    collectgarbage()
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
  end
  local function meter(value) return ui.progress{ value = value } end
  local function draw(widget) return (ui.compose(widget, 30, 1)[1]:gsub("\27%[[%d;]*m", "")) end

  it("leaves nothing of a widget that is gone, whether its value moved or not", function()
    local seen = setmetatable({}, { __mode = "k" })
    for i = 1, 50 do
      local bar = meter(0.1)
      seen[bar] = true
      draw(bar)
      if i % 2 == 0 then
        bar.value = 0.9
        draw(bar)
      end
    end
    assert.is_true(ui.values_moving())
    clock = clock + 1
    assert.is_false(ui.values_moving())
    assert.equal(0, count(seen))
  end)

  it("frees a widget that is gone while another one keeps moving", function()
    local busy, seen = {}, setmetatable({}, { __mode = "k" })
    ui.animate_value(busy, 0)
    for i = 1, 20 do
      local key = {}
      seen[key] = true
      ui.animate_value(key, 0)
      ui.animate_value(key, 1)
      ui.animate_value(busy, i)
      clock = clock + 0.3
      assert.is_true(ui.values_moving())
    end
    assert.is_true(count(seen) <= 2)
  end)

  it("eases a widget again after a long rest, from the value it showed", function()
    local bar = meter(0.2)
    assert.truthy(draw(bar):find(" 20%", 1, true))
    clock = clock + 3600
    assert.is_false(ui.values_moving())
    bar.value = 0.8
    assert.truthy(draw(bar):find(" 20%", 1, true))
    clock = clock + 0.1
    local percent = tonumber(draw(bar):match("(%d+)%%"))
    assert.is_true(percent > 20 and percent < 80)
    assert.is_true(ui.values_moving())
    clock = clock + 1
    assert.truthy(draw(bar):find(" 80%", 1, true))
    assert.is_false(ui.values_moving())
  end)

  it("keeps two widgets and a named value apart", function()
    local one, two = {}, {}
    for _, key in ipairs({ one, two }) do ui.animate_value(key, 0) end
    ui.animate_value("cpu", 0)
    ui.animate_value(one, 1)
    ui.animate_value("cpu", 10)
    clock = clock + 0.1
    assert.equal(0, ui.animate_value(two, 0))
    local eased = ui.animate_value("cpu", 10)
    assert.is_true(eased > 0 and eased < 10)
    clock = clock + 1
    assert.equal(1, ui.animate_value(one, 1))
    assert.equal(10, ui.animate_value("cpu", 10))
    assert.is_false(ui.values_moving())
  end)

  it("jumps with reduced motion, also in the middle of a move", function()
    local key = {}
    ui.animate_value(key, 0)
    ui.animate_value(key, 1)
    ui.set_motion(false)
    assert.equal(0.5, ui.animate_value(key, 0.5))
    assert.is_false(ui.values_moving())
    ui.set_motion(true)
    ui.animate_value(key, 1)
    assert.is_true(ui.values_moving())
  end)
end)
