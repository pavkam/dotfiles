-- What shared reads, writes and the work indicator promise to a viewer,
-- checked with a fake host and a clock of its own. No command ever runs.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")

describe("Shared data", function()
  local host, page, jobs, now, drawing

  local function plain(text) return (text:gsub("\27%[[%d;]*m", "")) end

  local function draw(target)
    drawing = true
    local ok, lines = pcall((target or page).frame, target or page, 60, 12)
    drawing = false
    assert(ok, lines)
    for i = 1, 12 do lines[i] = plain(lines[i] or "") end
    return table.concat(lines, "\n")
  end

  -- One pass of the run loop after some seconds.
  local function pass(seconds)
    now = now + (seconds or 0.01)
    return page:poll_work(now)
  end

  local function reply(job, value, problem)
    job.result = problem and { ok = false, stderr = problem } or { ok = true, stdout = value }
    pass()
  end

  local function read(key, more)
    local def = { key = key, fetch = function(exec)
      local result = exec({ "read", type(key) == "table" and table.concat(key, "/") or key })
      if result.ok then return result.stdout end
      return nil, result.stderr
    end }
    for name, value in pairs(more or {}) do def[name] = value end
    return def
  end

  local function write_as(more)
    local def = { scope = "notes", run = function(exec, input)
      local result = exec({ "write", input })
      if result.ok then return result.stdout end
      return nil, result.stderr
    end }
    for name, value in pairs(more or {}) do def[name] = value end
    return page:mutation(def)
  end

  local function names()
    local list = {}
    for i, job in ipairs(jobs) do list[i] = table.concat(job.argv, " ") end
    return list
  end

  local function busy() return #page:work(now) > 0 end

  local function new_page(more)
    local options = { host = host, body = ui.label{ text = "Page" }, hints = { ui.refresh_hint, ui.close_hint } }
    for name, value in pairs(more or {}) do options[name] = value end
    return ui.app(options)
  end

  before_each(function()
    jobs, now, drawing = {}, 1000, false
    host = { exec = { start = function(argv)
      assert(not drawing, "A command started inside a frame")
      local job = { argv = argv }
      function job.running() return job.result == nil and not job.killed end
      function job.kill() job.killed = true end
      -- Only a closing viewer may wait for a job that still runs.
      function job.wait()
        job.waited = job.result == nil
        return job.result or { ok = true, stdout = "late" }
      end
      jobs[#jobs + 1] = job
      return job
    end } }
    page = new_page()
    pass()
  end)

  it("reads once for every place that shows a value, after the frame", function()
    local seen
    page = new_page({ body = ui.column{
      ui.label{ text = function() return "A " .. (ui.query(read("lead")).data or "waiting") end },
      ui.label{ text = function() return "B " .. (ui.query(read("lead")).data or "waiting") end } } })
    page:observe("lead", read("lead"), function(data) seen = data end)
    assert.matches("A waiting", draw())
    assert.are.equal(0, #jobs)
    pass()
    draw()
    pass()
    assert.are.same({ "read lead" }, names())
    reply(jobs[1], "Ana")
    local screen = draw()
    assert.matches("A Ana", screen)
    assert.matches("B Ana", screen)
    assert.are.equal("Ana", seen)
    for _ = 1, 20 do pass(1) draw() end
    assert.are.equal(1, #jobs)
  end)

  it("keeps the last good value and its time through a failure and says what failed", function()
    page:observe("rows", read("rows"))
    pass()
    assert.are.equal("loading", page:observed("rows").status)
    reply(jobs[1], "first")
    local updated = page:observed("rows").updated
    assert.is_number(updated)
    page:refresh()
    pass()
    assert.are.equal("first", page:observed("rows").data)
    assert.is_true(page:observed("rows").fetching)
    reply(jobs[2], nil, "Offline")
    local result = page:observed("rows")
    assert.are.same({ "first", "Offline", "failed", updated },
      { result.data, result.error, result.status, result.updated })
    page:refresh()
    pass()
    reply(jobs[3], "second")
    result = page:observed("rows")
    assert.are.same({ "second", "ready" }, { result.data, result.status })
    assert.is_nil(result.error)
  end)

  it("turns a crash in one read into its error and leaves the others alone", function()
    page:observe("bad", read("bad", { fetch = function(exec) exec({ "read", "bad" }) error("broken reply", 0) end }))
    page:observe("good", read("good"))
    pass()
    jobs[1].result, jobs[2].result = { ok = true, stdout = "x" }, { ok = true, stdout = "fine" }
    pass()
    assert.matches("broken reply", page:observed("bad").error)
    assert.are.equal("fine", page:observed("good").data)
    assert.is_false(busy())
  end)

  it("drops the late answer of a key the page has left", function()
    local seen = {}
    local function choose(id) page:observe("item", read({ "item", id }), function(data) seen[#seen + 1] = data end) end
    choose(1)
    pass()
    choose(2)
    pass()
    assert.is_true(jobs[1].killed)
    jobs[1].result = { ok = true, stdout = "one" }
    reply(jobs[2], "two")
    assert.are.same({ "two" }, seen)
    assert.are.equal("two", page:observed("item").data)
  end)

  it("never lets an older read replace a newer value", function()
    page:observe("note", read("note"))
    pass()
    ui.queries(host):set("note", "saved")
    pass()
    jobs[1].result = { ok = true, stdout = "old" }
    pass()
    assert.are.equal("saved", page:observed("note").data)
    -- Invalidated during a read: that read is replaced as well.
    ui.queries(host):invalidate("note")
    pass()
    local last = jobs[#jobs]
    reply(last, "fresh")
    assert.are.equal("fresh", page:observed("note").data)
    for i = 1, #jobs - 1 do assert.is_true(jobs[i].killed) end
  end)

  it("stops the read of something no longer drawn and keeps what it knew", function()
    local shown = true
    page = new_page({ body = ui.label{ text = function()
      return shown and (ui.query(read("lead", { stale = 60 })).data or "waiting") or "hidden"
    end } })
    draw()
    pass()
    shown = false
    draw()
    pass()
    assert.is_true(jobs[1].killed)
    shown = true
    draw()
    pass()
    reply(jobs[2], "Ana")
    shown = false
    draw()
    pass(10)
    shown = true
    assert.matches("Ana", draw())
    pass()
    assert.are.equal(2, #jobs)
  end)

  it("slows down while a scheduled read fails and recovers with the next answer", function()
    page:observe("feed", read("feed", { every = 1 }))
    pass()
    local function run(seconds, ok)
      local before = #jobs
      for _ = 1, seconds * 4 do
        ui.refresh_input(page, now - 1)
        pass(0.25)
        for _, job in ipairs(jobs) do
          if not job.result and not job.killed then
            job.result = ok and { ok = true, stdout = "row" } or { ok = false, stderr = "Offline" }
          end
        end
      end
      return #jobs - before
    end
    local healthy = run(60, true)
    assert.is_true(healthy >= 30, "Healthy reads: " .. healthy)
    local failing = run(60, false)
    assert.is_true(failing >= 2 and failing <= 12, "Failing reads: " .. failing)
    assert.are.equal("row", page:observed("feed").data)
    page:refresh()
    local after = run(60, true)
    assert.is_nil(page:observed("feed").error)
    assert.is_true(after >= 30, "Reads after the recovery: " .. after)
  end)

  describe("a query that recovers", function()
    local function run(seconds, problem)
      local before = #jobs
      for _ = 1, seconds * 4 do
        ui.refresh_input(page, now - 1)
        pass(0.25)
        for _, job in ipairs(jobs) do
          if job.running() then
            job.result = problem and { ok = false, stderr = problem } or { ok = true, stdout = "row" }
          end
        end
      end
      return #jobs - before
    end

    it("reads again after a failure, less and less often, and rests once it has an answer", function()
      page:observe("list", read("list", { stale = 5, recover = 2 }))
      assert.are.equal(1, run(120))
      page:refresh()
      local failing = run(120, "Offline")
      assert.is_true(failing >= 4 and failing <= 7, "Failing reads: " .. failing)
      assert.are.equal("Offline", page:observed("list").error)
      assert.are.equal("row", page:observed("list").data)
      assert.is_true(run(150) >= 1)
      assert.is_nil(page:observed("list").error) -- with the same rows as before
      assert.are.equal(0, run(120))
    end)

    it("leaves a failure alone that is not worth repeating", function()
      page:observe("list", read("list", { recover = function(err) return err ~= "Denied" and 2 or nil end }))
      assert.are.equal(1, run(120, "Denied"))
      page:refresh()
      assert.is_true(run(120, "Offline") >= 4)
    end)

    it("does not repeat such a failure when a dialog closes", function()
      page:observe("list", read("list", { recover = function(err) return err ~= "Denied" and 2 or nil end }))
      for problem, reads in pairs({ Denied = 0, Offline = 1 }) do
        page:refresh()
        run(1, problem)
        page:push(new_page())
        now = now + 30
        run(1, problem)
        page:pop()
        assert.are.equal(reads, run(1, problem), problem)
      end
    end)

    it("asks for nothing under a dialog, when disabled or when nobody observes it", function()
      page:observe("list", read("list", { recover = 2 }))
      run(2, "Offline")
      page:push(new_page())
      assert.are.equal(0, run(60, "Offline"))
      page:pop()
      run(1, "Offline")
      page:observe("list", read("list", { recover = 2, enabled = false }))
      assert.are.equal(0, run(60, "Offline"))
      page:unobserve("list")
      assert.are.equal(0, run(60, "Offline"))
    end)
  end)

  it("reads one query of a page again by its name", function()
    page:observe("one", read("one", { stale = 60 }))
    page:observe("two", read("two", { stale = 60 }))
    pass()
    reply(jobs[1], "1")
    reply(jobs[2], "2")
    assert.is_true(ui.refetch(page, "two"))
    pass()
    assert.are.same({ "read one", "read two", "read two" }, names())
    assert.is_false(ui.refetch(page, "three"))
  end)

  it("asks again quietly, and only for what the page may read", function()
    page:observe("list", read("list"))
    page:observe("off", read("off", { enabled = false }))
    pass()
    reply(jobs[1], "one")
    assert.is_true(ui.refetch(page, "list", { quiet = true }))
    assert.is_true(ui.refetch(page, "list", { quiet = true }))
    assert.is_true(ui.refetch(page, "off", { quiet = true }))
    assert.is_false(ui.refetch(page, "unknown", { quiet = true }))
    assert.is_false(busy())
    pass()
    assert.same({ "read list", "read list" }, names())
    assert.is_false(busy())
    pass(0.2)
    assert.is_true(busy())
    reply(jobs[2], "two")
    assert.equal("two", page:observed("list").data)
    -- Asking for more than a poll shows a read that is on its way.
    ui.refetch(page, "list", { quiet = true })
    ui.refetch(page, "list")
    assert.is_true(busy())
  end)

  it("tells whether a read is on its way and when the last one ended", function()
    assert.is_nil(ui.read_state(page, "list"))
    page:observe("list", read("list"))
    assert.same({ reading = true }, ui.read_state(page, "list"))
    pass()
    assert.same({ reading = true }, ui.read_state(page, "list"))
    reply(jobs[1], "one")
    local first = ui.read_state(page, "list")
    assert.same({ reading = false, ended = now }, first)
    pass(3)
    ui.refetch(page, "list")
    pass()
    assert.same({ reading = true, ended = first.ended }, ui.read_state(page, "list"))
    reply(jobs[2], nil, "gone")
    assert.same({ reading = false, ended = now }, ui.read_state(page, "list"))
    page:unobserve("list")
    assert.is_nil(ui.read_state(page, "list"))
  end)

  it("draws nothing because somebody looks at the state of a read", function()
    page:observe("list", read("list"))
    pass()
    reply(jobs[1], "one")
    draw()
    page.needs_frame = nil
    for _ = 1, 3 do
      ui.read_state(page, "list")
      ui.refetch(page, "list", { quiet = true })
      pass()
      reply(jobs[#jobs], "one")
    end
    assert.is_nil(page.needs_frame)
  end)

  it("takes a read that waits for news for none", function()
    page:observe("news", { key = "news", fetch = function(exec, context)
      context.wait()
      return exec({ "news" }).stdout
    end })
    pass()
    assert.equal(1, #jobs)
    assert.same({ reading = false }, ui.read_state(page, "news"))
    ui.refetch(page, "news", { quiet = true })
    pass()
    assert.equal(1, #jobs)
  end)

  it("pauses a page under a dialog and catches up when it returns", function()
    page:observe("feed", read("feed", { every = 2 }))
    pass()
    reply(jobs[1], "row")
    page:push(new_page())
    for _ = 1, 40 do pass(1) end
    assert.are.equal(1, #jobs)
    page:pop()
    pass(1)
    assert.are.equal(2, #jobs)
  end)

  it("reads nothing and redraws nothing while idle or when the answer is the same", function()
    page:observe("rows", read("rows"))
    pass()
    reply(jobs[1], { { id = 1, title = "Same" } })
    page.needs_frame = nil
    for _ = 1, 100 do pass(1) end
    assert.are.equal(1, #jobs)
    assert.is_nil(page.needs_frame)
    assert.is_false(busy())
    page:refresh()
    pass()
    page.needs_frame = nil
    reply(jobs[2], { { id = 1, title = "Same" } })
    assert.is_nil(page.needs_frame)
  end)

  it("stops every read on close and publishes nothing afterwards", function()
    local seen = 0
    page:observe("rows", read("rows"), function() seen = seen + 1 end)
    pass()
    page:shutdown()
    assert.is_true(jobs[1].killed)
    jobs[1].result = { ok = true, stdout = "late" }
    pass()
    assert.are.equal(0, seen)
    assert.are.equal(1, #jobs)
  end)

  it("saves in order, once each, whatever the page does meanwhile", function()
    local done = {}
    local save = write_as({ on_success = function(data) done[#done + 1] = data end,
      on_error = function(problem) done[#done + 1] = problem end })
    save:run("one")
    save:run("two")
    pass()
    assert.are.same({ "write one" }, names())
    page:refresh()
    page:cancel_read()
    page:push(new_page())
    pass()
    assert.is_nil(jobs[1].killed)
    reply(jobs[1], nil, "Version changed")
    for _ = 1, 30 do pass(1) end
    assert.are.same({ "write one", "write two" }, names())
    assert.is_true(save.pending)
    reply(jobs[2], "saved two")
    assert.are.same({ "Version changed", "saved two" }, done)
    assert.is_false(save.pending)
    assert.is_nil(save.error)
  end)

  it("reads again after a save, also when the save failed", function()
    page:observe("notes", read({ "notes", 1 }))
    page:observe("other", read("other", { stale = 600 }))
    pass()
    jobs[1].result, jobs[2].result = { ok = true, stdout = "a" }, { ok = true, stdout = "b" }
    pass()
    local save = write_as({ invalidates = { { "notes" } } })
    for i, problem in ipairs({ false, "Timed out" }) do
      save:run("text")
      pass()
      reply(jobs[#jobs], "ok", problem or nil)
      pass()
      assert.are.equal("read notes/1", names()[#jobs], "After save " .. i)
      reply(jobs[#jobs], "a" .. i)
    end
    assert.are.equal("a2", page:observed("notes").data)
    assert.are.same({ "read notes/1", "read other", "write text", "read notes/1", "write text", "read notes/1" },
      names())
  end)

  it("shows a failed save that nobody handles", function()
    write_as():run("text")
    pass()
    reply(jobs[1], nil, "Disk full")
    assert.matches("Disk full", draw())
  end)

  it("finishes the writes it was asked for when the viewer closes", function()
    write_as():run("one")
    write_as():run("two")
    page:observe("rows", read("rows"))
    pass()
    page:shutdown()
    assert.are.same({ "write one", "read rows", "write two" }, names())
    assert.is_nil(jobs[1].killed)
    assert.is_true(jobs[2].killed)
    assert.is_nil(jobs[3].killed)
    for _, i in ipairs({ 1, 3 }) do assert.is_true(jobs[i].waited) end
  end)

  it("holds a closing viewer for its save and keeps it open when that fails", function()
    for _, problem in ipairs({ false, "Disk full" }) do
      write_as():run("text")
      pass()
      page.closed = true
      assert.is_true(page:holds_close())
      page:handle("text", "x")
      pass()
      assert.is_true(page:holds_close())
      reply(jobs[#jobs], "saved", problem or nil)
      assert.are.equal(problem ~= false, page:holds_close())
      if problem then
        assert.is_nil(page.closed)
        assert.matches("Disk full", draw())
      end
      page.closed = nil
    end
    assert.are.same({ "write text", "write text" }, names())
  end)

  it("limits a command without a timeout and takes no answer as a failure", function()
    local limits, start = {}, host.exec.start
    host.exec.start = function(argv, options)
      limits[#limits + 1] = options and options.timeout or false
      return start(argv, options)
    end
    page:observe("rows", read("rows"))
    page:observe("own", read("own", { fetch = function(exec) return exec({ "read" }, { timeout = 3 }).stdout end }))
    local failed
    write_as({ scope = "bare", run = function(exec) exec({ "write" }) end,
      on_error = function(problem) failed = problem end }):run()
    pass()
    for _, job in ipairs(jobs) do job.result = { ok = true, stdout = "x" } end
    pass()
    table.sort(limits)
    assert.are.equal(3, limits[1])
    assert.are.equal(3, #limits)
    for _, limit in ipairs(limits) do assert.is_true(limit <= 60) end
    assert.is_string(failed)
  end)

  it("counts first reads, refreshes and saves as work until they end", function()
    assert.is_false(busy())
    page:observe("rows", read("rows"))
    pass()
    assert.is_true(busy())
    reply(jobs[1], "row")
    assert.is_false(busy())
    page:refresh()
    pass()
    assert.is_true(busy())
    reply(jobs[2], nil, "Offline")
    assert.is_false(busy())
    write_as({ on_error = function() end }):run("text")
    assert.is_true(busy())
    pass()
    assert.is_true(busy())
    reply(jobs[3], nil, "Offline")
    assert.is_false(busy())
  end)

  it("shows a scheduled read only when it takes longer than 150 ms", function()
    page:observe("feed", read("feed", { every = 2 }))
    pass()
    reply(jobs[1], "row")
    pass(3)
    assert.are.equal(2, #jobs)
    assert.is_false(busy())
    pass(0.1)
    assert.is_false(busy())
    pass(0.1)
    assert.is_true(busy())
    reply(jobs[2], "row 2")
    assert.is_false(busy())
  end)

  it("draws once more when a shown answer passes its age", function()
    local fresh = new_page({ body = ui.label{ text = function()
      return ui.query(read("rows", { stale = 2 })).stale and "Old" or "Fresh"
    end } })
    page = fresh
    draw()
    pass()
    reply(jobs[1], "rows")
    assert.matches("Fresh", draw())
    page.needs_frame = nil
    pass(1)
    assert.is_nil(page.needs_frame)
    pass(1.5)
    assert.is_true(page.needs_frame)
    page.needs_frame = nil
    pass(1)
    assert.is_nil(page.needs_frame)
    assert.matches("Old", draw())
    -- Once is enough, and age alone starts no read.
    page.needs_frame = nil
    for _ = 1, 5 do pass(1) end
    assert.is_nil(page.needs_frame)
    assert.are.equal(1, #jobs)
  end)

  it("ignores the age when only fetching is shown", function()
    page = new_page({ body = ui.label{ text = function()
      return ui.query(read("rows", { stale = 2 })).fetching and "Reading" or "Idle"
    end } })
    draw()
    pass()
    reply(jobs[1], "rows")
    assert.matches("Idle", draw())
    page.needs_frame = nil
    for _ = 1, 5 do pass(1) end
    assert.is_nil(page.needs_frame)
    assert.are.same({}, page:work(now))
    assert.are.equal(1, #jobs)
  end)

  it("follows each age when readers of one key differ", function()
    local function state(seconds)
      return ui.query(read("rows", { stale = seconds })).stale and "old" or "fresh"
    end
    -- The longest age comes first, so it sets the terms of the shared read.
    page = new_page({ body = ui.label{ text = function() return state(6) .. " " .. state(2) .. " " .. state(4) end } })
    local other = new_page({ body = ui.label{ text = function() return state(3) end } })
    draw()
    pass()
    reply(jobs[1], "rows")
    draw(other)
    other.needs_frame = nil
    local seen = {}
    for _ = 1, 8 do
      if page.needs_frame then
        page.needs_frame = nil
        seen[#seen + 1] = draw():match("%a+ %a+ %a+")
      end
      pass(1)
    end
    assert.are.same({ "fresh fresh fresh", "fresh old fresh", "fresh old old", "old old old" }, seen)
    assert.is_nil(other.needs_frame)
    -- The covered page catches up when it is on screen again.
    page = other
    pass()
    assert.is_true(other.needs_frame)
    assert.matches("old", draw())
    other.needs_frame = nil
    pass(5)
    assert.is_nil(other.needs_frame)
  end)

  it("counts the age anew after another read, also for a page model", function()
    page:observe("rows", read("rows", { stale = 2 }))
    page.body.text = function() return page:observed("rows").stale and "Old" or "Fresh" end
    pass()
    reply(jobs[1], "rows")
    assert.matches("Fresh", draw())
    pass(1.5)
    ui.queries(host):set("rows", "rows")
    page.needs_frame = nil
    pass(1.5)
    assert.is_nil(page.needs_frame)
    pass(1)
    assert.is_true(page.needs_frame)
    assert.matches("Old", draw())
    -- A page that no longer shows the age is left alone.
    ui.queries(host):set("rows", "rows")
    draw()
    page.body.text = "Page"
    draw()
    page.needs_frame = nil
    pass(3)
    assert.is_nil(page.needs_frame)
  end)

  it("reads again after a failed refresh when the page returns, however long an answer counts", function()
    local options = { stale = 600 }
    page:observe("rows", read("rows", options))
    pass()
    reply(jobs[1], "first")
    page:refresh()
    pass()
    reply(jobs[2], nil, "Offline")
    assert.is_true(page:observed("rows").stale)
    -- A fresh failure rests, so opening it again at once asks for nothing.
    page:unobserve("rows")
    page:observe("rows", read("rows", options))
    pass()
    assert.are.equal(2, #jobs)
    page:unobserve("rows")
    pass(ui.query_defaults.rest + 1)
    page:observe("rows", read("rows", options))
    pass()
    assert.are.equal(3, #jobs)
    assert.are.equal("first", page:observed("rows").data)
    reply(jobs[3], "first")
    assert.is_false(page:observed("rows").stale)
    page:unobserve("rows")
    pass(60)
    page:observe("rows", read("rows", options))
    pass()
    assert.are.equal(3, #jobs)
  end)

  it("draws a value as fresh once the same value is set", function()
    page = new_page({ body = ui.label{ text = function()
      local result = ui.query(read("rows", { stale = 20, enabled = false }))
      return result.data and (result.stale and "old " or "new ") .. result.data or "nothing"
    end } })
    draw()
    pass()
    ui.queries(host):set("rows", "row")
    assert.matches("new row", draw())
    pass(30)
    assert.matches("old row", draw())
    page.needs_frame = nil
    ui.queries(host):set("rows", "row")
    assert.is_true(page.needs_frame)
    assert.matches("new row", draw())
    -- A page that doesn't show the age stays still.
    page = new_page({ body = ui.label{ text = function()
      return ui.query(read("rows", { stale = 20, enabled = false })).data
    end } })
    draw()
    pass(30)
    page.needs_frame = nil
    ui.queries(host):set("rows", "row")
    assert.is_nil(page.needs_frame)
  end)

  it("forgets the rest after a failure once a value is set", function()
    page:observe("rows", read("rows"))
    pass()
    reply(jobs[1], nil, "Offline")
    ui.queries(host):set("rows", "saved")
    assert.is_nil(page:observed("rows").error)
    page:unobserve("rows")
    pass(1)
    page:observe("rows", read("rows"))
    pass()
    assert.are.equal(2, #jobs)
  end)

  it("draws an invalidated value as old, also when nobody may read it", function()
    page = new_page({ body = ui.label{ text = function()
      local result = ui.query(read("rows", { stale = 600, enabled = false }))
      return result.data and (result.stale and "old " or "new ") .. result.data or "nothing"
    end } })
    draw()
    pass()
    ui.queries(host):set("rows", "row")
    assert.matches("new row", draw())
    pass()
    page.needs_frame = nil
    ui.queries(host):invalidate("rows")
    pass()
    assert.is_true(page.needs_frame)
    assert.matches("old row", draw())
    assert.are.equal(0, #jobs)
  end)

  it("leaves no page behind when a frame fails", function()
    local broken = new_page({ body = ui.label{ text = function() error("Broken view") end } })
    assert.is_false(pcall(broken.frame, broken, 60, 12))
    assert.is_nil(ui.drawing)
    draw()
    assert.is_nil(ui.drawing)
    ui.query(read("outside"))
    assert.is_nil(broken.drawn_queries)
  end)

  it("passes the error of a frame on as it was, nil too", function()
    local reason = {}
    for _, case in ipairs({ { reason }, { nil }, { false }, { "No position" } }) do
      local broken = new_page({ body = ui.label{ text = function() error(case[1], 0) end } })
      local ok, err = pcall(broken.frame, broken, 60, 12)
      assert.is_false(ok)
      -- Lua 5.5 makes a text of an error that is nil.
      assert.are.equal(select(2, pcall(error, case[1], 0)), err)
      assert.is_nil(ui.drawing)
    end
    local broken = new_page({ body = ui.label{ text = function() error("Broken view") end } })
    local _, err = pcall(broken.frame, broken, 60, 12)
    assert.matches("ui_query_contract_spec.lua:%d+: Broken view$", err)
  end)

  it("gives a frame back to the page around it when an inner one fails", function()
    local inner = new_page({ body = ui.label{ text = function() error("Broken view") end } })
    local around
    page = new_page({ body = ui.label{ text = function()
      assert.is_false(pcall(inner.frame, inner, 20, 4))
      around = ui.drawing
      return ui.query(read("rows")).data or "Waiting"
    end } })
    assert.matches("Waiting", draw())
    assert.are.equal(page, around)
    assert.is_nil(ui.drawing)
    pass()
    reply(jobs[1], "Ready")
    assert.matches("Ready", draw())
  end)

  it("keeps a running read when one frame fails before its reader", function()
    local fails = false
    page = new_page({ body = ui.label{ text = function()
      if fails then error("Broken view") end
      return ui.query(read("rows")).data or "Waiting"
    end } })
    draw()
    pass()
    fails = true
    assert.is_false(pcall(page.frame, page, 60, 12))
    assert.is_nil(jobs[1].killed)
    fails = false
    reply(jobs[1], "Ready")
    assert.matches("Ready", draw())
    assert.are.equal(1, #jobs)
  end)

  it("ends the work of a read that finished under a dialog", function()
    local rows
    for _, foreground in ipairs({ false, true }) do
      rows = nil
      page:read_async({ "list" }, {}, function(result) rows = result.stdout return true end, foreground)
      pass(1)
      local dialog = page:push(new_page())
      pass(1)
      assert.is_true(busy())
      jobs[#jobs].result = { ok = true, stdout = "rows" }
      pass(1)
      assert.is_false(busy(), foreground and "A foreground read" or "A background read")
      page:pop()
      dialog.closed = true
      pass(1)
      assert.are.equal("rows", rows)
      assert.is_false(busy())
    end
  end)

  it("does not count a read that only waits for news", function()
    page:read_async({ "watch" }, {}, function() end)
    page.pending_read.waiting = true
    for _ = 1, 50 do pass(1) end
    assert.is_false(busy())
  end)

  it("shows work in the divider, also as a still mark without motion", function()
    local function mark() return draw():match("\226[\160-\163][\128-\191]") end
    assert.is_nil(mark())
    page:observe("rows", read("rows"))
    pass()
    assert.is_string(mark())
    ui.set_motion(false)
    finally(function() ui.set_motion(true) end)
    local still = mark()
    assert.is_string(still)
    for _ = 1, 5 do pass(0.1) assert.are.equal(still, mark()) end
    reply(jobs[1], "row")
    assert.is_nil(mark())
  end)

  it("never uses a page, an observer or an answer as a table key", function()
    -- Rex would hold on to it. See ui_memory.lua for what that costs there.
    local function look(value, seen, path)
      if type(value) ~= "table" or seen[value] or value == host or value == page
        or value == ui.queries(host) then return end
      seen[value] = true
      for key, inner in pairs(value) do
        assert.is_not_equal("table", type(key), path)
        look(inner, seen, path .. "." .. tostring(key))
      end
    end
    local function check()
      local cache = ui.queries(host)
      for _, name in ipairs({ "entries", "due", "fetching", "finished", "scopes" }) do
        look(cache[name], {}, name)
      end
    end
    local save = page:mutation{ run = function(exec) return exec({ "write" }).stdout end }
    page:observe("list", read("list"))
    page:observe("news", { key = "news", fetch = function(exec, context)
      context.wait()
      return exec({ "news" }).stdout
    end })
    local other = new_page()
    other:observe("list", read("list"))
    save:run("one")
    save:run("two")
    check()
    pass()
    check()
    for _, job in ipairs(jobs) do if job.argv[1] ~= "news" then job.result = { ok = true, stdout = "done" } end end
    pass()
    check()
    ui.release_queries(other)
    -- Names may be widgets, so what is left moves to a new table.
    local observers, readers = page.observers, ui.queries(host).writer.readers
    page:unobserve("list")
    assert.is_not_equal(observers, page.observers)
    assert.equal(1, #ui.queries(host).fetching)
    jobs[#jobs].result = { ok = true, stdout = "done" }
    pass()
    assert.is_not_nil(readers)
    assert.is_nil(ui.queries(host).writer.readers)
    check()
  end)

  it("keeps every due, running and waiting read while others come and go", function()
    local def = read("steady")
    page:observe("steady", def)
    for i = 1, 40 do page:observe("short " .. i, read("short " .. i, { keep = 0 })) end
    pass()
    assert.equal(6, #jobs)
    for i = 40, 1, -3 do page:unobserve("short " .. i) end
    for _ = 1, 60 do
      for _, job in ipairs(jobs) do job.result = job.result or { ok = true, stdout = job.argv[2] } end
      pass()
    end
    assert.is_false(busy())
    assert.equal("steady", page:observed("steady").data)
    for i = 1, 40 do
      local result = page:observed("short " .. i)
      if (40 - i) % 3 == 0 then assert.is_nil(result) else assert.equal("short " .. i, result.data) end
    end
  end)

  it("forgets the keys of answers that have expired", function()
    local cache = ui.queries(host)
    page:observe("kept", read("kept"))
    pass()
    reply(jobs[1], "one")
    for i = 1, 500 do
      cache:set({ "short", i }, i)
      cache.entries[cache:entry({ "short", i }).hash].keep = 0
    end
    local before = cache.entries
    pass(31)
    assert.is_not_equal(before, cache.entries)
    local left = 0
    for _ in pairs(cache.entries) do left = left + 1 end
    assert.equal(1, left)
    assert.equal("one", cache:get("kept"))
  end)

  describe("a key", function()
    local function taken(key) return (pcall(function() return ui.queries(host):entry(key) end)) end

    it("has no gaps, names or other values, at any depth", function()
      -- Lua gives the first one a length of 3, and it has three values.
      local gap, late = { "tasks", nil, "ssh", scope = "bad" }, { "tasks" }
      late[3] = "ssh"
      for _, bad in ipairs({ gap, late, { "tasks", scope = "bad" }, { [0] = "tasks", "ssh" }, { [1.5] = "tasks" },
        { "tasks", print }, {} }) do
        assert.is_false(taken(bad))
        if next(bad) then assert.is_false(taken({ "outer", { "inner", bad } })) end
      end
      for _, good in ipairs({ "tasks", 1, false, { false }, { "tasks", false, { "ssh", { true, 1.5 } }, {} } }) do
        assert.is_true(taken(good))
      end
    end)

    it("never outdates or replaces another answer when it is malformed", function()
      local cache, bad = ui.queries(host), { "tasks", nil, "ssh", scope = "bad" }
      cache:set({ "tasks" }, "kept")
      cache:set({ "tasks", 1 }, "too")
      assert.is_false((pcall(cache.invalidate, cache, bad)))
      assert.is_false((pcall(cache.set, cache, bad, "wrong")))
      assert.is_false((pcall(cache.get, cache, bad)))
      assert.equal("kept", cache:get({ "tasks" }))
      assert.is_nil(cache:entry({ "tasks" }).invalid)
      assert.is_nil(cache:entry({ "tasks", 1 }).invalid)
    end)

    it("tells numbers apart as Lua does", function()
      local cache = ui.queries(host)
      local large = 9007199254740992
      for i = 0, 3 do cache:set({ "id", large + i }, i) end
      for i = 0, 3 do
        -- Without integers, two of these are the same number.
        local expected = i
        for j = i + 1, 3 do if large + j == large + i then expected = j end end
        assert.equal(expected, cache:get({ "id", large + i }))
      end
      cache:set({ "id", 2 ^ 60 }, "power")
      assert.equal("power", cache:get({ "id", 1152921504606846976 }))
      cache:set({ "id", 1 }, "one")
      assert.equal("one", cache:get({ "id", 1.0 }))
      assert.is_nil(cache:get({ "id", "1" }))
    end)
  end)
end)
