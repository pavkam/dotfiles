-- Settings of a viewer: they hold at once, are written in the background and
-- say so when that fails. Also the ssh host names that a path field offers.
-- Run with: busted (from .config/rex)
local ui = dofile("lib/ui.lua")
local json = require("tests.support.json")

describe("viewer settings", function()
  local root, saved, host, jobs, clock
  before_each(function()
    root = os.tmpname()
    os.remove(root)
    saved, clock, jobs = _G.rex, math.ceil(os.clock()), {}
    host = { block_id = "viewer", session_id = "s", json = json, exec = {}, call = function() return {} end }
    -- Runs a command for real, and answers when the test says so.
    function host.exec.start(argv)
      local job = { argv = argv }
      function job:running() return not self.result end
      function job:kill() self.result = { ok = false, code = -1, stdout = "", stderr = "" } end
      function job:wait() return self.result end
      jobs[#jobs + 1] = job
      return job
    end
    _G.rex = host
  end)
  after_each(function()
    _G.rex = saved
    os.execute("rm -rf '" .. root .. "'")
  end)

  local function page() return ui.app{ body = ui.label{ text = "Rows" }, host = host } end
  local function pass(app)
    clock = clock + 1
    app:poll_work(clock)
    return (table.concat((app:frame(70, 8)), "\n"):gsub("\27%[[%d;]*m", ""))
  end
  local function mkdir(ok)
    local job = jobs[#jobs]
    assert.equal("mkdir", job.argv[1])
    if ok ~= false then os.execute("mkdir -p '" .. job.argv[#job.argv] .. "'") end
    job.result = { ok = ok ~= false, code = ok ~= false and 0 or 1, stdout = "",
      stderr = ok == false and "mkdir: cannot create directory '/x': Permission denied\n" or "" }
  end
  local function stored(key)
    local file = io.open(root .. "/files/" .. key)
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    return text
  end

  it("holds at once and is written behind the page", function()
    local app, prefs = page(), ui.preferences("files", root)
    local box = prefs:bind(ui.checkbox{ label = "Hidden", action = "hidden" })
    assert.is_false(box.checked)
    box:handle("open")
    assert.is_true(prefs:get("hidden"))
    assert.equal(0, #jobs)
    pass(app)
    assert.equal(1, #jobs)
    assert.is_true(app:working(clock))
    box:handle("open")
    box:handle("open")
    box:handle("open")
    mkdir()
    for _ = 1, 5 do pass(app) end
    assert.equal("0", stored("hidden")) -- the last choice, whatever took longest
    assert.equal(1, #jobs)
    assert.is_false(ui.preferences("files", root):get("hidden", true))
  end)

  it("says when it can't be saved, and keeps the choice", function()
    local app, prefs = page(), ui.preferences("files", root)
    prefs:set("hidden", true)
    pass(app)
    mkdir(false)
    assert.truthy(pass(app):find("Setting not saved: Permission denied", 1, true))
    assert.is_true(prefs:get("hidden"))
    prefs:set("hidden", false) -- a later one works again
    pass(app)
    mkdir()
    for _ = 1, 3 do pass(app) end
    assert.equal("0", stored("hidden"))
  end)

  it("lets the viewer close after a failure", function()
    local app, prefs = page(), ui.preferences("files", root)
    prefs:set("hidden", true)
    app.closed = true
    assert.is_true(app:holds_close())
    pass(app)
    mkdir(false)
    assert.truthy(pass(app):find("Setting not saved", 1, true))
    assert.is_true(app:holds_close())
    assert.falsy(app.closed)
    app.closed = true
    assert.is_false(app:holds_close())
  end)

  it("uses the default for a setting that can't be read", function()
    os.execute("mkdir -p '" .. root .. "/files/hidden'") -- a folder in its place
    local app, prefs = page(), ui.preferences("files", root)
    assert.is_true(prefs:get("hidden", true))
    prefs:set("hidden", false)
    assert.truthy(pass(app):find("Setting not saved", 1, true))
    assert.is_false(prefs:get("hidden", true))
  end)

  it("writes nothing without a store", function()
    local app, prefs = page(), ui.preferences("files", false)
    prefs:set("hidden", true)
    pass(app)
    assert.is_true(prefs:get("hidden"))
    assert.equal(0, #jobs)
  end)

  describe("ssh host names", function()
    local answers
    local function ask(complete, app, text)
      answers = nil
      complete(app, text, function(items, err) answers = { items = items, err = err } return true end, {})
    end
    local function read_ends(app, result)
      jobs[#jobs].result = result
      clock = clock + 1
      app:poll_named(clock)
    end
    local function offered()
      local values = {}
      for i, item in ipairs(answers.items or {}) do values[i] = item.label end
      return values
    end

    it("are read again after a failure, and kept after an answer", function()
      local app, complete = page(), ui.path_completion{ hosts = { "web" } }
      ask(complete, app, "ssh://")
      read_ends(app, { ok = false, stdout = "", stderr = "gone" })
      assert.same({ "web" }, offered()) -- the names known already
      assert.equal("Unavailable", answers.err)
      ask(complete, app, "ssh://w")
      assert.equal(2, #jobs)
      read_ends(app, { ok = true, stdout = json.encode{ "wiki", "db" }, stderr = "" })
      assert.same({ "web", "wiki" }, offered())
      assert.is_nil(answers.err)
      ask(complete, app, "ssh://d")
      assert.same({ "db" }, offered())
      ask(ui.path_completion(), app, "ssh://wi") -- another field shares the answer
      assert.same({ "wiki" }, offered())
      assert.equal(2, #jobs)
    end)

    it("are read again after a minute, and a failure takes none away", function()
      local app, complete = page(), ui.path_completion()
      local function wait(seconds) -- the cache tells the time of the last pass
        clock = clock + seconds
        app:poll_work(clock)
      end
      wait(1)
      ask(complete, app, "ssh://")
      read_ends(app, { ok = true, stdout = json.encode{ "web" }, stderr = "" })
      wait(55)
      ask(complete, app, "ssh://w")
      assert.equal(1, #jobs)
      wait(10)
      ask(complete, app, "ssh://w")
      assert.same({ "web" }, offered()) -- at once, while it reads
      assert.equal(2, #jobs)
      read_ends(app, { ok = false, stdout = "", stderr = "gone" })
      wait(3600) -- far longer than an answer is kept without a reader
      ask(complete, app, "ssh://w")
      assert.same({ "web" }, offered())
      assert.is_nil(answers.err)
      assert.equal(3, #jobs)
      read_ends(app, { ok = true, stdout = json.encode{ "web", "wiki" }, stderr = "" })
      ask(complete, app, "ssh://w")
      assert.same({ "web", "wiki" }, offered())
      assert.equal(3, #jobs)
    end)

  end)
end)
