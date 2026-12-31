-- Folder reads of the Files manager with answers that take their time.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local commander = assert(loadfile(root .. "/plugins/files/commander.lua"))()

describe("Files manager reads", function()
  local app, panel, jobs, dirs, notices, changed, writes, watch, old_rex

  local function entry(path, kind)
    return { path = path, name = path:match("[^/]+$"), kind = kind or "file", is_dir = kind == "directory",
      size = 5, mtime = 100, mode = "-rw-r--r--" }
  end
  local function names()
    local out = {}
    for i, row in ipairs(panel.list.rows) do out[i] = row.item.name end
    return table.concat(out, " ")
  end
  local function draw()
    local rows = app:frame(100, 20)
    for i, line in ipairs(rows) do rows[i] = line:gsub("\27%[[%d;]*m", "") end
    return table.concat(rows, "\n")
  end
  local function poll() for _ = 1, 4 do app:poll_work() end end
  -- Answer the oldest open read of a folder.
  local function answer(path, rows)
    for _, job in ipairs(jobs) do
      if job.path == path and not job.done and not job.killed then
        job.done = true
        if rows == nil then job.rows = dirs[path] or false else job.rows = rows end
        poll()
        return
      end
    end
    error("Nothing reads " .. path)
  end
  local function open_reads()
    local out = {}
    for _, job in ipairs(jobs) do if not job.done and not job.killed then out[#out + 1] = job.path end end
    return table.concat(out, " ")
  end
  local function choose(name)
    for i, row in ipairs(panel.list.rows) do if row.item.name == name then panel.list:select(i) return end end
    error("No row " .. name)
  end

  before_each(function()
    old_rex = rawget(_G, "rex")
    ui.set_motion(false)
    jobs, notices, changed, writes = {}, {}, nil, 0
    dirs = {
      ["/a"] = { entry("/a/b", "directory"), entry("/a/one") },
      ["/a/b"] = { entry("/a/b/two") },
      ["/c"] = { entry("/c/three") },
    }
    local host = { exec = setmetatable({ start = function(argv)
      local job = { path = argv[2] }
      function job:running() return not self.done and not self.killed end
      function job:wait() return self.rows end
      function job:kill() self.killed = true end
      jobs[#jobs + 1] = job
      return job
    end }, { __call = function(_, argv) error("This would block the viewer: " .. argv[2], 0) end }) }
    _G.rex = host
    local fs = {
      format = function(loc) return (loc.host and "ssh://" .. loc.host or "") .. loc.path end,
      parse = function(text, base) return { host = base.host, path = text } end,
      list = function(loc, exec)
        local rows = (exec or host.exec)({ "list", loc.path })
        if not rows then return nil, "Cannot read " .. loc.path end
        local copy = {}
        for i, e in ipairs(rows) do copy[i] = entry(e.path, e.kind) end
        return copy, nil, loc
      end,
    }
    local ops = setmetatable({}, { __index = function() return function() writes = writes + 1 return true end end })
    watch = { set = function(_, _, paths) watch.paths = paths end, hold = function() end,
      poll = function() local out = changed changed = nil return out end }
    app, panel = commander.new(ui, fs, ops, { start = { path = "/a" }, icons = false, watch = watch,
      preferences = ui.preferences("files", false), transfer_ui = {}, open = function() return true end })
    app.host = host
    local notify = app.notify
    function app:notify(text, ...)
      if text then notices[#notices + 1] = tostring(text) end
      return notify(self, text, ...)
    end
  end)
  after_each(function() _G.rex = old_rex end)

  it("draws before the first folder has answered", function()
    assert.truthy(draw():find("Loading", 1, true))
    answer("/a")
    assert.equal("b one", names())
    assert.falsy(draw():find("Loading", 1, true))
  end)

  it("shows the reason when the first read fails, and reads again on refresh", function()
    answer("/a", false)
    assert.truthy(draw():find("Cannot read /a", 1, true))
    app:refresh()
    poll()
    answer("/a")
    assert.equal("b one", names())
    assert.is_nil(panel.failed)
  end)

  it("keeps the folder until the next one answers", function()
    answer("/a")
    choose("b")
    app:handle("root")
    assert.equal("/a", panel.loc.path)
    assert.equal("b one", names())
    answer("/a/b")
    assert.equal("/a/b", panel.loc.path)
    assert.equal("two", names())
  end)

  it("follows the last of two choices, whichever answers first", function()
    answer("/a")
    panel.visit({ path = "/c" })
    panel.visit({ path = "/a/b" })
    assert.equal("/a/b", open_reads())
    answer("/a/b")
    assert.equal("/a/b", panel.loc.path)
    assert.equal(2, #panel.history)
  end)

  it("stays where it is when a folder can't be read", function()
    answer("/a")
    panel.visit({ path = "/gone" })
    answer("/gone")
    assert.equal("/a", panel.loc.path)
    assert.equal("b one", names())
    assert.is_nil(panel.failed)
    assert.equal("Cannot read /gone", notices[#notices])
  end)

  it("keeps old rows after a failed refresh and changes no files with them", function()
    answer("/a")
    app:refresh()
    poll()
    answer("/a", false)
    assert.equal("b one", names())
    assert.truthy(draw():find("Not up to date", 1, true))
    app:handle("remove")
    app:handle("mkdir")
    assert.equal(0, #app.pages)
    assert.equal(0, writes)
    app:refresh()
    poll()
    answer("/a")
    assert.falsy(draw():find("Not up to date", 1, true))
  end)

  it("expands a folder when its rows arrive", function()
    answer("/a")
    choose("b")
    app:handle("right")
    assert.equal("/a/b", open_reads())
    assert.equal("b one", names())
    draw()
    answer("/a/b")
    assert.equal("b two one", names())
  end)

  it("keeps an expansion that a refresh overtakes", function()
    answer("/a")
    choose("b")
    app:handle("right")
    app:refresh()
    poll()
    answer("/a")
    assert.equal("b one", names())
    answer("/a/b")
    assert.equal("b two one", names())
  end)

  it("drops the rows of an expansion after moving on", function()
    answer("/a")
    choose("b")
    app:handle("right")
    panel.visit({ path = "/c" })
    answer("/c")
    assert.equal("", open_reads())
    assert.equal("three", names())
    assert.is_nil(next(panel.children))
  end)

  it("folds a folder again when it can't be read", function()
    answer("/a")
    choose("b")
    app:handle("right")
    answer("/a/b", false)
    assert.equal("b one", names())
    assert.equal("Cannot read /a/b", notices[#notices])
    choose("b")
    app:handle("right")
    answer("/a/b")
    assert.equal("b two one", names())
  end)

  it("reads a watched change in the background, with its open folders", function()
    answer("/a")
    choose("b")
    app:handle("right")
    answer("/a/b")
    changed = { ["/a"] = true }
    app.auto_refresh.run(app)
    dirs["/a"][3] = entry("/a/zed")
    dirs["/a/b"][2] = entry("/a/b/three")
    answer("/a")
    assert.equal("b two one", names())
    answer("/a/b")
    assert.equal("b three two one zed", names())
    assert.same({ "/a", "/a/b" }, watch.paths)
  end)

  it("leaves a visit alone when a change is reported meanwhile", function()
    answer("/a")
    panel.visit({ path = "/c" })
    changed = { ["/a"] = true }
    app.auto_refresh.run(app)
    app:refresh()
    poll()
    assert.equal("/c", open_reads())
    answer("/c")
    assert.equal("/c", panel.loc.path)
    assert.equal("", open_reads())
  end)

  it("waits in the path prompt and stays there when the folder can't be read", function()
    answer("/a")
    app:handle("path")
    draw()
    app:handle("insert", "/gone")
    app:handle("open")
    assert.equal(1, #app.pages)
    answer("/gone")
    assert.equal(1, #app.pages)
    assert.truthy(draw():find("Cannot read /gone", 1, true))
    app:handle("select_all")
    app:handle("insert", "/c")
    app:handle("open")
    answer("/c")
    assert.equal(0, #app.pages)
    assert.equal("/c", panel.loc.path)
  end)

  it("drops the path prompt's read when it is closed or edited", function()
    answer("/a")
    app:handle("path")
    draw()
    app:handle("insert", "/c")
    app:handle("open")
    app:handle("insert", "x")
    assert.equal("", open_reads())
    app:handle("open")
    app:handle("quit")
    poll()
    assert.equal("", open_reads())
    assert.equal("/a", panel.loc.path)
  end)

  it("names the folder of another machine while it reads it", function()
    answer("/a")
    panel.visit({ path = "/c" })
    assert.falsy(draw():find("Reading", 1, true))
    panel.visit({ host = "box", path = "/c" })
    assert.truthy(draw():find("Reading ssh://box/c", 1, true))
    answer("/c")
    assert.falsy(draw():find("Reading", 1, true))
  end)

  it("finds a place in the background and lets a later choice win", function()
    answer("/a")
    local done
    panel.visit(function(exec) exec({ "locate", "/where" }) return { path = "/c" } end, nil,
      function(ok) done = ok end, true)
    assert.equal("/where", open_reads())
    assert.is_true(panel.going().follow)
    panel.visit({ path = "/a/b" })
    answer("/a/b")
    assert.equal("/a/b", panel.loc.path)
    assert.is_nil(done)
  end)
end)
