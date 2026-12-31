-- Source search: what happens to the results when a read fails.
-- Run with: busted (from .config/rex)
local ui = dofile("lib/ui.lua")

-- A provider answers with run and a callback, or with fetch, which is a query.
local function search_with(way) return function()
  local app, asked, clock, host
  before_each(function()
    clock, asked = os.clock(), {}
    host = { exec = {}, call = function() return {} end }
    function host.exec.start()
      local job = { ask = asked[#asked] }
      job.ask.job = job
      function job:running() return self.answer == nil and not self.killed end
      function job:kill() self.killed = true end
      function job:wait() return self.answer end
      return job
    end
    local list = ui.list{ items = { { id = "row", label = "loaded row" } } }
    local provider = { title = "All rows", open = function() end }
    if way == "run" then
      function provider.run(_, query, cursor, done)
        asked[#asked + 1] = { query = query, cursor = cursor, done = done }
      end
    else
      function provider.fetch(exec, query, cursor)
        local ask = { query = query, cursor = cursor }
        asked[#asked + 1] = ask
        function ask.done(items, problem, following)
          ask.job.answer = { items = items, problem = problem, next = following }
          app:poll_work(clock)
        end
        local answer = exec({ "find" })
        if not answer.items then return nil, answer.problem end
        return answer
      end
    end
    list.source_search = provider
    app = ui.app{ body = list, focus = list, search = list, hints = { ui.close_hint }, host = host }
  end)
  local function screen()
    return (table.concat((app:frame(70, 12)), "\n"):gsub("\27%[[%d;]*m", ""))
  end
  local function has(words) assert(screen():find(words, 1, true), "Missing " .. words .. " in\n" .. screen()) end
  local function lacks(words) assert(not screen():find(words, 1, true), words .. " in\n" .. screen()) end
  local function due()
    clock = clock + 5
    app:poll_work(clock)
    return asked[#asked]
  end
  -- A key that starts a read. The read begins with the next pass.
  local function press(key)
    app:handle(key)
    app:poll_work(clock)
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
    press("refresh")
    has("anvil") -- also while it reads
    assert.equal("anvil", app.source:current().id)
    asked[#asked].done(nil, "host is away")
    has("anvil")
    has("host is away")
    has("to retry")
    assert.equal("anvil", app.source:current().id) -- and it can be opened
    press("refresh")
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
    press("refresh")
    asked[#asked].done(nil, "still away")
    has("Search failed")
    press("refresh")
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
    press("refresh")
    asked[#asked].done(nil, "host is away")
    app:handle("down")
    press("open")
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
    press("refresh")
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
    if way == "run" then
      app.focus.source_search.run = function(page, _, _, done)
        return page:read_async({ "find" }, {}, function() return done(rows("alpha")) end)
      end
    else
      app.focus.source_search.fetch = function(exec) return exec({ "find" }) and { items = rows("alpha") } end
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
    app:poll_work(clock + 100)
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

  if way == "run" then return end

  local function reading()
    for _, item in ipairs(app:work(clock)) do if item.kind == "query" then return true end end
    return false
  end

  it("is work while it reads, and stops when nobody needs it", function()
    for _, key in ipairs({ "quit", "tab", "refresh", "text" }) do
      local ask = search("a")
      assert.is_true(reading())
      app:handle(key, key == "text" and "b" or nil)
      assert.is_true(ask.job.killed, key)
      assert.equal(key == "refresh", reading(), key)
      app:end_source()
      assert.is_false(reading())
    end
  end)

  it("reads each page once, however often Enter is pressed", function()
    search("a").done(rows("alpha"), nil, "page 2")
    press("down")
    press("open")
    press("open")
    assert.equal(2, #asked)
    assert.equal("page 2", asked[2].cursor)
  end)

  it("keeps no answer and asks no question twice by itself", function()
    search("a").done(rows("alpha"), "away", "page 2")
    for _ = 1, 3 do
      app:confirm({ "Sure?" }, function() end)
      due()
      app.pages[1]:handle("cancel")
      due()
    end
    ui.refetch(app)
    due()
    assert.equal(1, #asked)
    assert.is_nil(next(ui.queries(host).entries))
    assert.is_false(ui.refreshable(app))
  end)

  it("does not share a read with another page that searches", function()
    local first = search("a")
    local peer = ui.app{ body = app.body, focus = app.focus, search = app.focus, host = host }
    peer:frame(70, 12)
    peer:handle("text", "/")
    peer:handle("text", "b")
    peer:poll_work(clock)
    assert.same({ "a", "b" }, { asked[1].query, asked[2].query })
    first.done(rows("alpha"))
    assert.equal("alpha", app.source:current().id)
    assert.is_nil(peer.source:current())
  end)

  it("tells a provider that breaks from one that finds nothing", function()
    search("a").done({})
    has("No matches")
    app.focus.source_search.fetch = function() error("no such column", 0) end
    press("refresh")
    has("no such column")
    app.focus.source_search.fetch = function() return {} end
    press("refresh")
    has("Search failed")
  end)

  describe("in a view that can move", function()
    local folder, opened
    before_each(function()
      folder, opened = "/one", {}
      app.focus.source_search.scope = function() return { "folder", folder } end
      app.focus.source_search.open = function(item) opened[#opened + 1] = item.id end
    end)

    it("asks again when it moves before the read", function()
      screen()
      app:handle("text", "/")
      app:handle("text", "a")
      folder = "/two"
      app:poll_work(app.source.due)
      assert.equal(0, #asked)
      due()
      assert.equal(1, #asked)
    end)

    it("drops the answer about the old place", function()
      local old = search("a")
      folder = "/two"
      old.done(rows("alpha"))
      assert.is_nil(app.source:current())
      lacks("alpha")
      due().done(rows("beta"))
      assert.equal("beta", app.source:current().id)
    end)

    it("opens, copies and pages nothing of the old place", function()
      search("a").done(rows("alpha"), nil, "page 2")
      folder = "/two" -- and no pass since
      app:handle("open")
      assert.same({}, opened)
      assert.is_nil(app:selected_value())
      app:handle("down")
      app:handle("open")
      assert.equal(1, #asked)
      due() -- sees the move, and waits as after new text
      local new = due()
      assert.equal(2, #asked)
      assert.is_nil(new.cursor)
      new.done(nil, "host is away")
      lacks("alpha")
      has("Search failed")
    end)

    it("does not keep the old rows when Ctrl+R fails in the new place", function()
      search("a").done(rows("alpha"))
      folder = "/two"
      press("refresh").done(nil, "host is away")
      lacks("alpha")
      assert.is_nil(app.source:current())
    end)
  end)
end end

describe("a source search with run", search_with("run"))
describe("a source search with fetch", search_with("fetch"))

describe("ui.search_json", function()
  local host = { json = require("tests.support.json") }
  local function answer(result, err)
    return ui.search_json(function() return result, err end, { "find" }, nil, host)
  end

  it("returns the rows, the reason that some are missing and the next page", function()
    local found = answer({ ok = true, stdout = '{"items":[{"id":1}],"error":"away","next_cursor":"p2"}' })
    assert.same({ items = { { id = 1 } }, problem = "away", next = "p2" }, found)
  end)

  it("names what went wrong", function()
    assert.same({ nil, "timeout" }, { answer(nil, "timeout") })
    assert.same({ nil, "no such host" }, { answer({ ok = false, stderr = "no such host\nline 2" }) })
    assert.same({ nil, "Search failed" }, { answer({ ok = false }) })
    assert.same({ nil, "Invalid search response" }, { answer({ ok = true, stdout = "<html>" }) })
    assert.same({ nil, "Board is gone" }, { answer({ ok = true, stdout = '{"error":"Board is gone"}' }) })
  end)

  it("runs a prepared backend request on the exec of the query", function()
    local exec = function() return { ok = true, stdout = '{"items":[]}' } end
    local seen
    assert.same({ items = {} }, ui.search_json(exec, function(given) seen = given return given() end, nil, host))
    assert.equal(exec, seen)
  end)
end)
