-- What Git says about the folder on screen, with answers that take their time.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."

describe("Files Git facts", function()
  local ui, app, manager, jobs, old_rex, old_ui, listings, shown, follow, pane

  local function kind(argv)
    if argv[1] == "git" then return argv[12], argv[5] end
    if argv[1] == "rex" and argv[3] == "call" then return "place" end
    local line = table.concat(argv, " ")
    if line:find(" detect ", 1, true) then return "detect", argv[#argv - 1] end
    if line:find("files list", 1, true) then return "list", argv[#argv] end
    if line:find("files locate", 1, true) then return "locate", argv[#argv] end
    return "other"
  end
  local function draw()
    local page = manager
    local rows = page:frame(100, 20)
    for i = 1, 20 do rows[i] = (rows[i] or ""):gsub("\27%[[%d;]*m", "") end
    return table.concat(rows, "\n")
  end
  local function poll()
    for _ = 1, 4 do
      manager:poll_work()
      app:poll_work()
    end
  end
  local function find(name, path)
    for _, job in ipairs(jobs) do
      if job.kind == name and (not path or job.path == path) and not job.done and not job.killed then return job end
    end
    return nil
  end
  local function answer(name, path, result)
    local job = assert(find(name, path), "Nothing asks for " .. name .. " " .. tostring(path))
    job.done, job.result = true, result
    poll()
    return job
  end
  local function ok(text) return { ok = true, code = 0, stdout = text, stderr = "" } end
  local function no(code, text) return { ok = false, code = code or 1, stdout = "", stderr = text or "" } end
  local function list(path)
    answer("list", path)
    draw()
    poll()
  end
  -- The repository of a folder, its branch and its changed files.
  local function repo(path, at, branch, status)
    answer("rev-parse", path, ok(at .. "\ntrue\n"))
    answer("symbolic-ref", at, ok(branch .. "\n"))
    if status then answer("status", at, ok(status)) end
  end

  before_each(function()
    old_rex, old_ui = rawget(_G, "rex"), rawget(_G, "ui")
    jobs = {}
    listings = {}
    local function start(argv)
      local name, path = kind(argv)
      local job = { argv = argv, kind = name, path = path }
      function job:running() return not self.done and not self.killed end
      function job:wait() return self.result end
      function job:kill() self.killed = true end
      jobs[#jobs + 1] = job
      return job
    end
    _G.rex = { block_id = "viewer", session_id = "session", args = { path = "/r", manager = true, icons = false,
        work_block = "work", source_block = "work", ui_path = root .. "/lib/ui.lua" },
      exec = setmetatable({ start = start },
        { __call = function(_, argv) error("This would block the viewer: " .. table.concat(argv, " "), 0) end }),
      json = { encode = function() return "{}" end, decode = function(text)
        return type(text) == "table" and text or {}
      end },
      block = { call = function() end }, session = {} }
    ui = dofile(root .. "/lib/ui.lua")
    _G.ui = ui
    ui.set_motion(false)
    ui.reload_state = nil
    -- Never the settings of whoever runs this.
    local preferences = ui.preferences
    ui.preferences = function(plugin) return preferences(plugin, false) end
    -- The spec says where the work pane is.
    pane = { kind = "unreachable", id = "unreachable" }
    ui.host.where = function()
      local copy = {}
      for name, value in pairs(pane) do copy[name] = value end
      return copy
    end
    local real_follow = ui.host.follow
    ui.host.follow = function(page, opts)
      follow = opts
      return real_follow(page, opts)
    end
    local real = loadfile
    -- Folders answer when the spec says so. Everything else is the real viewer.
    _G.loadfile = function(path, ...)
      if path:match("directory_panes%.lua$") then
        return function() return { new = function()
          return { id = "block:00000000", get = function() end, list = function() return {} end,
            publish = function() return true end, set_marks = function() return true end, relabel = function() end,
            waiting = function() return false end }
        end } end
      end
      if path:match("watch%.lua$") then
        return function() return { new = function()
          return { set = function() end, hold = function() end, poll = function() end, stop = function() end }
        end } end
      end
      local chunk = assert(real(path, ...))
      if not path:match("location%.lua$") then return chunk end
      return function(...)
        local fs = chunk(...)
        fs.list = function(loc, exec)
          exec({ "files list", loc.path })
          if not listings[loc.path] then return nil, "Cannot read " .. loc.path end
          local rows = {}
          for i, name in ipairs(listings[loc.path]) do
            rows[i] = { name = name, path = loc.path .. "/" .. name, kind = "file", is_dir = false,
              size = 1, mtime = 1 }
          end
          return rows, nil, loc
        end
        fs.locate = function(where, exec)
          exec({ "files locate", where.cwd })
          if where.lost then return nil, "Cannot reach box" end
          return { path = where.cwd }
        end
        return fs
      end
    end
    -- The run loop is the spec's own.
    local build = ui.app
    ui.app = function(opts)
      local page = build(opts)
      manager = manager or page
      page.run = function(self, _, current) shown = current return self end
      return page
    end
    manager, app, shown = nil, nil, nil
    listings["/r"], listings["/r/sub"], listings["/other"], listings["/plain"] =
      { "one.lua" }, { "two.lua" }, { "three.lua" }, { "four.lua" }
    local ran, err = pcall(assert(real(root .. "/plugins/files/browser.lua")))
    _G.loadfile = real
    assert(ran, err)
    -- The Git page is what the run loop shows on another tab.
    for i = 1, 20 do
      local name, value = debug.getupvalue(shown, i)
      if name == "app" then app = value end
    end
    draw()
    poll()
  end)
  after_each(function() _G.rex, _G.ui = old_rex, old_ui end)

  local function visit(path)
    manager:handle("path")
    draw()
    manager:handle("insert", path)
    manager:handle("open")
    list(path)
  end

  it("draws the files before Git has answered, then adds its tabs, branch and marks", function()
    assert.truthy(find("rev-parse", "/r"))
    list("/r")
    local early = draw()
    assert.truthy(early:find("one.lua", 1, true))
    assert.falsy(early:find("Git Log", 1, true))
    repo("/r", "/r", "main", " M one.lua\0")
    local late = draw()
    assert.truthy(late:find("Git Log", 1, true))
    assert.truthy(late:find("main", 1, true))
    assert.truthy(late:find("\nM ", 1, true))
  end)

  it("keeps tabs and marks while moving inside a repository", function()
    list("/r")
    repo("/r", "/r", "main", " M one.lua\0?? sub/two.lua\0")
    visit("/r/sub")
    assert.truthy(find("rev-parse", "/r/sub"))
    local text = draw()
    assert.truthy(text:find("Git Log", 1, true))
    assert.truthy(text:find("\n? ", 1, true))
    repo("/r/sub", "/r", "main")
    assert.truthy(draw():find("Git Log", 1, true))
  end)

  it("shows nothing of one repository in another place", function()
    list("/r")
    repo("/r", "/r", "main", " M one.lua\0")
    visit("/plain")
    assert.falsy(draw():find("Git Log", 1, true))
    assert.falsy(draw():find("main", 1, true))
    answer("rev-parse", "/plain", no(128, "fatal: not a git repository (or any of the parent directories): .git"))
    assert.falsy(draw():find("Git Log", 1, true))
  end)

  it("ignores the answer about a folder that was left", function()
    list("/r")
    local slow = assert(find("rev-parse", "/r"))
    visit("/other")
    slow.done, slow.result = true, ok("/r\ntrue\n")
    poll()
    assert.falsy(draw():find("Git Log", 1, true))
    repo("/other", "/other", "dev", "")
    assert.truthy(draw():find("dev", 1, true))
  end)

  it("keeps what is known when Git gives no answer on refresh", function()
    list("/r")
    repo("/r", "/r", "main", " M one.lua\0")
    manager:refresh()
    poll()
    list("/r")
    answer("rev-parse", "/r", no(255, "Connection closed"))
    local text = draw()
    assert.truthy(text:find("Git Log", 1, true))
    assert.truthy(text:find("\nM ", 1, true))
  end)

  it("shows the facts of a repository again after a quick look elsewhere", function()
    list("/r")
    local slow = assert(find("rev-parse", "/r"))
    visit("/other")
    local other = assert(find("rev-parse", "/other"))
    visit("/r")
    other.done, other.result = true, ok("/other\ntrue\n")
    slow.done, slow.result = true, ok("/wrong\ntrue\n")
    poll()
    assert.falsy(draw():find("Git Log", 1, true))
    repo("/r", "/r", "main", " M one.lua\0")
    assert.truthy(draw():find("main", 1, true))
    assert.falsy(draw():find("dev", 1, true))
  end)

  local function move(cwd, lost)
    local place = { kind = lost and "ssh" or "local", id = "place", cwd = cwd, lost = lost }
    follow.on_cwd(manager, place, { kind = "local", id = "local" })
  end

  it("goes on following after a place could not be looked up", function()
    list("/r")
    move("/other", true)
    answer("locate", "/other")
    assert.truthy(draw():find("one.lua", 1, true))
    move("/other")
    answer("locate", "/other")
    list("/other")
    assert.truthy(draw():find("three.lua", 1, true))
  end)

  it("goes on following when a choice made meanwhile fails", function()
    list("/r")
    move("/other")
    assert.truthy(find("locate", "/other"))
    manager:handle("parent")
    assert.falsy(find("locate", "/other"))
    list("/")
    answer("locate", "/other")
    list("/other")
    assert.truthy(draw():find("three.lua", 1, true))
  end)

  it("follows the way back when the pane was away between two lookups", function()
    local now = os.time() + 10
    local function look()
      now = now + 2
      manager:poll_work(now)
      manager:poll_work(now)
      poll()
    end
    pane = { kind = "local", id = "local", cwd = "/r" }
    list("/r")
    look()
    visit("/plain")
    pane.cwd = "/other"
    for _, action in ipairs(manager.actions()) do
      if action.label == "Resume following" then action.run() end
    end
    poll()
    answer("locate", "/other")
    list("/other")
    assert.truthy(draw():find("three.lua", 1, true))
    pane.cwd = "/r"
    look()
    answer("locate", "/r")
    list("/r")
    assert.truthy(draw():find("one.lua", 1, true))
  end)

  it("stops following after a choice of its own", function()
    list("/r")
    visit("/plain")
    move("/other")
    assert.falsy(find("locate", "/other"))
  end)

  it("says once why the provider is unknown, on the page that is shown", function()
    local told = {}
    for name, page in pairs({ files = manager, git = app }) do
      local notify = page.notify
      function page:notify(text, ...)
        if text then told[#told + 1] = name .. ": " .. text end
        return notify(self, text, ...)
      end
    end
    list("/r")
    repo("/r", "/r", "main", "")
    answer("detect", "/r", ok({ error = "Offline" }))
    draw()
    assert.same({ "files: Provider unavailable · Offline" }, told)
    manager:handle(manager:binding("\18"))
    draw()
    poll()
    answer("detect", "/r", ok({ error = "Offline" }))
    draw()
    assert.equal(2, #told)
    assert.equal(told[1], told[2])
    manager:handle("tab")
    app:frame(100, 20)
    poll()
    assert.truthy(table.concat(app:frame(100, 20), "\n"):find("Provider unavailable", 1, true))
    assert.equal(2, #told)
  end)

  it("follows a branch change on refresh", function()
    list("/r")
    repo("/r", "/r", "main", " M one.lua\0")
    manager:refresh()
    poll()
    repo("/r", "/r", "next")
    assert.truthy(draw():find("next", 1, true))
    assert.truthy(find("status", "/r"))
  end)
end)
