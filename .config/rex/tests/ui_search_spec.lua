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

  it("takes the newer copy of a row from a later page, and keeps the chosen row", function()
    local known = { { id = "alpha", label = "alpha known" }, { id = "beta", label = "beta known" } }
    search("a").done(known, "away", "page 1")
    has("away")
    app:handle("down")
    app:handle("refresh")
    assert.equal("page 1", asked[#asked].cursor)
    asked[#asked].done({ { id = "beta", label = "beta fresh" }, { id = "delta", label = "delta" } })
    has("alpha known")
    has("beta fresh")
    lacks("beta known")
    has("delta")
    assert.equal("beta", app.source:current().id)
  end)

  it("rests under a dialog, and takes its answer afterwards", function()
    local reads = 0
    local job = { running = function(self) return not self.result end, wait = function(self) return self.result end,
      kill = function() end }
    app.host.exec.start = function() reads = reads + 1 return job end
    app.focus.source_search.run = function(page, _, _, done)
      return page:read_async({ "find" }, {}, function() return done(rows("alpha")) end)
    end
    app:handle("text", "/")
    app:handle("text", "a")
    app:confirm({ "Sure?" }, function() end)
    app:poll_work(clock + 5)
    assert.equal(0, reads) -- a dialog holds back a search that has not begun
    app.pages[1]:handle("cancel")
    app:poll_work(clock + 5)
    assert.equal(1, reads)
    app:confirm({ "Sure?" }, function() end)
    local dialog = app.pages[1]
    job.result = { ok = true, stdout = "" }
    app:poll_work(clock + 6)
    assert.equal(dialog, app.pages[1])
    assert.is_false(app.source.ready)
    dialog:handle("cancel")
    app:poll_work(clock + 7)
    assert.equal("alpha", app.source:current().id)
    assert.equal(1, reads)
  end)

  describe("of a list that is loaded", function()
    local loaded, problem, opened, looked
    before_each(function()
      loaded, problem, opened, looked = rows("alpha", "beta", "atlas"), nil, {}, 0
      app.focus.search_text = function(item) looked = looked + 1 return item.label end
      app.focus.source_search = { title = "Rows", rows = function() return loaded, problem end,
        open = function(item) opened[#opened + 1] = item end }
    end)
    local function pass() clock = clock + 5 app:poll_work(clock) end
    local function find(text)
      app:handle("text", "/")
      app:handle("text", text)
      pass()
    end

    it("looks through the rows only when they or the text have changed", function()
      find("a")
      assert.equal(3, looked)
      for _ = 1, 5 do pass() screen() end
      assert.equal(3, looked)
      loaded = rows("alpha")
      pass()
      assert.equal(4, looked)
    end)

    it("opens the row as the list has it now", function()
      find("alpha")
      loaded = rows("alpha")
      loaded[1].port = 9001
      app:handle("open")
      assert.equal(9001, opened[1].port)
    end)

    for key, name in pairs({ open = "Enter", copy = "Copy", paste_work = "Send" }) do
      it("does not let " .. name .. " take a row that slid into place", function()
        local taken = {}
        app.copy_value = function(_, text) taken[#taken + 1] = text end
        app.focus.source_search.open = function(item) taken[#taken + 1] = item.label end
        app.focus.source_search.gone = "Row is gone"
        find("a")
        loaded = rows("beta", "atlas")
        for _ = 1, 3 do pass() screen() end
        ui.palette_items(app) -- reads what Copy would take
        assert.is_nil(app:selected_value())
        app:handle(key)
        assert.same({}, taken)
        has("Row is gone")
        app:handle(key)
        assert.same({ "beta" }, taken)
      end)

      it("does not let " .. name .. " take a row that has just gone", function()
        local taken = {}
        app.copy_value = function(_, text) taken[#taken + 1] = text end
        app.focus.source_search.open = function(item) taken[#taken + 1] = item.label end
        find("a")
        loaded = rows("beta", "atlas") -- and no pass since
        app:handle(key)
        assert.same({}, taken)
        app:handle("down")
        app:handle(key)
        assert.same({ "atlas" }, taken)
      end)
    end

    describe("that shows nothing for a moment", function()
      local taken
      before_each(function()
        taken = {}
        app.focus.source_search.open = function(item) taken[#taken + 1] = item.label end
        app.focus.source_search.gone = "Row is gone"
      end)

      it("keeps the chosen row", function()
        find("a")
        app:handle("down")
        local before = loaded
        loaded = nil
        pass()
        loaded = before
        pass()
        app:handle("open")
        assert.same({ "beta" }, taken)
      end)

      for name, nothing in pairs({ ["no list"] = false, ["an empty list"] = {} }) do
        it("takes no other row after " .. name, function()
          find("a")
          loaded = nothing or nil
          pass()
          loaded = rows("beta")
          pass()
          app:handle("open")
          assert.same({}, taken)
          has("Row is gone")
          app:handle("open")
          assert.same({ "beta" }, taken)
        end)
      end
    end)

    it("copies the text that the row has now", function()
      find("alpha")
      loaded = { { id = "alpha", label = "alpha two" } }
      assert.equal("alpha two", app:selected_value())
    end)

    it("copies selected text of the search also when the row is gone", function()
      local taken
      app.copy_value = function(_, text) taken = text end
      find("a")
      loaded = rows("beta")
      app:handle("select_all")
      app:handle("copy")
      assert.equal("a", taken)
    end)

    it("shows the list itself while that has no rows", function()
      find("a")
      loaded = nil
      pass()
      assert.is_false(app.source.display)
      app:handle("open")
      assert.same({}, opened)
      loaded = rows("atlas")
      pass()
      assert.equal("atlas", app.source:current().id)
    end)

    it("names the reason beside the matches, and drops it again", function()
      find("a")
      problem = "Home is away"
      pass()
      has("Home is away")
      assert.equal("alpha", app.source:current().id)
      problem = nil
      pass()
      lacks("Home is away")
    end)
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
