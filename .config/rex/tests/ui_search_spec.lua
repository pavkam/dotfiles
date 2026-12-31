-- Source search: what happens to the results when a read fails.
-- Run with: busted (from .config/rex)
local ui = dofile("lib/ui.lua")

describe("a source search", function()
  local app, asked, clock
  before_each(function()
    clock, asked = os.clock(), {}
    local list = ui.list{ items = { { id = "row", label = "loaded row" } } }
    list.source_search = { title = "All rows", open = function() end,
      run = function(_, query, cursor, done) asked[#asked + 1] = { query = query, cursor = cursor, done = done } end }
    app = ui.app{ body = list, focus = list, search = list, hints = { ui.close_hint },
      host = { exec = {}, call = function() return {} end } }
  end)
  local function screen()
    return (table.concat((app:frame(70, 12)), "\n"):gsub("\27%[[%d;]*m", ""))
  end
  local function has(words) assert(screen():find(words, 1, true), "Missing " .. words .. " in\n" .. screen()) end
  local function lacks(words) assert(not screen():find(words, 1, true), words .. " in\n" .. screen()) end
  local function due()
    clock = clock + 5
    app:poll_source(clock)
    return asked[#asked]
  end
  local function rows(...)
    local items = {}
    for i, name in ipairs({ ... }) do items[i] = { id = name, label = name } end
    return items
  end
  local function search(text)
    screen()
    app:handle("text", "/")
    app:handle("text", text)
    return due()
  end

  it("keeps the rows when the same search fails again, and recovers", function()
    search("a").done(rows("alpha", "anvil", "atlas"))
    has("alpha")
    app:handle("down")
    app:handle("refresh")
    has("anvil") -- also while it reads
    assert.equal("anvil", app.source:current().id)
    asked[#asked].done(nil, "host is away")
    has("anvil")
    has("host is away")
    has("to retry")
    assert.equal("anvil", app.source:current().id) -- and it can be opened
    app:handle("refresh")
    lacks("host is away")
    asked[#asked].done(rows("alpha", "anvil", "axis"))
    has("axis")
    assert.equal("anvil", app.source:current().id)
  end)

  it("clears the rows when another search fails", function()
    search("a").done(rows("alpha"))
    app:handle("text", "l")
    due().done(nil, "host is away")
    lacks("alpha")
    has("Search failed")
    has("host is away")
    assert.is_nil(app.source:current())
    app:handle("refresh")
    asked[#asked].done(nil, "still away")
    has("Search failed")
    app:handle("refresh")
    asked[#asked].done(rows("alpha"))
    has("alpha")
  end)

  it("clears them when an option changed what is searched", function()
    search("a").done(rows("alpha"))
    app.source:schedule() -- as a toggle for hidden rows does
    due().done(nil, "host is away")
    lacks("alpha")
    has("Search failed")
  end)

  it("keeps the next page within reach after a failed retry", function()
    search("a").done(rows("alpha"), nil, "page 2")
    app:handle("refresh")
    asked[#asked].done(nil, "host is away")
    app:handle("down")
    app:handle("open")
    assert.equal("page 2", asked[#asked].cursor)
    asked[#asked].done(rows("beta"))
    has("alpha")
    has("beta")
  end)

  it("takes no late answer of an older search", function()
    local old = search("a")
    app:handle("text", "l")
    local new = due()
    new.done(rows("alps"))
    old.done(rows("ant"))
    has("alps")
    lacks("ant")
  end)
end)
