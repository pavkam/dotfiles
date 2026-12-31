-- The order in which the real run loop paints, reads and asks for keys, with a
-- fake terminal and a fake host. No command ever runs.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")

describe("The run loop", function()
  local real, host, events, answer, jobs, size

  local function plain(text) return (text:gsub("\27%[[%d;]*m", "")) end
  local function has(text, words) assert(text:find(words, 1, true), "Missing " .. words .. " in\n" .. text) end
  local function lacks(text, words) assert(not text:find(words, 1, true), words .. " in\n" .. text) end

  before_each(function()
    real = { input = ui.input, render = ui.render, full_screen = ui.full_screen,
      input_wait = ui.input_wait, rex = _G.rex }
    events, jobs, size = {}, {}, { rows = 12, columns = 60 }
    answer = function() return { ok = true, stdout = "answer" } end
    host = { exec = { start = function(argv)
      local job = { argv = argv, result = answer(argv) }
      function job.running() return job.result == nil and not job.killed end
      function job.kill() job.killed = true end
      function job.wait() return job.result end
      jobs[#jobs + 1], events[#events + 1] = job, { "read", argv[1] }
      return job
    end } }
    _G.rex = { block = { call = function() return size end }, sleep = function() end }
    ui.full_screen = function(_, _, run) run() end
    ui.input_wait = function() end
    ui.render = function(frame, _, h)
      local rows = {}
      for i = 1, h do rows[i] = plain(frame[i] or "") end
      events[#events + 1] = { "paint", table.concat(rows, "\n") }
    end
  end)
  after_each(function()
    ui.input, ui.render, ui.full_screen, ui.input_wait, _G.rex =
      real.input, real.render, real.full_screen, real.input_wait, real.rex
  end)

  -- Each step is a key or a function that returns one. The loop ends after them.
  local function run(page, steps)
    local n = 0
    ui.input = function()
      return function()
        n = n + 1
        events[#events + 1] = { "key" }
        local step = steps and steps[n]
        if type(step) == "function" then step = step() end
        return step or n > #(steps or {}) and "quit" or "idle"
      end
    end
    page:run()
  end
  local function paint(n)
    for _, event in ipairs(events) do
      if event[1] == "paint" then
        n = n - 1
        if n == 0 then return event[2] end
      end
    end
  end
  local function order(last)
    local names = {}
    for i, event in ipairs(events) do
      names[i] = event[1] == "read" and "read " .. event[2] or event[1]
      if event[1] == last then break end
    end
    return table.concat(names, " ")
  end
  local function query(name, more)
    local def = { key = name, fetch = function(exec)
      local result = exec({ name })
      return result.ok and result.stdout or nil, result.stderr
    end }
    for key, value in pairs(more or {}) do def[key] = value end
    return def
  end
  local function bound(name, more)
    return ui.component({}, { build = function()
      local q = ui.query(query(name, more))
      return ui.column{ q.status == "loading" and ui.loading_label() or ui.label{ text = q.data or q.error } }
    end })
  end
  local function new_page(more)
    local options = { host = host, body = ui.label{ text = "Page" }, hints = { ui.close_hint } }
    for name, value in pairs(more or {}) do options[name] = value end
    return ui.app(options)
  end

  it("paints before a page or a component reads, and reads before it waits for a key", function()
    local page = new_page{ body = bound("component") }
    page:observe("model", query("model"))
    local waits = {}
    ui.input_wait = function(tenths) waits[#waits + 1] = tenths events[#events + 1] = { "wait" } end
    run(page, { "idle", "idle" })
    -- The loop polls the keys from the start, so no answer waits for one.
    assert.equal("paint read model read component wait key", order("key"))
    assert.equal(0, waits[1])
    has(paint(1), "Loading…")
    has(paint(1), "─")
    has(paint(2), "answer")
    assert.equal(2, #jobs)
  end)

  it("shows data that needs no command before it asks for a key", function()
    local page = new_page{ body = ui.label{ text = function()
      return ui.query{ key = "now", fetch = function() return "ready" end }.data or "Loading…"
    end } }
    run(page)
    assert.equal("paint paint key", order("key"))
    has(paint(1), "Loading…")
    has(paint(2), "ready")
  end)

  it("paints before a tick, a schedule or a page starts work", function()
    local page = new_page{ on_tick = function(self) self:read_named("tick", { "tick" }, nil, function() end) end }
    page:read_async({ "own" }, nil, function() return true end, true)
    events = {}
    run(page)
    assert.matches("^paint read tick", order("key"))
  end)

  it("shows a long read at once and stops it on close", function()
    answer = function() end
    local told = 0
    local page = new_page{ body = bound("slow") }
    page:observe("model", query("slow"), function() told = told + 1 end)
    run(page, { "idle", "idle" })
    has(paint(1), "Loading…")
    assert.equal(1, #jobs)
    assert.is_true(jobs[1].killed)
    assert.equal(0, told)
  end)

  it("stays still while a read waits for news", function()
    answer = function() end
    local page = new_page()
    page:observe("news", { key = "news", fetch = function(exec, context)
      context.wait()
      return exec({ "news" }).stdout
    end })
    run(page, { "idle", function()
      assert.is_false(page:working())
      return "idle"
    end })
    assert.equal(1, #jobs)
  end)

  it("paints a new size before it goes on", function()
    local page, interval = new_page(), ui.size_interval
    page:observe("model", query("model"))
    ui.size_interval = 0
    run(page, { "idle", "idle", function()
      size, events = { rows = 9, columns = 40 }, {}
      ui.queries(host):invalidate("model")
      return "idle"
    end })
    ui.size_interval = interval
    assert.equal("paint read model", order("read"))
  end)

  describe("a page whose components read for themselves", function()
    it("offers Refresh from the first frame, and Ctrl+R reads again", function()
      local page = new_page{ body = bound("component") }
      run(page, { "idle", "idle", "refresh", "idle", "idle", function()
        page:handle("palette")
        has(plain(table.concat((page:frame(60, 12)), "\n")), "Refresh")
        page:handle("quit")
        return "idle"
      end })
      has(paint(1), "⌃R Refresh")
      has(paint(1), "⌃P Actions")
      assert.equal(2, #jobs)
    end)

    it("says how to retry a failure", function()
      local page = new_page{ body = bound("component"), message = "Can't read the board" }
      run(page)
      has(paint(1), "⌃R Retry")
    end)

    it("leaves the footer alone for names, for what may not read, and without data", function()
      for _, body in ipairs({ ui.label{ text = "Page" }, bound("off", { enabled = false }),
        ui.label{ spans = function() return { ui.agent{ name = "lead", block = "block:1" } } end } }) do
        events = {}
        run(new_page{ body = body })
        lacks(paint(1), "Refresh")
        lacks(paint(1), "Actions")
      end
    end)

    it("keeps Refresh out of the Actions card, which only looks for the work pane", function()
      host.session = { list_blocks = function() return { blocks = {} } end }
      host.args, host.block = {}, { call = function() return {} end }
      local page = new_page{ body = bound("component"), selection_value = function() return "text" end }
      page:frame(60, 12)
      page:handle("palette")
      local card = page.pages[1]
      page:frame(60, 12)
      assert.truthy(next(card.drawn_queries))
      assert.is_false(ui.refreshable(card))
    end)

    it("drops Refresh with the last reader", function()
      local shown = true
      local reader = bound("component")
      reader.hidden = function() return not shown end
      local page = new_page{ body = ui.column{ reader, ui.label{ text = "Page" } } }
      local function screen() return plain(table.concat((page:frame(60, 12)), "\n")) end
      has(screen(), "⌃R Refresh")
      shown = false
      lacks(screen(), "Refresh")
    end)
  end)
end)
