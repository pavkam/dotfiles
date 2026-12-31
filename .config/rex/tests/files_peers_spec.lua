-- What a Files pane asks of and does for other Files panes. Every look at them and
-- every folder answers when told to.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local commander = assert(loadfile(root .. "/plugins/files/commander.lua"))()
local transfer_ui = assert(loadfile(root .. "/plugins/files/transfer_ui.lua"))()

describe("Files and its other panes", function()
  local app, panel, jobs, folders, peers, inbox, told, looks, writes, opened, old_rex, motion, problem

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
  local function tick()
    app:on_tick(os.time())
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
      list = function(loc, exec)
        exec({ "list" .. loc.path })
        local rows = {}
        if not folders[loc.path] then return nil, "Cannot read " .. loc.path end
        for i, e in ipairs(folders[loc.path]) do rows[i] = entry(e.path, e.size) end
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
      exec({ "panes" })
      looks[#looks + 1] = names and "list with names" or "list"
      if problem then return nil, problem end
      local found = {}
      for n in pairs(peers) do found[#found + 1] = record(n, names) end
      return found, nil, { id = id(1), label = "Mine", window_id = "w", session_id = "s" }
    end
    function panes.get(n, exec)
      exec({ "pane" })
      looks[#looks + 1] = "get"
      local found = record(n)
      if found then return found end
      return nil, "This Files pane is no longer available"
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
    function panes.later() again = true end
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
      problem = "Rex is away"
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
          if #app.pages == 0 then app:handle("transfer_copy") end
          peers[id(2)] = { path = "/b" }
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
    assert.equal("pane", waiting())
    peers[id(3)] = { path = "/c" }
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

    it("stops when something else is opened", function()
      answer("list/a")
      app:handle("mkdir")
      assert.equal("", tick())
      app:handle("quit")
      shows("Compare stopped")
      assert.equal("", waiting())
      assert.equal("", marked())
      assert.same({}, told)
    end)

    it("is not decided on what was read before a write here", function()
      answer("list/a")
      choose("one")
      app:handle("remove")
      answer("identify")
      draw()
      app:handle("accelerator", "d")
      answer("remove")
      answer("list/a")
      answer("panes")
      if #app.pages > 0 then app:handle("quit") end
      assert.same({ "remove /a/one" }, writes)
      answer("list/b")
      answer("pane")
      shows("files changed meanwhile")
      assert.equal("", marked())
      assert.same({ }, told)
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
      for _, change in ipairs({ "mark", "there", "gone", "question" }) do
        if waiting() == "" then
          app:handle("compare")
          answer("panes")
          draw()
          app:handle("open")
          answer("pane")
        end
        answer("list/a")
        answer("list/b")
        if change == "mark" then
          choose("one")
          app:handle("mark")
        elseif change == "there" then peers[id(2)] = { path = "/c" }
        elseif change == "gone" then peers[id(2)] = nil
        else app:handle("mkdir") end
        answer("pane")
        assert.equal(change == "mark" and "one" or "", marked())
        assert.same({}, told)
        if marked() ~= "" then app:handle("quit") end
        if #app.pages > 0 then app:handle("quit") end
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
      assert.equal("", tick())
      assert.equal(1, #inbox)
      assert.equal("", marked())
      app:handle("quit")
      peers[id(2)] = { path = "/c" } -- the sender has moved on
      assert.equal("events", tick())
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
      tick()
      answer("events")
      answer("pane")
      answer("list/a")
      answer("list/b")
      answer("pane")
      assert.equal("two", marked())
      assert.equal(0, #inbox)
      assert.same({}, told)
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
