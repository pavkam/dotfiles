-- Folders that are read in the background: the tree, the chooser and its errors.
-- Run with: busted (from .config/rex)
local ui = dofile("lib/ui.lua")
local json = require("tests.support.json")

describe("folder reads", function()
  local clock, jobs, host, folders, home
  before_each(function()
    clock, jobs = math.ceil(os.clock()), {}
    host = { block_id = "viewer", session_id = "s", json = json, exec = {}, call = function() return {} end }
    home = os.getenv("HOME")
    folders = {
      ["/a"] = { "one", "two" }, ["/a/one"] = { "deep" }, ["/a/one/deep"] = {}, ["/a/two"] = {},
      ["/"] = { "a", "b" }, ["/b"] = {},
    }
    function host.exec.start(argv)
      local job = { argv = argv }
      function job:running() return not self.result end
      function job:kill() self.result, self.killed = { ok = false, code = -1, stdout = "", stderr = "" }, true end
      function job:wait() return self.result end
      jobs[#jobs + 1] = job
      return job
    end
    -- Nothing here may wait for Rex while a frame is drawn or a key is handled.
    host.block = { call = function() error("A blocking call") end }
  end)

  local function path_of(job) return json.decode(job.argv[#job.argv]).path end
  local function open_jobs()
    local open = {}
    for _, job in ipairs(jobs) do if job:running() then open[#open + 1] = job end end
    return open
  end
  local function pass(app, w, h)
    for _ = 1, 3 do
      clock = clock + 0.1
      app:poll_work(clock)
      app:frame(w or 60, h or 14)
    end
    return (table.concat((app:frame(w or 60, h or 14)), "\n"):gsub("\27%[[%d;]*m", ""))
  end
  local function answer(job, status)
    local path = path_of(job)
    path = path == "" and "/a" or path
    local entries = {}
    for i, name in ipairs(folders[path] or {}) do entries[i] = { name = name } end
    status = status or folders[path] and "ok" or "missing"
    job.result = { ok = true, code = 0, stderr = "",
      stdout = json.encode{ status = status, path = path, home = home, entries = entries, truncated = false } }
  end
  local function fail(job, text)
    job.result = { ok = false, code = 255, stdout = "", stderr = text or "ssh: connection lost" }
  end
  local function settle(app)
    for _ = 1, 6 do
      for _, job in ipairs(open_jobs()) do answer(job) end
      pass(app)
    end
    return pass(app)
  end
  local function has(text, words) assert(text:find(words, 1, true), "Missing " .. words .. " in\n" .. text) end
  local function lacks(text, words) assert(not text:find(words, 1, true), words .. " in\n" .. text) end
  local function tree(opts)
    opts = opts or {}
    opts.host, opts.icons = host, false
    opts.path = opts.path or not opts.source_block and "/a" or nil
    local files = assert(ui.file_view(opts))
    return ui.app{ body = files, focus = files, search = files, host = host,
      message = function() return files.message end }, files
  end

  it("draws the tree before its first answer", function()
    local app, files = tree()
    local text = pass(app)
    has(text, "/a")
    has(text, "Loading…")
    assert.equal("0/0", files:counter())
    for _, key in ipairs({ "down", "right", "open", "backspace", "left" }) do app:handle(key) end
    assert.equal(1, #jobs)
    answer(jobs[1])
    app:poll_work(clock + 1)
    app.needs_frame = nil
    app:frame(60, 14)
    assert.is_true(app.needs_frame) -- the counter and the hints are drawn before the rows
    text = settle(app)
    has(text, "one")
    lacks(text, "Loading…")
    assert.equal("/a", files:directory())
  end)

  it("says why a first read failed, and tries again", function()
    local app = tree{ path = "/gone" }
    pass(app)
    answer(jobs[1])
    local text = pass(app)
    has(text, "No such folder")
    lacks(text, "Loading…")
    folders["/gone"] = { "back" }
    app:handle("refresh")
    has(settle(app), "back")
  end)

  it("opens a folder at once and shows its rows when they come", function()
    local app, files = tree()
    settle(app)
    assert.equal("one", files:current().name)
    app:handle("right")
    local text = pass(app)
    has(text, "one/ · Loading…")
    app:handle("down") -- the choice of the user stays
    assert.equal("two", files:current().name)
    answer(open_jobs()[1])
    text = pass(app)
    has(text, "deep")
    lacks(text, "Loading…")
    assert.equal("two", files:current().name)
  end)

  it("says on its row that an open folder can't be read, and keeps the old rows", function()
    local app = tree()
    settle(app)
    app:handle("right")
    pass(app)
    answer(open_jobs()[1], "denied")
    has(pass(app), "one/ · No permission")
    app:handle("refresh")
    has(settle(app), "deep")
    app:handle("refresh")
    pass(app)
    for _, job in ipairs(open_jobs()) do
      if path_of(job) == "/a/one" then fail(job) else answer(job) end
    end
    local text = pass(app)
    has(text, "ssh: connection lost")
    has(text, "deep")
  end)

  it("keeps the folder on screen until another one is read, and when that fails", function()
    local app, files = tree{ path = "/a/one" }
    has(settle(app), "deep")
    app:handle("backspace")
    has(pass(app), "deep")
    fail(open_jobs()[1])
    local text = pass(app)
    has(text, "deep")
    has(text, "Cannot read directory: ssh: connection lost")
    assert.equal("/a/one", files:directory())
    clock = clock + 60
    app:handle("backspace")
    text = settle(app)
    has(text, "two")
    assert.equal("/a", files:directory())
    assert.equal("one", files:current().name)
  end)

  it("goes up two folders with two keys, also before the first answer", function()
    local app, files = tree{ path = "/a/one" }
    settle(app)
    app:handle("backspace")
    app:handle("backspace")
    settle(app)
    assert.equal("/", files:directory())
    assert.equal("a", files:current().name)
    app:handle("backspace")
    settle(app)
    assert.equal("/", files:directory())
  end)

  it("goes to where the pane is now, not to where it was", function()
    local place, app = "/a", nil
    local function reply()
      for _, job in ipairs(open_jobs()) do
        local path = path_of(job)
        answer(job)
        if path == "" then
          local result = json.decode(job.result.stdout)
          result.path, result.entries = place, {}
          job.result.stdout = json.encode(result)
        end
      end
      return pass(app)
    end
    local first, files = tree{ source_block = "source" }
    app = first
    for _ = 1, 3 do pass(app) reply() end
    assert.equal("/a", files:directory())
    place = "/a/two"
    app:handle("source")
    for _ = 1, 3 do pass(app) reply() end
    assert.equal("/a/two", files:directory())
    place = "/b"
    local other, second = tree{ source_block = "source" }
    app = other
    for _ = 1, 3 do pass(app) reply() end
    assert.equal("/b", second:directory())
  end)

  it("reads again when a key asks right after a failure", function()
    local app, files = tree{ path = "/a/one" }
    settle(app)
    app:handle("backspace")
    pass(app)
    fail(open_jobs()[1])
    pass(app)
    app:handle("backspace")
    lacks(pass(app), "connection lost")
    settle(app)
    assert.equal("/a", files:directory())
    app:handle("last") -- two
    app:handle("right")
    pass(app)
    fail(open_jobs()[1])
    has(pass(app), "connection lost")
    app:handle("open")
    app:handle("open")
    has(pass(app), "two/ · Loading…")
    answer(open_jobs()[1])
    lacks(pass(app), "connection lost")
  end)

  it("keeps what is typed while a folder loads", function()
    local app, files = tree{ path = "/a/one" }
    app:handle("text", "d")
    settle(app)
    assert.equal("d", files:query())
    assert.equal("deep", files:current().name)
    app:handle("clear")
    app:handle("backspace")
    pass(app)
    app:handle("text", "tw")
    pass(app)
    settle(app)
    assert.equal("tw", files:query())
    assert.equal("two", files:current().name)
    assert.equal("1/1", files:counter())
    -- A filter from before goes with its rows, and comes back when they stay.
    files:load("/b")
    pass(app)
    fail(open_jobs()[1])
    pass(app)
    assert.equal("tw", files:query())
    files:load("/b")
    settle(app)
    assert.equal("/b", files:directory())
    assert.is_nil(files:query())
  end)

  it("drops the answer for a folder that was given up", function()
    local app, files = tree{ path = "/a/one" }
    settle(app)
    app:handle("backspace")
    pass(app)
    local late = open_jobs()[1]
    files:load("/b")
    pass(app)
    for _, job in ipairs(open_jobs()) do if job ~= late then answer(job) end end
    pass(app)
    assert.equal("/b", files:directory())
    if late:running() then answer(late) end
    pass(app)
    assert.equal("/b", files:directory())
  end)

  it("keeps the choice, the open folders and the scroll place in a refresh", function()
    local app, files = tree()
    settle(app)
    app:handle("right")
    settle(app)
    app:handle("last")
    local name = files:current().name
    folders["/a"], folders["/a/one"] = { "new", "one", "two" }, { "deep", "extra" }
    app:handle("refresh")
    local text = settle(app)
    has(text, "new")
    has(text, "extra")
    assert.equal(name, files:current().name)
    app:handle("refresh")
    pass(app)
    for _, job in ipairs(open_jobs()) do fail(job) end
    text = pass(app)
    has(text, "new")
    has(text, "ssh: connection lost")
    has(pass(app, 24, 8), "two") -- also without room for the reason
  end)

  it("reads the pane's folder, and its own when that pane is gone", function()
    local app, files = tree{ source_block = "source" }
    pass(app)
    assert.equal("source", jobs[1].argv[5])
    fail(jobs[1], "block target not found")
    pass(app)
    assert.equal("viewer", jobs[2].argv[5])
    answer(jobs[2])
    pass(app)
    assert.equal("/a", files:directory())
    local before = #jobs
    app:handle("refresh")
    pass(app)
    assert.equal("/a", path_of(jobs[before + 1])) -- not wherever the pane is by now
  end)

  it("reads another place through its listing", function()
    local asked = {}
    local function listing(machine)
      return { key = { "files", "folders", machine }, fetch = function(exec, path, only_folders)
        asked[#asked + 1] = machine .. ":" .. path .. ":" .. tostring(only_folders)
        local result = exec({ "list", json.encode{ path = path } })
        if not result.ok then return nil, "No answer from " .. machine end
        return { status = "ok", path = path == "" and "/home" or path, home = "/home",
          entries = { { name = machine .. ".txt", file = true }, { name = "sub" } } }
      end }
    end
    local app, files = tree{ listing = listing("one"), path = "/x" }
    pass(app)
    has(settle(app), "one.txt")
    app:handle("right")
    settle(app)
    assert.same({ "one:/x:false", "one:/x/sub:false" }, asked)
    ui.queries(host):invalidate{ "files", "folders", "one" }
    settle(app)
    assert.equal(4, #asked)
    files:set_listing(listing("two"))
    local text = pass(app)
    has(text, "Loading…")
    lacks(text, "one.txt")
    has(settle(app), "two.txt")
    assert.equal("/home", files:directory())
  end)

  describe("in the chooser", function()
    local function chooser(path, opts)
      local app = ui.app{ body = ui.label{ text = "Behind" }, host = host }
      local picked = {}
      opts = opts or {}
      opts.path, opts.icons, opts.accepted = path, false, function(found) picked[#picked + 1] = found end
      local dialog = assert(ui.pick_folder(app, opts))
      return app, picked, dialog
    end

    it("opens at once, and Esc works before the answer", function()
      local app, picked = chooser("/a/one")
      local text = pass(app, 80, 20)
      has(text, "Choose folder")
      has(text, "Loading…")
      app:handle("open")
      assert.equal(1, #app.pages)
      app:handle("quit")
      assert.equal(0, #app.pages)
      assert.same({}, picked)
      for _, job in ipairs(jobs) do if job:running() then answer(job) end end
      lacks(pass(app, 80, 20), "Choose folder")
    end)

    it("starts on the folder in its parent", function()
      local app, picked = chooser("/a/two")
      pass(app, 80, 20)
      answer(jobs[1])
      lacks(pass(app, 80, 20), "no folders here") -- not the folder itself in between
      settle(app)
      app:handle("open")
      assert.same({ "/a/two" }, picked)
      assert.equal(0, #app.pages)
    end)

    it("starts at home when the folder is gone, and says so when that fails too", function()
      local parent = home:match("^(.*)/[^/]+$")
      parent = parent == "" and "/" or parent
      folders[home], folders[parent] = { "x" }, { home:match("[^/]+$") }
      local app, picked = chooser("/gone")
      settle(app)
      app:handle("open")
      assert.same({ home }, picked)
      folders[home] = nil
      ui.queries(host):invalidate{ "rex", "folders" }
      clock = clock + 60
      local other = { block_id = "other", session_id = "s", json = json, exec = host.exec,
        block = host.block, call = host.call }
      local page = ui.app{ body = ui.label{ text = "Behind" }, host = other }
      ui.pick_folder(page, { path = "/gone", icons = false })
      has(settle(page), "No such folder")
    end)
  end)
end)
