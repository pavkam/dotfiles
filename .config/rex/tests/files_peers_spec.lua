-- What a Files pane asks of and does for other Files panes. Every look at them and
-- every folder answers when told to.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local commander = assert(loadfile(root .. "/plugins/files/commander.lua"))()
local transfer_ui = assert(loadfile(root .. "/plugins/files/transfer_ui.lua"))()

describe("Files and its other panes", function()
  local app, panel, jobs, folders, peers, inbox, told, looks, writes, opened, old_rex, motion, problem, paused

  local function entry(path, size)
    return { path = path, name = path:match("[^/]+$"), kind = "file", is_dir = false, size = size or 5, mtime = 100,
      mode = "-rw-r--r--" }
  end
  local function id(n) return ("block:00000000-0000-7000-8000-%012d"):format(n) end
  local function draw()
    local out = app:frame(100, 24)
    for i = 1, 24 do out[i] = (out[i] or ""):gsub("\27%[[%d;:]*m", "") end
    return table.concat(out, "\n")
  end
  local function shows(text)
    local screen = draw()
    assert(screen:find(text, 1, true), "No " .. text .. " in\n" .. screen)
  end
  local function poll() for _ = 1, 4 do app:poll_work(os.clock()) end end
  local function answer(name)
    poll()
    for _, job in ipairs(jobs) do
      if job.name == name and not job.done then
        job.done = true
        poll()
        return
      end
    end
    error("Nothing runs " .. name)
  end
  local function waiting()
    poll()
    local names = {}
    for _, job in ipairs(jobs) do if not job.done then names[#names + 1] = job.name end end
    return table.concat(names, " ")
  end
  -- The run loop ticks only the page on top.
  local function tick()
    local page = app
    while #page.pages > 0 do page = page.pages[#page.pages] end
    if page.on_tick then page:on_tick(os.time()) end
    return waiting()
  end
  local function marked()
    local names = {}
    for _, e in ipairs(panel.list:selected_items()) do names[#names + 1] = e.name end
    table.sort(names)
    return table.concat(names, " ")
  end
  local function choose(name)
    for i, row in ipairs(panel.list.rows) do if row.item.name == name then panel.list:select(i) return end end
    error("No row " .. name)
  end
  local function event(kind, from, marks)
    inbox[#inbox + 1] = { source_id = id(2), kind = kind, marks = marks or 0, from = { path = from or "/b" },
      to = { path = "/a" } }
  end

  before_each(function()
    old_rex, motion = rawget(_G, "rex"), ui.motion_enabled()
    ui.set_motion(false)
    jobs, inbox, told, looks, writes, opened, problem = {}, {}, {}, {}, {}, {}, nil
    folders = { ["/a"] = { entry("/a/one"), entry("/a/two") }, ["/b"] = { entry("/b/one"), entry("/b/two", 9) },
      ["/c"] = { entry("/c/three") } }
    peers = { [id(2)] = { path = "/b" } }
    local host = { exec = setmetatable({ start = function(argv)
      local job = { name = argv[1] }
      function job:running() return not self.done end
      function job.wait() return true end
      function job:kill() self.done = true end
      jobs[#jobs + 1] = job
      return job
    end }, { __call = function(_, argv) error("This would block the viewer: " .. argv[1], 0) end }) }
    _G.rex = host
    local fs = {
      format = function(loc) return loc.path end,
      parse = function(text) return { path = text } end,
      -- A command answers what is true when it starts, not when it is heard.
      list = function(loc, exec)
        local rows
        for i, e in ipairs(folders[loc.path] or {}) do
          rows = rows or {}
          rows[i] = entry(e.path, e.size)
        end
        exec({ "list" .. loc.path })
        if not rows then return nil, "Cannot read " .. loc.path end
        return rows, nil, loc
      end,
      identify = function(locs, exec)
        exec({ "identify" })
        local found = {}
        for i, loc in ipairs(locs) do
          found[i] = { kind = "file", size = 5, mtime = 100, mode = "-rw-r--r--", identity = "id " .. loc.path }
        end
        return found
      end,
    }
    local ops = setmetatable({}, { __index = function(_, name)
      return function(from, to, work)
        work.exec({ name })
        writes[#writes + 1] = name .. " " .. from.path .. (to and " " .. to.path or "")
        return true
      end
    end })
    local function record(n, names)
      local loc = peers[n]
      return loc and { id = n, label = "Files", loc = { path = loc.path }, marks = loc.marks or 0, session_id = "s",
        window_id = "w", session_name = names and "Work" or nil }
    end
    local panes = { id = id(1), label = "Files" }
    function panes.list(exec, names)
      looks[#looks + 1] = names and "list with names" or "list"
      local found, failed = {}, problem
      for n in pairs(peers) do found[#found + 1] = record(n, names) end
      exec({ "panes" })
      if failed then return nil, failed end
      return found, nil, { id = id(1), label = "Mine", window_id = "w", session_id = "s" }
    end
    function panes.get(n, exec)
      looks[#looks + 1] = "get"
      local found, failed = record(n), problem
      exec({ "pane" })
      if failed then return nil, failed, false end
      if found then return found end
      return nil, "This Files pane is no longer available", true
    end
    function panes.notify(n, kind, from, to)
      if not peers[n] then return nil, "This Files pane is no longer available" end
      told[#told + 1] = kind .. " " .. from.path .. " " .. to.path
      return true
    end
    function panes.publish() return true end
    function panes.set_marks() return true end
    function panes.relabel(loc, exec)
      exec({ "label" })
      looks[#looks + 1] = "label " .. loc.path
    end
    function panes.focus(n, exec)
      exec({ "focus" })
      told[#told + 1] = "focus " .. n
      return true
    end
    function panes.open(loc)
      opened[#opened + 1] = loc.path
      return id(3)
    end
    local again = false
    function panes.waiting() return again or #inbox > (inbox.seen or 0) end
    function panes.events(exec)
      exec({ "events" })
      again, inbox.seen = false, #inbox
      local events = {}
      for i, e in ipairs(inbox) do events[i] = e end
      return events
    end
    function panes.done(e)
      assert.equal(e, table.remove(inbox, 1))
      inbox.seen = inbox.seen - 1
    end
    function panes.later(pause)
      again = not pause
      paused = pause or false
    end
    app, panel = commander.new(ui, fs, ops, { start = { path = "/a" }, icons = false, panes = panes,
      preferences = ui.preferences("files", false), transfer_ui = transfer_ui.new(ui, fs, false), host = host })
    answer("list/a")
    answer("label")
    looks = {}
  end)
  after_each(function()
    _G.rex = old_rex
    ui.set_motion(motion)
  end)

  describe("the picker", function()
    before_each(function()
      choose("one")
      app:handle("transfer_copy")
    end)

    it("is there at once and keeps the keys until the choice has been looked up", function()
      shows("Copy to Files pane")
      shows("Reading…")
      assert.equal("panes", waiting())
      answer("panes")
      assert.same({ "list with names" }, looks)
      shows("/b")
      draw()
      app:handle("open")
      assert.equal("pane", waiting())
      -- Typed ahead: nothing of it reaches the list behind.
      app:handle("open")
      answer("pane")
      assert.equal(1, #app.pages)
      shows("Copy files")
      assert.same({}, writes)
      assert.same({}, opened)
    end)

    it("says why there are no panes, and asks for a folder when there are none", function()
      app:handle("quit")
      problem = "Rex is away"
      app:handle("transfer_copy")
      answer("panes")
      shows("Rex is away")
      app:handle("quit")
      problem, peers = nil, {}
      app:handle("replace")
      answer("panes")
      assert.equal(1, #app.pages)
      shows("Destination directory")
    end)

    it("starts nothing when the pane has moved or gone, at any stage", function()
      for _, change in ipairs({ { path = "/c" }, false }) do
        for _, stage in ipairs({ "choice", "write" }) do
          peers[id(2)] = { path = "/b" }
          if #app.pages == 0 then app:handle("transfer_copy") end
          answer("panes")
          draw()
          if stage == "choice" then peers[id(2)] = change or nil end
          app:handle("open")
          answer("pane")
          if stage == "write" then
            shows("Copy files")
            peers[id(2)] = change or nil
            app:handle("accelerator", "o")
            answer("pane")
            shows("Destination unavailable or changed")
            app:handle("quit")
          end
          assert.equal(0, #app.pages)
          assert.same({}, writes)
          assert.same({}, told)
        end
      end
    end)

    it("tells the panes that show a changed folder, with one look for all", function()
      answer("panes")
      draw()
      app:handle("open")
      answer("pane")
      draw()
      app:handle("accelerator", "o")
      answer("pane")
      looks = {}
      answer("copy")
      answer("list/a")
      answer("panes")
      assert.same({ "copy /a/one /b/one" }, writes)
      assert.same({ "refresh /a /b" }, told)
      assert.same({ "list" }, looks)
    end)
  end)

  it("waits for a new pane with one look at a time, and lets go on Cancel", function()
    peers = {}
    choose("one")
    app:handle("replace")
    answer("panes")
    app:handle("text", "/c")
    app:handle("open")
    answer("list/c")
    assert.same({ "/c" }, opened)
    shows("Opening Files pane")
    assert.equal("pane", waiting())
    answer("pane")
    -- Not again at once.
    assert.equal("", waiting())
    app:poll_work(os.clock() + 1)
    peers[id(3)] = { path = "/c" }
    answer("pane")
    app:poll_work(os.clock() + 1)
    answer("pane")
    assert.is_nil(draw():find("Opening Files pane", 1, true))
    assert.equal(1, #app.pages)
  end)

  it("goes to another pane in the background", function()
    app:handle("switch_pane")
    answer("panes")
    draw()
    app:handle("open")
    answer("pane")
    assert.equal("focus", waiting())
    answer("focus")
    assert.same({ "focus " .. id(2) }, told)
  end)

  describe("Compare", function()
    before_each(function()
      app:handle("compare")
      answer("panes")
      draw()
      app:handle("open")
      answer("pane")
    end)

    it("marks and tells the other pane together, after the last look", function()
      shows("Comparing…")
      answer("list/a")
      answer("list/b")
      assert.equal("", marked())
      assert.same({}, told)
      answer("pane")
      assert.equal("two", marked())
      assert.same({ "compare /a /b" }, told)
    end)

    it("is dropped by Esc, with nothing marked or told", function()
      answer("list/a")
      app:handle("quit")
      shows("Compare cancelled")
      assert.is_nil(app.closed)
      assert.equal("", waiting())
      assert.equal("", marked())
      assert.same({}, told)
    end)

    it("is not decided on answers from before something else was opened", function()
      answer("list/a")
      answer("list/b")
      app:handle("mkdir")
      answer("pane")
      app:handle("quit")
      assert.equal("", waiting())
      shows("something else was opened")
      assert.equal("", marked())
      assert.same({}, told)
    end)

    it("is not decided on answers from before another tab was shown", function()
      answer("list/a")
      answer("list/b")
      panel.cover()
      answer("pane")
      shows("something else was opened")
      assert.equal("", marked())
      assert.same({}, told)
    end)

    it("says so when Rex does not answer the last look", function()
      answer("list/a")
      problem = "Rex is away"
      answer("list/b")
      answer("pane")
      shows("Rex is away")
      assert.equal("", marked())
      assert.same({}, told)
    end)

    it("keeps rows that a refresh brought during its reads", function()
      answer("list/a")
      folders["/a"][3] = entry("/a/new")
      app:on_refresh()
      poll()
      for _, job in ipairs(jobs) do if job.name == "list/a" then job.done = true end end
      poll()
      shows("new")
      answer("list/b")
      answer("pane")
      shows("new")
      assert.equal("new two", marked())
    end)

    it("changes nothing when marks, a folder or the pane changed meanwhile", function()
      for _, change in ipairs({ "mark", "there", "gone" }) do
        if waiting() == "" then
          app:handle("compare")
          answer("panes")
          draw()
          app:handle("open")
          answer("pane")
        end
        answer("list/a")
        if change == "mark" then
          choose("one")
          app:handle("mark")
        elseif change == "there" then peers[id(2)] = { path = "/c" }
        elseif change == "gone" then peers[id(2)] = nil end
        answer("list/b")
        answer("pane")
        assert.equal(change == "mark" and "one" or "", marked())
        assert.same({}, told)
        if marked() ~= "" then app:handle("quit") end
        peers[id(2)] = { path = "/b" }
      end
    end)
  end)

  describe("events", function()
    it("wait while a question is open, and are checked again when it is their turn", function()
      choose("one")
      app:handle("remove")
      event("compare")
      assert.equal("identify", tick())
      app:handle("quit")
      assert.equal("events", tick())
      -- Another question opens during the look at the sender.
      answer("events")
      assert.equal("pane", waiting())
      app:handle("mkdir")
      answer("pane")
      assert.equal("", tick())
      app:handle("quit")
      assert.equal("", tick()) -- hears the old answer and drops it
      assert.equal("events", tick())
      assert.equal(1, #inbox)
      assert.equal("", marked())
      peers[id(2)] = { path = "/c" } -- the sender has moved on
      answer("events")
      answer("pane")
      assert.equal(0, #inbox)
      assert.equal("", marked())
    end)

    it("keep a question's marks when their reads end after it has opened", function()
      event("compare")
      tick()
      answer("events")
      answer("pane")
      answer("list/a")
      choose("one")
      app:handle("remove")
      answer("list/b") -- the page below stands still
      assert.equal("identify", tick())
      assert.equal("", marked())
      assert.equal(1, #inbox)
      app:handle("quit")
      assert.equal("pane", tick())
      answer("pane")
      assert.equal("events", tick())
      answer("events")
      answer("pane")
      answer("list/a")
      answer("list/b")
      answer("pane")
      assert.equal("two", marked())
      assert.equal(0, #inbox)
      assert.same({}, told)
    end)

    it("keep their place when Rex does not answer, and are tried again after a pause", function()
      event("compare")
      tick()
      problem = "Rex is away"
      answer("events")
      answer("pane")
      assert.equal(1, #inbox)
      assert.is_true(paused)
      assert.equal("", tick())
      problem = nil
      event("refresh") -- a new one ends the pause
      assert.equal("events", tick())
      answer("events")
      answer("pane")
      answer("list/a")
      answer("list/b")
      answer("pane")
      assert.equal("two", marked())
      assert.equal(0, #inbox)
    end)

    it("are handled one after the other, and none is lost during a slow read", function()
      event("compare")
      tick()
      answer("events")
      event("refresh")
      assert.equal("pane", tick())
      event("compare", "/b", 1)
      answer("pane")
      answer("list/a")
      assert.equal("list/b", tick())
      answer("list/b")
      answer("pane")
      assert.equal("two", marked())
      assert.equal(2, #inbox)
      assert.equal("events", tick())
      answer("events")
      assert.equal(1, #inbox)
    end)

    it("leave marks alone that changed since the other pane looked", function()
      choose("one")
      app:handle("mark")
      event("compare", "/b", 0)
      tick()
      answer("events")
      answer("pane")
      assert.equal("one", marked())
      assert.equal(0, #inbox)
    end)

    it("stay in place when the viewer closes", function()
      event("refresh")
      tick()
      app:cancel_effects()
      assert.equal(1, #inbox)
    end)
  end)

  -- The real run loop with a fake terminal. A step is a key, or a function that
  -- does something and may return a key. A pass of the loop follows each one, and
  -- a second goes by.
  describe("in the run loop", function()
    local real, clock
    before_each(function()
      real = { input = ui.input, render = ui.render, full_screen = ui.full_screen, input_wait = ui.input_wait }
      ui.full_screen = function(_, _, run) run() end
      ui.input_wait, ui.render = function() end, function() end
      _G.rex.block = { call = function() return { rows = 24, columns = 100 } end }
      _G.rex.sleep = function() end
      local now = os.time()
      clock = stub(os, "time", function() return now end)
      function clock.advance() now = now + 1 end
    end)
    after_each(function()
      for name, value in pairs(real) do ui[name] = value end
      clock:revert()
    end)
    local function run(steps)
      local n, between = 0, false
      ui.input = function()
        return function()
          between = not between
          if not between then return "idle" end
          clock.advance()
          n = n + 1
          local step = steps[n]
          if type(step) == "function" then step = step() end
          return step or n > #steps and "quit" or "idle"
        end
      end
      app:run()
    end
    local function done(name)
      return function()
        for _, job in ipairs(jobs) do
          if job.name == name and not job.done then job.done = true return end
        end
        error("Nothing runs " .. name)
      end
    end
    local function other_moves()
      folders["/c"] = { entry("/c/three") }
      peers[id(2)] = { path = "/c", marks = 4 }
    end

    it("Compare does not use an answer from before a dialog that stayed open", function()
      local seen
      run{ "compare", done("panes"), "open", done("pane"), done("list/a"), done("list/b"), "mkdir", done("pane"),
        other_moves, false, false, false, false, "quit", false, function() seen = marked() end }
      assert.equal("", seen)
      assert.same({}, told)
    end)

    it("an event is looked at again after a dialog that stayed open", function()
      local seen, left
      event("compare")
      run{ false, done("events"), done("pane"), done("list/a"), done("list/b"), "mkdir", done("pane"),
        other_moves, false, false, false, false, "quit", false, function() left = #inbox end,
        done("events"), done("pane"), false, function() seen = marked() end }
      assert.equal(1, left)
      assert.equal("", seen)
      assert.equal(0, #inbox)
    end)
  end)

  it("names the pane after the last folder, and closing does not wait for that", function()
    panel.visit({ path = "/b" })
    answer("list/b")
    assert.equal("label", waiting())
    assert.is_false(ui.saving(app))
    panel.visit({ path = "/c" })
    answer("list/c")
    answer("label")
    assert.equal("", waiting())
    assert.same({ "label /c" }, looks)
  end)
end)
