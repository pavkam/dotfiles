-- Matches of a path field: read behind the page, shared, and replaced in place.
-- Run with: busted (from .config/rex)
local ui = dofile("lib/ui.lua")
local json = require("tests.support.json")

describe("path completion", function()
  local saved, host, jobs, clock, drawing
  before_each(function()
    saved, clock, jobs, drawing = _G.rex, math.ceil(os.clock()), {}, false
    host = { block_id = "viewer", session_id = "s", json = json, exec = {}, call = function() return {} end }
    function host.exec.start(argv, options)
      assert(not drawing, "A command started while drawing")
      local job = { argv = argv, options = options }
      function job:running() return not self.result end
      function job:kill() self.killed, self.result = true, { ok = false, stdout = "", stderr = "" } end
      function job:wait() return self.result end
      jobs[#jobs + 1] = job
      return job
    end
    _G.rex = host
  end)
  after_each(function() _G.rex = saved end)

  local function open(opts)
    local app = ui.app{ body = ui.label{ text = "Rows" }, host = host }
    local taken = {}
    app:prompt{ title = "Open", label = "Directory", complete = ui.path_completion(opts),
      accepted = function(value) taken[#taken + 1] = value end }
    return app, app.pages[1].focus, taken
  end
  local function draw(app)
    drawing = true
    local ok, rows = pcall(app.frame, app, 70, 16)
    drawing = false
    assert(ok, rows)
    return (table.concat(rows, "\n"):gsub("\27%[[%d;]*m", ""))
  end
  -- One turn of the loop, after some seconds.
  local function pass(app, seconds)
    clock = clock + (seconds or 1)
    app:poll_work(clock)
    return draw(app)
  end
  -- Type, wait until the field asks, and let the page start what it asked for.
  local function enter(app, text)
    for char in text:gmatch(".") do app:handle("insert", char) end
    draw(app)
    app.pages[1]:animate({}, os.clock() + 1)
    draw(app)
    return pass(app, 0.01)
  end
  local function answer(app, names)
    jobs[#jobs].result = names and { ok = true, stdout = json.encode(names), stderr = "" }
      or { ok = false, stdout = "", stderr = "gone" }
    return pass(app, 0.01)
  end
  local function has(screen, text) assert(screen:find(text, 1, true), "Missing " .. text .. "\n" .. screen) end
  local function hasnt(screen, text) assert(not screen:find(text, 1, true), "Unexpected " .. text .. "\n" .. screen) end
  -- Known names from an earlier dialog, too old to be used without a new look.
  local function know(names)
    local app = open()
    enter(app, "ssh://")
    answer(app, names)
    app:pop()
    pass(app, 90)
    return app
  end

  it("reads host names behind the page and says so meanwhile", function()
    local app, input = open()
    has(enter(app, "ssh://"), "Looking…")
    assert.equal(1, #jobs)
    assert.equal("hosts", jobs[1].argv[3])
    has(answer(app, { "web", "wiki" }), "› web")
    app:handle("down")
    app:handle("tab")
    assert.equal("ssh://wiki/", input.value)
  end)

  it("shares the names between fields, and reads them again after a minute", function()
    know({ "web" })
    local app = open()
    has(enter(app, "ssh://"), "› web")
    assert.equal(2, #jobs) -- older than a minute
    answer(app, { "web" })
    app:pop()
    pass(app, 50)
    app = open()
    has(enter(app, "ssh://w"), "› web")
    assert.equal(2, #jobs)
  end)

  it("updates an open list in place, with the highlight on its row", function()
    know({ "db", "web" })
    local app, input = open()
    enter(app, "ssh://")
    app:handle("down")
    has(draw(app), "› web")
    local screen = answer(app, { "alpha", "db", "web" })
    has(screen, "alpha")
    has(screen, "› web")
    assert.equal("ssh://", input.value)
    app:handle("tab")
    assert.equal("ssh://web/", input.value)
  end)

  it("never takes an old name that was not on screen", function()
    know({ "web" })
    local app, input = open()
    for char in ("ssh://"):gmatch(".") do app:handle("insert", char) end
    app:handle("tab") -- before anything is offered
    assert.equal("ssh://", input.value)
    has(pass(app, 0.01), "› web")
    has(answer(app, { "alpha", "web" }), "alpha")
    assert.equal("ssh://", input.value)
    app:handle("tab")
    assert.equal("ssh://web/", input.value)
  end)

  it("keeps the names when a new read fails, and tries again", function()
    know({ "web" })
    local app = open()
    hasnt(enter(app, "ssh://"), "Not up to date")
    answer(app, false)
    hasnt(pass(app, 0.5), "Not up to date") -- one more attempt first
    pass(app, 1)
    assert.equal(3, #jobs)
    local screen = answer(app, false)
    has(screen, "› web")
    has(screen, "Not up to date")
    pass(app, 3600) -- far longer than an answer is kept without a reader
    has(enter(app, "w"), "› web")
    assert.equal(4, #jobs)
    screen = answer(app, { "web", "wiki" })
    has(screen, "wiki")
    hasnt(screen, "Not up to date")
  end)

  it("offers the hosts of the pane while the names are read", function()
    local app, input = open{ hosts = { "box" } }
    for char in ("ssh://"):gmatch(".") do app:handle("insert", char) end
    app.pages[1]:animate({}, os.clock() + 1)
    has(draw(app), "› box") -- the first frame, before any command
    assert.equal(0, #jobs)
    pass(app, 0.01)
    local screen = answer(app, { "alpha" })
    has(screen, "alpha")
    has(screen, "› box")
    app:handle("tab")
    assert.equal("ssh://box/", input.value)
  end)

  it("takes no known host that was not on screen", function()
    local app, input = open{ hosts = { "box" } }
    for char in ("ssh://"):gmatch(".") do app:handle("insert", char) end
    app:handle("tab")
    has(draw(app), "› box")
    assert.equal("ssh://", input.value)
    pass(app, 0.01)
    has(answer(app, { "alpha" }), "alpha")
    assert.equal("ssh://", input.value)
  end)

  it("offers the hosts of the pane when the names can't be read", function()
    local app, input = open{ hosts = { "box" } }
    has(enter(app, "ssh://"), "› box")
    has(answer(app, false), "› box")
    pass(app, 1)
    has(answer(app, false), "› box")
    app:handle("tab")
    assert.equal("ssh://box/", input.value)
  end)

  it("looks again on Tab after a failure, and keeps the text", function()
    local app, input = open()
    enter(app, "ssh://w")
    answer(app, false)
    pass(app, 1)
    has(answer(app, false), "Unavailable · Tab retry")
    local before = #jobs
    app:handle("tab")
    has(pass(app, 0.01), "Looking…")
    assert.equal(before + 1, #jobs)
    assert.equal(input, app.pages[1].focus)
    has(answer(app, { "web", "wiki" }), "› web")
    assert.equal("ssh://w", input.value) -- nobody has seen the rows yet
    app:handle("tab")
    assert.equal("ssh://web/", input.value)
  end)

  it("looks again on Ctrl+R too, also when old names are shown", function()
    know({ "web" })
    local app = open()
    enter(app, "ssh://")
    answer(app, false)
    pass(app, 1)
    has(answer(app, false), "Not up to date")
    local before = #jobs
    app:handle("refresh")
    pass(app, 0.01)
    assert.equal(before + 1, #jobs)
    has(answer(app, { "web", "wiki" }), "wiki")
    hasnt(draw(app), "Not up to date")
  end)

  it("moves on with Tab when there are no matches or the address is wrong", function()
    for _, text in ipairs({ "ssh://q", "ssh:///x" }) do
      local app, input = open()
      enter(app, text)
      if #jobs > 0 and not jobs[#jobs].result then answer(app, { "web" }) end
      local before = #jobs
      app:handle("tab")
      pass(app, 0.01)
      assert.equal(before, #jobs)
      assert.not_equal(input, app.pages[1].focus)
      app:pop()
    end
  end)

  it("drops the read when the text changes or the dialog closes", function()
    local app, input = open{ base = { path = "/src" } }
    enter(app, "a")
    assert.same({ "paths", "/src", "a" }, { jobs[1].argv[3], jobs[1].argv[4], jobs[1].argv[5] })
    enter(app, "b")
    assert.is_true(jobs[1].killed)
    has(answer(app, { { value = "abc/" } }), "› abc/")
    enter(app, "c")
    app:handle("tab") -- its answer is still on the way
    app:handle("insert", "x")
    assert.is_true(jobs[3].killed)
    pass(app)
    assert.equal("abcx", input.value)
    enter(app, "y")
    app:pop()
    assert.is_true(jobs[#jobs].killed)
    pass(app)
  end)

  it("offers no path from an earlier look", function()
    local app = open{ base = { path = "/src" } }
    enter(app, "a")
    answer(app, { { value = "abc/" } })
    enter(app, "b")
    answer(app, {})
    app:handle("backspace")
    hasnt(enter(app, ""), "abc/")
    assert.equal(3, #jobs)
  end)

  it("builds the ssh command in the read", function()
    local places = {}
    local app = open{ base = { host = "me@box", path = "/src" }, where = function(loc)
      assert(not drawing)
      places[#places + 1] = loc.host
      return { kind = "ssh", ssh = { dest = loc.host } }
    end }
    for char in ("a"):gmatch(".") do app:handle("insert", char) end
    app.pages[1]:animate({}, os.clock() + 1)
    draw(app)
    assert.same({}, places)
    pass(app)
    assert.same({ "me@box" }, places)
    assert.equal("ssh", jobs[1].argv[1])
    assert.truthy(jobs[1].options.stdin:find("def paths", 1, true))
    has(answer(app, { { value = "abc/" } }), "› abc/")
  end)

  it("says what is wrong with an address", function()
    local app = open()
    has(enter(app, "ssh:///x"), "Check host")
    assert.equal(0, #jobs)
  end)
end)
