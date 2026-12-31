-- What Git says about the folder on screen, with answers that take their time.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."

describe("Files Git facts", function()
  local ui, app, manager, jobs, old_rex, old_ui, listings, shown

  local function kind(argv)
    if argv[1] == "git" then return argv[12], argv[5] end
    if argv[1] == "rex" and argv[3] == "call" then return "place" end
    local line = table.concat(argv, " ")
    if line:find("files list", 1, true) then return "list", argv[#argv] end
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
        ui_path = root .. "/lib/ui.lua" },
      exec = setmetatable({ start = start },
        { __call = function(_, argv) error("This would block the viewer: " .. table.concat(argv, " "), 0) end }),
      json = { encode = function() return "{}" end, decode = function() return {} end },
      block = { call = function() end }, session = {} }
    ui = dofile(root .. "/lib/ui.lua")
    _G.ui = ui
    ui.set_motion(false)
    ui.reload_state = nil
    local real = loadfile
    -- Folders answer when the spec says so. Everything else is the real viewer.
    _G.loadfile = function(path, ...)
      if path:match("directory_panes%.lua$") then
        return function() return { new = function()
          return { id = "block:00000000", get = function() end, list = function() return {} end,
            publish = function() return true end, set_marks = function() return true end, poll = function() end }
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
            rows[i] = { name = name, path = loc.path .. "/" .. name, kind = "file", is_dir = false, size = 1, mtime = 1 }
          end
          return rows, nil, loc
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
    answer("rev-parse", "/plain", no(128, "not a git repository"))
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
