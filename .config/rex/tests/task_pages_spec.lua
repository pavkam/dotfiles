-- Reading a long tab in batches, without a viewer.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local read = dofile(tasks.plugin .. "/pages.lua")

describe("A paged read", function()
  local rows, revision, asked, on_ask

  local function ask(cursor, limit)
    asked[#asked + 1] = { cursor = cursor, limit = limit }
    if on_ask then
      local reply, problem = on_ask(#asked)
      if reply or problem then return reply, problem end
    end
    local first, items = 1, {}
    for i, id in ipairs(rows) do if id == cursor then first = i + 1 end end
    for i = first, math.min(#rows, first + limit - 1) do items[#items + 1] = { id = rows[i] } end
    local last = items[#items]
    return { revision = revision, items = items, next_cursor = last and last.id ~= rows[#rows] and last.id or nil }
  end
  local function ids(page)
    local all = {}
    for i, item in ipairs(page.items) do all[i] = item.id end
    return all
  end
  local function range(first, last)
    local all = {}
    for id = first, last do all[#all + 1] = id end
    return all
  end

  before_each(function() rows, revision, asked, on_ask = range(1, 180), 1, {}, nil end)

  it("asks for at most 100 rows at a time and joins them", function()
    local page = read(ask, { rows = 130 })
    assert.are.same(range(1, 130), ids(page))
    assert.are.same({ { limit = 100 }, { cursor = 100, limit = 30 } }, asked)
    assert.are.equal(130, page.next_cursor)
  end)

  it("continues a snapshot with the next batch only", function()
    local page = read(ask, { rows = 50, prefix = read(ask, { rows = 25 }) })
    assert.are.same(range(1, 50), ids(page))
    assert.are.same({ cursor = 25, limit = 25 }, asked[2])
    assert.are.equal(2, #asked)
  end)

  it("starts again once when the board changed in between", function()
    local prefix = read(ask, { rows = 25 })
    rows, revision = range(0, 180), 2
    local page = read(ask, { rows = 50, prefix = prefix })
    assert.are.same(range(0, 49), ids(page))
    assert.are.equal(2, page.revision)
    -- The prefix itself is untouched, since it is still on screen.
    assert.are.equal(25, #prefix.items)
  end)

  it("gives up when the board keeps changing", function()
    on_ask = function() revision = revision + 1 end
    local page, problem = read(ask, { rows = 180 })
    assert.is_nil(page)
    assert.matches("Board changed while loading", problem)
  end)

  it("looks farther for a selected row that moved past the end, but not for a deleted one", function()
    rows = range(0, 180)
    local page = read(ask, { rows = 25, step = 25, anchor = function() return 25 end })
    assert.are.equal(50, #page.items)
    asked = {}
    page = read(ask, { rows = 25, step = 25, anchor = function() return 999 end })
    assert.are.equal(50, #page.items)
    assert.are.equal(2, #asked)
    page = read(ask, { rows = 25, step = 25, anchor = function() return nil end })
    assert.are.equal(25, #page.items)
  end)

  it("uses a first reply that has already arrived", function()
    local first = ask(nil, 25)
    first.activity, asked = { summary = "Claimed task" }, {}
    local page = read(ask, { rows = 25, first = first })
    assert.are.equal(0, #asked)
    assert.are.equal(25, #page.items)
    assert.is_nil(page.activity)
  end)

  it("passes on errors, a deleted project and a cursor that does not move", function()
    on_ask = function(count) if count == 2 then return nil, "Offline" end end
    assert.are.equal("Offline", select(2, read(ask, { rows = 180 })))
    on_ask = function() return { deleted = true } end
    assert.is_true(read(ask, { rows = 25 }).deleted)
    on_ask = function() return { revision = 1, items = { { id = 1 } }, next_cursor = 1 } end
    assert.are.equal("Invalid continuation cursor", select(2, read(ask, { rows = 25 })))
  end)
end)
