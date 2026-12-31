-- The questions before a write in Files: what they check first, what the write is
-- then bound to, and what they say afterwards. Every command answers when told to.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local commander = assert(loadfile(root .. "/plugins/files/commander.lua"))()
local transfer_ui = assert(loadfile(root .. "/plugins/files/transfer_ui.lua"))()

describe("A question before a write in Files", function()
  local app, panel, jobs, rows, now, writes, outcome, old_rex, motion

  local function entry(path, kind)
    return { path = path, name = path:match("[^/]+$"), kind = kind or "file", is_dir = kind == "directory",
      size = 5, mtime = 100, mode = "-rw-r--r--" }
  end
  local function draw(w, h)
    local out = app:frame(w or 100, h or 24)
    for i, line in ipairs(out) do out[i] = line:gsub("\27%[[%d;:]*m", "") end
    return table.concat(out, "\n")
  end
  local function shows(text, w, h)
    local screen = draw(w, h)
    assert(screen:find(text, 1, true), "No " .. text .. " in\n" .. screen)
  end
  local function poll() for _ = 1, 4 do app:poll_work(os.clock()) end end
  -- A finished dialog shows its result for a moment.
  local function close() app:poll_work(os.clock() + 1) end
  -- Lets the oldest running command of that name answer.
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
  local function choose(name)
    for i, row in ipairs(panel.list.rows) do if row.item.name == name then panel.list:select(i) return end end
    error("No row " .. name)
  end
  local function mark(...)
    for _, name in ipairs({ ... }) do
      choose(name)
      app:handle("mark")
    end
  end
  local function marked()
    local names = {}
    for _, e in ipairs(panel.list:selected_items()) do names[#names + 1] = e.name end
    table.sort(names)
    return table.concat(names, " ")
  end
  local function press(letter)
    draw()
    app:handle("accelerator", letter)
    poll()
  end

  before_each(function()
    old_rex, motion = rawget(_G, "rex"), ui.motion_enabled()
    ui.set_motion(false)
    jobs, writes, outcome = {}, {}, {}
    rows = { entry("/a/one"), entry("/a/two"), entry("/a/sub", "directory") }
    now = {}
    for _, e in ipairs(rows) do
      now[e.path] = { kind = e.kind, size = 5, mtime = 100, mode = e.mode, identity = "id " .. e.path }
    end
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
      format = function(loc) return (loc.host and "ssh://" .. loc.host or "") .. loc.path end,
      parse = function(text, base, exec)
        if exec then exec({ "parse" }) end
        return { host = base.host, path = text }
      end,
      list = function(loc, exec)
        exec({ "list" })
        if loc.path == "/a/sub" then return { entry("/a/sub/inside") }, nil, loc end
        local copy = {}
        for i, e in ipairs(rows) do copy[i] = entry(e.path, e.kind) end
        return copy, nil, loc
      end,
      identify = function(locs, exec)
        exec({ "identify" })
        if now.problem then return nil, now.problem end
        local found = {}
        for i, loc in ipairs(locs) do found[i] = now[loc.path] or { missing = true } end
        return found
      end,
    }
    local ops = setmetatable({}, { __index = function(_, name)
      return function(from, to, work)
        work.exec({ name })
        if work.cancelled and not outcome.late then return nil, "Cancelled" end
        writes[#writes + 1] = { name = name, from = from, to = to }
        local result = outcome[from.path]
        if result then return result[1], result[2], result[3] end
        return true
      end
    end })
    app, panel = commander.new(ui, fs, ops, { start = { path = "/a" }, icons = false,
      preferences = ui.preferences("files", false), transfer_ui = transfer_ui.new(ui, fs, false), host = host })
    answer("list")
  end)
  after_each(function()
    _G.rex = old_rex
    ui.set_motion(motion)
  end)

  it("opens at once and lets nothing start before the look has answered", function()
    choose("one")
    app:handle("remove")
    shows("Checking…")
    press("d")
    assert.equal("identify", waiting())
    now["/a/one"].size = 7
    answer("identify")
    shows("Changed · 7 B")
    press("d")
    assert.equal("remove", waiting())
    shows("Deleting")
    answer("remove")
    assert.same({ { name = "remove", from = { path = "/a/one", identity = "id /a/one" } } }, writes)
    -- The folder is read again without holding up the viewer.
    assert.equal("list", waiting())
    answer("list")
    close()
    assert.equal(0, #app.pages)
  end)

  it("keeps the item it showed, whatever is at that path later", function()
    choose("one")
    app:handle("remove")
    answer("identify")
    now["/a/one"] = { kind = "file", size = 9, mtime = 200, mode = "-rw-r--r--", identity = "another" }
    press("d")
    answer("remove")
    assert.equal("id /a/one", writes[1].from.identity)
  end)

  it("offers nothing when the item is gone, is something else or cannot be checked", function()
    choose("one")
    for _, case in ipairs({
      { "No longer exists", function() now["/a/one"] = nil end },
      { "Is now a folder", function()
        now["/a/one"] = { kind = "directory", mode = "d", mtime = 1, identity = "x" }
      end },
      { "Host is away", function() now.problem = "Host is away" end },
    }) do
      case[2]()
      app:handle("remove")
      answer("identify")
      shows(case[1])
      shows(case[1], 40, 5)
      press("d")
      assert.equal("", waiting())
      app:handle("quit")
      assert.equal(0, #app.pages)
    end
    assert.same({}, writes)
  end)

  it("skips one item with a problem, says so and keeps its mark", function()
    mark("one", "two")
    now["/a/one"] = nil
    app:handle("remove")
    answer("identify")
    shows("No longer exists")
    press("d")
    answer("remove")
    answer("list")
    assert.equal(1, #writes)
    assert.equal("/a/two", writes[1].from.path)
    shows("Delete · 1 of 2 completed")
    shows("/a/one · No longer exists")
    app:handle("quit")
    assert.equal("one", marked())
  end)

  it("counts what is not confirmed apart, and shows where to look", function()
    mark("one", "two")
    outcome["/a/one"] = { nil, "Not confirmed: no answer. Check /a/.rex-files.x", "unsure" }
    outcome["/a/two"] = { true, "Deleted. A private folder remains at /a/.rex-files.y" }
    app:handle("remove")
    answer("identify")
    press("d")
    answer("remove")
    answer("remove")
    answer("list")
    shows("Delete · 1 of 2 completed · 1 not confirmed")
    shows("/a/.rex-files.x")
    shows("/a/.rex-files.y")
    app:handle("quit")
    assert.equal("one", marked())
  end)

  it("stops after the running item and reports what was done", function()
    mark("one", "two")
    outcome.late = true
    app:handle("remove")
    answer("identify")
    press("d")
    app:handle("quit")
    assert.equal("remove", waiting())
    answer("remove")
    answer("list")
    close()
    assert.equal(1, #writes)
    assert.equal(0, #app.pages)
    assert.equal(1, #panel.list:selected_items())
  end)

  it("does nothing once Files shows another folder", function()
    choose("one")
    app:handle("remove")
    answer("identify")
    panel.loc = { path = "/b" }
    press("d")
    shows("another folder")
    assert.same({}, writes)
    assert.equal("", waiting())
  end)

  it("shows the present mode before it changes it", function()
    choose("one")
    app:handle("chmod")
    app:handle("insert", "0600")
    app:handle("open")
    now["/a/one"].mode = "-rwxr-xr-x"
    shows("-rw-r--r-- → 0600")
    press("a")
    assert.equal("identify", waiting())
    answer("identify")
    shows("-rwxr-xr-x → 0600")
    press("a")
    answer("chmod")
    answer("list")
    assert.same({ { name = "chmod", from = { path = "/a/one", identity = "id /a/one" }, to = "0600" } }, writes)
  end)

  it("keeps the name in view beside a long note", function()
    choose("one")
    app:handle("remove")
    now["/a/one"].size = 2048
    answer("identify")
    assert(draw(30, 6):find("one +Changed"))
  end)

  it("reads what a folder contains without holding up the viewer", function()
    choose("sub")
    app:handle("remove")
    answer("identify")
    draw()
    app:handle("last")
    app:handle("open")
    shows("Loading…")
    answer("list")
    shows("inside")
  end)

  it("creates and renames in the background", function()
    app:handle("mkdir")
    app:handle("insert", "new")
    app:handle("open")
    press("n")
    assert.equal("mkdir", waiting())
    shows("Creating")
    answer("mkdir")
    answer("list")
    close()
    choose("one")
    app:handle("rename")
    app:handle("insert", "three")
    app:handle("open")
    shows("/a/one  →  /a/three")
    press("r")
    assert.equal("identify", waiting())
    answer("identify")
    press("r")
    answer("move")
    answer("list")
    close()
    assert.equal(0, #app.pages)
    assert.same({ { name = "mkdir", from = { path = "/a/new" } },
      { name = "move", from = { path = "/a/one", identity = "id /a/one" }, to = { path = "/a/three" } } }, writes)
  end)
end)
