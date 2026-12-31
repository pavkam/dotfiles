-- Folder reads of the Files manager with answers that take their time.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local commander = assert(loadfile(root .. "/plugins/files/commander.lua"))()

describe("Files manager reads", function()
  local app, panel, jobs, dirs, notices, changed, writes, watch, old_rex, ops, transfer, blocking, later
  local searches, opened, launch, real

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
  local function poll() for _ = 1, 4 do app:poll_work(os.clock() + later) end end
  -- Answer the oldest open read of a folder.
  local function answer(path, rows)
    poll() -- a query starts its read between frames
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
    poll()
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
    jobs, notices, changed, writes, later = {}, {}, nil, 0, 0
    searches, opened, real = {}, {}, {}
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
      if argv[1] == "search" then searches[#searches].job = job end
      return job
    end }, { __call = function(_, argv)
      -- The reads after a write still block. Task 899 changes that.
      if blocking then return dirs[argv[2]] end
      error("This would block the viewer: " .. argv[2], 0)
    end }) }
    _G.rex = host
    local fs = {
      format = function(loc) return (loc.host and "ssh://" .. loc.host or "") .. loc.path end,
      parse = function(text, base) return { host = base.host, path = text } end,
      list = function(loc, exec)
        local rows = (exec or host.exec)({ "list", loc.path })
        if not rows then return nil, dirs.problem or "Cannot read " .. loc.path end
        local copy = {}
        for i, e in ipairs(rows) do copy[i] = entry(e.path, e.kind) end
        return copy, nil, real[loc.path] and { host = loc.host, path = real[loc.path] } or loc
      end,
      search = function(loc, query, _, exec)
        local search = { loc = loc, query = query }
        searches[#searches + 1] = search
        function search.done(rows)
          search.job.done, search.job.rows = true, rows
          poll()
        end
        return exec({ "search" })
      end,
    }
    transfer, blocking = {}, false
    ops = setmetatable({}, { __index = function() return function() writes = writes + 1 return true end end })
    watch = { set = function(_, _, paths) watch.paths = paths end, hold = function() end,
      poll = function() local out = changed changed = nil return out end }
    function launch(options)
      -- Each viewer has its own host table and with it its own cache.
      host = { exec = host.exec }
      _G.rex = host
      local opts = { start = { path = "/a" }, icons = false, watch = watch,
        preferences = ui.preferences("files", false), transfer_ui = transfer, host = host,
        open = function(_, loc) opened[#opened + 1] = loc return true end }
      for name, value in pairs(options or {}) do opts[name] = value end
      app, panel = commander.new(ui, fs, ops, opts)
      local notify = app.notify
      function app:notify(text, ...)
        if text then notices[#notices + 1] = tostring(text) end
        return notify(self, text, ...)
      end
    end
    launch()
  end)
  after_each(function() _G.rex = old_rex end)

  describe("an open search", function()
    local function find(text)
      app:handle("text", "/")
      app:handle("insert", text)
      app:poll_work(assert(app.source.due))
      return searches[#searches]
    end

    for name, place in pairs({ host = { host = "box", path = "/a" }, folder = { path = "/c" } }) do
      it("ends when the " .. name .. " changes", function()
        answer("/a")
        local search = find("two")
        search.done({ entry("/a/b/two") })
        assert.equal("/a/b/two", app:selected_value())
        panel.visit(place)
        -- The folder that is left stays on screen until the next one answers.
        assert.equal("/a/b/two", app:selected_value())
        answer(place.path)
        assert.is_nil(app.source)
        assert.falsy(draw():find("b/two", 1, true))
        app:handle("open")
        app:handle("preview")
        for _, loc in ipairs(opened) do assert.not_equal("/a/b/two", loc.path) end
      end)

      it("takes no answer that was on its way when the " .. name .. " changed", function()
        answer("/a")
        local search = find("two")
        panel.visit(place)
        answer(place.path)
        assert.is_true(search.job.killed)
        search.done({ entry("/a/b/two") })
        find("two")
        search.done({ entry("/a/b/two") })
        assert.is_nil(app:selected_value())
      end)
    end

    it("stays while the same folder is read again", function()
      answer("/a")
      find("two").done({ entry("/a/b/two") })
      panel.visit({ path = "/a" })
      answer("/a")
      assert.equal("/a/b/two", app:selected_value())
      app:handle("open")
      assert.same({ { path = "/a/b/two" } }, opened)
    end)

    it("gives no result of another place, whatever has changed it", function()
      answer("/a")
      find("two").done({ entry("/a/b/two") })
      panel.loc = { host = "box", path = "/a" }
      assert.is_nil(app:selected_value())
      app:handle("preview")
      app:handle("open")
      assert.same({}, opened)
      assert.truthy(draw():find("another folder now", 1, true))
    end)
  end)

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

  describe("the first folder", function()
    local function count(path)
      local n = 0
      for _, job in ipairs(jobs) do if job.path == path then n = n + 1 end end
      return n
    end
    -- Seconds until something is read by itself, or nil.
    local function wait(limit)
      for second = 1, limit do
        later = later + 1
        if open_reads() ~= "" then return second end
      end
    end

    it("is read once and stays the answer of its query", function()
      assert.equal(0, #jobs, "Nothing is read before the first frame")
      answer("/a")
      assert.equal("", open_reads())
      assert.equal(1, count("/a"))
      assert.equal("/a", app:observed("folder:/a").data.loc.path)
    end)

    it("waits a moment after its first failure, and longer after each more", function()
      answer("/a", false)
      assert.equal("", open_reads(), "A failure is no reason to read at once again")
      assert.equal("Cannot read /a", app:observed("folder:/a").error)
      local first = assert(wait(20))
      assert.is_true(first >= 2)
      answer("/a", false)
      assert.is_true(assert(wait(60)) > first)
      assert.equal(1, #notices, "The same reason is told once")
      answer("/a")
      assert.equal("b one", names())
      assert.is_nil(wait(120))
    end)

    it("does not sign in again by itself, whatever comes and goes", function()
      launch{ start = { host = "box", path = "/a" } }
      jobs = {}
      dirs.problem = "me@box: Permission denied (publickey)"
      answer("/a", false)
      assert.is_nil(wait(300))
      app:confirm{ title = "Sure?", accept = "Yes", run = function() end }
      later = later + 30
      app:pop()
      assert.equal("", open_reads())
      panel.visit({ path = "/gone" })
      answer("/gone")
      later = later + 30
      assert.equal("", open_reads(), "Nor after a visit elsewhere that failed")
      assert.truthy(draw():find("Sign-in to box failed", 1, true))
      app:handle("refresh")
      assert.equal("/a", open_reads())
      answer("/a")
      assert.equal(2, count("/a"))
      assert.equal("b one", names())
    end)

    it("gives way to another choice and comes back when that fails", function()
      poll()
      panel.visit({ path = "/gone" })
      assert.equal("/gone", open_reads())
      answer("/gone")
      assert.equal("/a", open_reads())
      answer("/a")
      assert.equal("b one", names())
      launch()
      jobs = {}
      poll()
      panel.visit({ path = "/c" })
      answer("/c")
      assert.equal("three", names())
      later = later + 60
      assert.equal("", open_reads())
      assert.equal(1, #panel.history)
    end)

    it("goes by the path that the listing found, without a second read", function()
      real["/link"] = "/a"
      launch{ start = { path = "/link" } }
      jobs = {}
      dirs["/link"] = dirs["/a"]
      answer("/link")
      assert.equal("/a", panel.loc.path)
      assert.equal("", open_reads())
      assert.equal(1, #jobs)
      assert.is_nil(app:observed("folder:/link"))
      assert.equal("/a", app:observed("folder:/a").data.loc.path)
    end)

    it("selects the file that was asked for, also when the first read failed", function()
      launch{ select = "/a/one" }
      jobs = {}
      answer("/a", false)
      assert(wait(20))
      answer("/a")
      assert.equal("/a/one", app.focus:current().path)
      choose("b")
      app:refresh()
      answer("/a")
      assert.equal("/a/b", app.focus:current().path, "Only once")
      launch{ select = "/a/none" }
      jobs = {}
      answer("/a")
      assert.truthy(notices[#notices]:find("Missing or hidden", 1, true))
      launch{ select = "/a/one" }
      jobs, notices = {}, {}
      panel.visit({ path = "/c" })
      answer("/c")
      dirs["/c"][2] = entry("/c/four")
      app:refresh()
      answer("/c")
      assert.same({}, notices, "Another folder has no such file")
    end)

    -- What a viewer hands to the one that replaces it.
    local function saved(id, index)
      return { history = {}, position = { id = id, index = index, top = 1, follow = true, query = "",
        folds = { ["/a/b"] = false, ["/a/b/in"] = false, ["/a/old"] = false, ["/a/shut"] = true } } }
    end
    local function nested()
      dirs["/a"] = { entry("/a/b", "directory"), entry("/a/shut", "directory"), entry("/a/one") }
      dirs["/a/b"] = { entry("/a/b/in", "directory"), entry("/a/b/two") }
      dirs["/a/b/in"] = { entry("/a/b/in/deep") }
    end

    it("opens the folders in it that were open, with the row that was selected", function()
      nested()
      launch{ restored = saved("/a/b/in/deep", 3) }
      jobs = {}
      assert.equal("/a", open_reads(), "What is still there is known once it has answered")
      answer("/a")
      assert.equal("/a/b", open_reads())
      answer("/a/b")
      assert.equal("/a/b/in", open_reads())
      answer("/a/b/in")
      assert.equal("b in deep two shut one", names())
      assert.equal("/a/b/in/deep", app.focus:current().path)
      assert.equal("", open_reads())
      assert.equal(3, #jobs, "Nothing that is gone or shut is read")
      app:refresh()
      answer("/a")
      answer("/a/b")
      answer("/a/b/in")
      assert.equal("b in deep two shut one", names())
    end)

    it("opens them after a first read that failed as well, and nothing glows", function()
      nested()
      launch{ restored = saved("/a/b/two", 3) }
      jobs = {}
      ui.set_motion(true)
      answer("/a", false)
      assert(wait(20))
      answer("/a")
      answer("/a/b")
      answer("/a/b/in")
      assert.equal("b in deep two shut one", names())
      assert.equal("/a/b/two", app.focus:current().path)
      assert.same({}, panel.list:changed_rows())
    end)

    it("does not sign in again after a visit to itself that could not", function()
      launch{ start = { host = "box", path = "/a" } }
      jobs = {}
      dirs.problem = "me@box: Permission denied (publickey)"
      panel.visit({ host = "box", path = "/a" })
      answer("/a", false)
      assert.is_nil(wait(300))
      assert.truthy(draw():find("Sign-in to box failed", 1, true))
      app:handle("refresh")
      answer("/a")
      assert.equal("b one", names())
    end)

    it("leaves the cursor where a key put it meanwhile", function()
      nested()
      launch{ restored = saved("/a/b/in/deep", 3) }
      jobs = {}
      answer("/a")
      choose("one")
      answer("/a/b")
      answer("/a/b/in")
      assert.equal("/a/one", app.focus:current().path)
    end)

    it("folds a restored folder that can't be read, and tells why", function()
      nested()
      launch{ restored = saved("/a/b/two", 3) }
      jobs = {}
      answer("/a")
      answer("/a/b", false)
      assert.equal("b shut one", names())
      assert.equal("Cannot read /a/b", notices[#notices])
      assert.equal("", open_reads())
    end)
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
    -- Each folder shows its own answer.
    answer("/a")
    assert.equal("b two one zed", names())
    answer("/a/b")
    assert.equal("b three two one zed", names())
    assert.same({ "/a", "/a/b" }, watch.paths)
  end)

  it("asks the cache for nothing but the folders on screen, however often a change is reported", function()
    local function kept()
      local n = 0
      for _ in pairs(ui.queries(app.host).entries) do n = n + 1 end
      return n
    end
    answer("/a")
    choose("b")
    app:handle("right")
    answer("/a/b")
    local entries, reads = kept(), #jobs
    for _ = 1, 5 do
      changed = { ["/a"] = true }
      app.auto_refresh.run(app)
      poll()
    end
    assert.equal(reads + 2, #jobs) -- one for each folder, and no second one meanwhile
    answer("/a")
    answer("/a/b")
    assert.equal(entries, kept())
    for _ = 1, 5 do app.auto_refresh.run(app) poll() end
    assert.equal("", open_reads())
  end)

  it("reads a change that is reported right after a visit broke off", function()
    answer("/a")
    panel.visit(function(exec)
      exec({ "list", "/c" })
      error("broke off", 0)
    end)
    assert.is_false(pcall(answer, "/c"))
    dirs["/a"] = { entry("/a/new") }
    changed = { "/a" }
    app.auto_refresh.run(app)
    answer("/a")
    assert.equal("new", names())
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

  it("keeps the paths and the host of an open question", function()
    local asked, removed
    answer("/a")
    transfer.confirm = function(owner, opts, execute)
      asked = opts.jobs[1].from
      owner:push(ui.app{ body = ui.label{ text = "Delete?" }, on_key = function(_, key)
        if key ~= "open" then return false end
        owner:pop()
        execute{ exec = rex.exec, step = function() end, log = function() end }
        return true
      end })
    end
    ops.remove = function(loc) removed = loc return true end
    choose("one")
    panel.visit({ host = "box", path = "/c" })
    app:handle("remove")
    -- The other folder answers below the open question.
    for _, job in ipairs(jobs) do if job.path == "/c" then job.done, job.rows = true, dirs["/c"] end end
    draw()
    poll()
    assert.equal("/a", panel.loc.path)
    assert.is_nil(panel.loc.host)
    blocking = true
    app:handle("open")
    blocking = false
    assert.same({ path = "/a/one" }, asked)
    assert.same({ path = "/a/one" }, removed)
    poll()
    assert.equal("box", panel.loc.host)
  end)

  it("means the rows on screen while another folder is on its way", function()
    answer("/a")
    choose("one")
    panel.visit({ host = "box", path = "/c" })
    app:handle("mkdir")
    assert.truthy(draw():find("In%s+/a%s"))
  end)

  it("stays in the folder that opened while a write read its own again", function()
    local execute
    answer("/a")
    transfer.confirm = function(_, _, run) execute = run end
    ops.remove = function() return true end
    choose("one")
    panel.visit({ path = "/c" })
    app:handle("remove")
    app:effect("write", function(exec)
      execute{ exec = exec, step = function() end, log = function() end }
    end)
    assert.equal("/c /a", open_reads())
    answer("/c")
    answer("/a")
    assert.equal("/c", panel.loc.path)
    assert.equal("three", names())
    app:refresh()
    poll()
    assert.equal("/c", open_reads())
  end)

  for name, old_rows in pairs({ old = { entry("/a/older") }, failed = false }) do
  it("ignores the " .. name .. " listing of a write after a later visit of the same folder", function()
    local execute
    answer("/a")
    transfer.confirm = function(_, _, run) execute = run end
    ops.remove = function() return true end
    choose("one")
    app:handle("remove")
    app:effect("write", function(exec)
      execute{ exec = exec, step = function() end, log = function() end }
    end)
    local late = jobs[#jobs]
    assert.equal("/a", late.path)
    panel.visit({ path = "/c" })
    answer("/c")
    panel.visit({ path = "/a" })
    jobs[#jobs].done, jobs[#jobs].rows = true, { entry("/a/newest") }
    poll()
    assert.equal("newest", names())
    late.done, late.rows = true, old_rows
    poll()
    assert.equal("newest", names())
    assert.is_nil(panel.failed)
    -- One more read settles which of the two was right.
    assert.equal("/a", open_reads())
    answer("/a", { entry("/a/settled") })
    assert.equal("settled", names())
    assert.equal("", open_reads())
  end)
  end

  it("reads the new folder again when asked while a write still lists the old one", function()
    local execute
    answer("/a")
    transfer.confirm = function(_, _, run) execute = run end
    ops.remove = function() return true end
    choose("one")
    app:handle("remove")
    app:effect("write", function(exec)
      execute{ exec = exec, step = function() end, log = function() end }
    end)
    panel.visit({ path = "/c" })
    answer("/c")
    app:refresh()
    poll()
    -- It does not wait for the listing of the other folder.
    assert.equal("/a /c", open_reads())
    answer("/c", { entry("/c/four") })
    assert.equal("four", names())
    answer("/a")
    assert.equal("four", names())
    assert.equal("", open_reads())
  end)

  local function expand(name, rows)
    choose(name)
    app:handle("right")
    answer(panel.list:current().path, rows)
  end
  local function has(text) assert(draw():find(text, 1, true), "Missing " .. text .. "\n" .. draw()) end
  -- Remove /a/one and stop where its folder is listed again.
  local function write()
    local execute
    transfer.confirm = function(_, _, run) execute = run end
    ops.remove = function() return true end
    choose("one")
    app:handle("remove")
    app:effect("write", function(exec)
      execute{ exec = exec, step = function() end, log = function() end }
    end)
  end

  it("keeps the rows of an open folder that can't be read again, and changes nothing in it", function()
    answer("/a")
    expand("b")
    app:refresh()
    answer("/a")
    answer("/a/b", false)
    assert.equal("b two one", names())
    has("Not up to date")
    assert.is_nil(panel.failed)
    local asked
    transfer.confirm = function(_, opts) asked = opts.jobs[1].from.path end
    choose("two")
    has("b/ not up to date · Cannot read /a/b")
    for _, key in ipairs({ "remove", "mkdir", "touch" }) do app:handle(key) end
    assert.is_nil(asked)
    assert.equal(0, #app.pages)
    assert.truthy(notices[#notices]:find("b/ could not be read again", 1, true))
    -- One old row among the marks refuses all of them.
    app:handle("mark")
    choose("one")
    app:handle("mark")
    app:handle("remove")
    assert.is_nil(asked)
    app:handle("quit")
    -- The folder's own row was just read with the folder above.
    choose("b")
    app:handle("remove")
    assert.equal("/a/b", asked)
    app:refresh()
    answer("/a")
    answer("/a/b")
    assert.is_nil(next(panel.old))
    choose("two")
    app:handle("remove")
    assert.equal("/a/b/two", asked)
  end)

  describe("a folder that failed", function()
    -- Seconds until it is read again by itself, or nil.
    local function wait(path, limit)
      local from = later
      while later - from < limit do
        later = later + 1
        if open_reads() == path then return later - from end
      end
    end

    it("is read again by itself, and the same rows clear its state", function()
      answer("/a")
      expand("b")
      app:refresh()
      answer("/a")
      answer("/a/b", false)
      has("Not up to date")
      local first = assert(wait("/a/b", 20), "It was never read again")
      answer("/a/b", false)
      assert.is_true(assert(wait("/a/b", 60)) > first)
      answer("/a/b")
      assert.is_nil(next(panel.old))
      assert.equal("b two one", names())
      assert.is_nil(wait("/a/b", 120), "A good folder is not polled")
    end)

    it("shows its first rows once it can be read", function()
      answer("/a", false)
      assert.truthy(panel.failed)
      assert.truthy(wait("/a", 20))
      answer("/a")
      assert.is_nil(panel.failed)
      assert.equal("b one", names())
    end)

    it("is left alone after another folder was opened", function()
      answer("/a")
      expand("b")
      app:refresh()
      answer("/a")
      answer("/a/b", false)
      panel.visit({ path = "/c" })
      answer("/c")
      later = later + 60
      assert.equal("", open_reads())
    end)

    it("does not sign in again unasked", function()
      panel.visit({ host = "box", path = "/c" })
      answer("/c")
      dirs.problem = "me@box: Permission denied (publickey)"
      app:refresh()
      answer("/c", false)
      assert.truthy(panel.failed)
      assert.is_nil(wait("/c", 300))
      app:refresh()
      assert.equal("/c", open_reads())
    end)

    -- Open a dialog, close it, and tell what is read then.
    local function dialog()
      app:confirm{ title = "Sure?", accept = "Yes", run = function() end }
      later = later + 30
      assert.equal("", open_reads())
      app:pop()
      return open_reads()
    end

    it("does not sign in again when a dialog closes", function()
      dirs.problem = "me@box: Permission denied (publickey)"
      panel.visit({ host = "box", path = "/a" })
      answer("/a")
      expand("b")
      app:refresh()
      answer("/a", false)
      answer("/a/b", false)
      assert.equal("", dialog())
      dirs.problem = "Connection refused"
      app:refresh()
      answer("/a", false)
      answer("/a/b", false)
      assert.truthy(dialog():find("/a", 1, true))
    end)

    it("signs in once for one Ctrl+R", function()
      launch{ start = { host = "box", path = "/a" } }
      jobs = {}
      dirs.problem = "Connection refused"
      answer("/a", false)
      if open_reads() == "" then assert(wait("/a", 20)) end
      dirs.problem = "me@box: Permission denied (publickey)"
      answer("/a", false)
      assert.is_nil(wait("/a", 60))
      app:handle("refresh")
      assert.equal("/a", open_reads())
    end)
  end)

  it("takes a folder for old when the one above it is", function()
    dirs["/a/b"] = { entry("/a/b/deep", "directory") }
    dirs["/a/b/deep"] = { entry("/a/b/deep/x") }
    answer("/a")
    expand("b")
    expand("deep")
    app:refresh()
    answer("/a")
    answer("/a/b", false)
    answer("/a/b/deep")
    local asked
    transfer.confirm = function(_, opts) asked = opts.jobs[1].from.path end
    choose("x")
    app:handle("remove")
    assert.is_nil(asked)
  end)

  it("reads a folder anew on each visit, on each host", function()
    answer("/a")
    panel.visit({ path = "/c" })
    answer("/c")
    panel.visit({ path = "/a" })
    assert.equal("/a", open_reads())
    assert.equal("three", names())
    answer("/a", { entry("/a/newer") })
    assert.equal("newer", names())
    panel.visit({ host = "box", path = "/a" })
    assert.equal("/a", open_reads())
    answer("/a", { entry("/a/theirs") })
    assert.equal("theirs", names())
    assert.equal("box", panel.loc.host)
  end)

  it("waits for a new listing of a folder that is open in the tree", function()
    answer("/a")
    expand("b")
    panel.visit({ path = "/a/b" })
    assert.equal("/a/b", open_reads())
    assert.equal("/a", panel.loc.path)
    answer("/a/b", { entry("/a/b/new") })
    assert.equal("/a/b", panel.loc.path)
    assert.equal("new", names())
    assert.equal("", open_reads())
  end)

  it("reads once more when the visited folder answered in the tree meanwhile", function()
    answer("/a")
    choose("b")
    app:handle("right")
    poll()
    local expansion = jobs[#jobs]
    panel.visit({ path = "/a/b" })
    local visit = jobs[#jobs]
    assert.are_not.equal(expansion, visit)
    expansion.done, expansion.rows = true, { entry("/a/b/newest") }
    poll()
    visit.done, visit.rows = true, { entry("/a/b/older") }
    poll()
    assert.equal("/a/b", panel.loc.path)
    answer("/a/b", { entry("/a/b/settled") })
    assert.equal("settled", names())
    assert.equal("", open_reads())
  end)

  it("reads for itself again after a visit that failed", function()
    answer("/a")
    panel.visit({ path = "/gone" })
    app:refresh()
    assert.equal("/gone", open_reads())
    answer("/gone")
    answer("/a", { entry("/a/newer") })
    assert.equal("newer", names())
  end)

  it("reads for itself again after a write, whatever became of its listing", function()
    for _, rows in ipairs({ { entry("/a/one"), entry("/a/listed") }, false }) do
      if panel.counts then app:refresh() end
      answer("/a", { entry("/a/one") })
      write()
      app:refresh() -- held back while the write lists the same folder
      assert.equal("/a", open_reads())
      answer("/a", rows)
      if rows then assert.equal("listed one", names()) else assert.truthy(panel.failed) end
      answer("/a", { entry("/a/one"), entry("/a/fresh") })
      assert.equal("fresh one", names())
      assert.is_nil(panel.failed)
      assert.equal("", open_reads())
    end
  end)

  for name, list_again in pairs({
    write = function() write() end,
    visit = function() panel.visit({ path = "/a" }) end,
  }) do
    it("finds an open folder again that a " .. name .. " could not list", function()
      answer("/a")
      expand("b")
      list_again()
      answer("/a")
      answer("/a/b", false)
      assert.equal("b two one", names())
      assert.truthy(panel.old["/a/b"])
      answer("/a/b") -- the same rows as before
      assert.is_nil(next(panel.old))
      local asked
      transfer.confirm = function(_, opts) asked = opts.jobs[1].from.path end
      choose("two")
      app:handle("remove")
      assert.equal("/a/b/two", asked)
    end)
  end

  it("finds its own folder again after a visit there that failed", function()
    answer("/a")
    panel.visit({ path = "/a" })
    answer("/a", false)
    assert.truthy(panel.failed)
    answer("/a") -- the same rows as before
    assert.is_nil(panel.failed)
    assert.equal("", open_reads())
  end)

  it("is not held back by a write that broke off", function()
    answer("/a")
    write()
    local job = jobs[#jobs]
    job.done, job.rows = true, 5 -- the listing raises an error
    assert.is_false(pcall(poll))
    app:on_tick()
    app:refresh()
    answer("/a", { entry("/a/newer") })
    assert.equal("newer", names())
  end)

  it("catches up when another page has been in front", function()
    answer("/a")
    app:push(ui.app{ body = ui.label{ text = "Other" } })
    later = 60
    assert.equal("", open_reads())
    app:pop()
    assert.equal("/a", open_reads())
    answer("/a", { entry("/a/newer") })
    assert.equal("newer", names())
  end)

  it("leaves the shared answer as it was read", function()
    answer("/a")
    expand("b")
    local answered = ui.queries(app.host):get({ "files", "folder", "", "/a" })
    assert.equal(2, #answered.items)
    for _, item in ipairs(answered.items) do
      assert.same({ nil, nil, nil }, { item.id, item.children, item.collapsed })
    end
  end)

  it("goes up twice when asked twice before the answer", function()
    dirs["/"] = { entry("/a", "directory") }
    answer("/a")
    panel.visit({ path = "/a/b" })
    answer("/a/b")
    app:handle("parent")
    app:handle("parent")
    assert.equal("/", open_reads())
    answer("/")
    assert.equal("/", panel.loc.path)
    assert.equal("a", panel.list:current().name)
  end)

  it("stops every read when it closes", function()
    answer("/a")
    choose("b")
    app:handle("right")
    app:refresh()
    poll()
    assert.equal("/a/b /a", open_reads())
    app:shutdown()
    assert.equal("", open_reads())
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
