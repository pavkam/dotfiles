-- The Git log, branches and worktrees in Files, with answers that take their time.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."

describe("Files Git lists", function()
  local ui, app, jobs, clock, old_rex, old_ui

  local function ok(text) return { ok = true, code = 0, stdout = text, stderr = "" } end
  local function no(text) return { ok = false, code = 1, stdout = "", stderr = text } end
  local function sha(n) return ("%040x"):format(n) end
  -- Commits from newest to oldest, as git log prints them.
  local function commits(first, last)
    local lines = {}
    for n = first, last, -1 do
      lines[#lines + 1] = table.concat({ "* ", sha(n), sha(n - 1), sha(n):sub(-7), "Ada", "1700000000", "",
        "Commit " .. n }, "\0")
    end
    return ok(table.concat(lines, "\n") .. "\n")
  end
  local function poll()
    for _ = 1, 6 do
      clock = clock + 0.01
      app:poll_work(clock)
    end
  end
  local function draw()
    local rows = app:frame(100, 24)
    for i = 1, 24 do rows[i] = (rows[i] or ""):gsub("\27%[[%d;]*m", "") end
    return table.concat(rows, "\n")
  end
  local function press(key)
    app:handle(key)
    draw()
    poll()
  end
  local function open(name)
    local found = {}
    for _, job in ipairs(jobs) do
      if job.kind == name and not job.done and not job.killed then found[#found + 1] = job end
    end
    return found
  end
  local function answer(name, result)
    local job = assert(open(name)[1], "Nothing asks for " .. name)
    job.done, job.result = true, result
    poll()
    draw()
    return job
  end
  -- How many commits a log read asks for.
  local function size(job)
    for i, arg in ipairs(job.argv) do
      if arg == "-n" then return tonumber(job.argv[i + 1]) end
    end
  end
  local function launch(args, splits)
    local encoded
    args.ui_path, args.icons, args.path, args.source_block = root .. "/lib/ui.lua", false, "/r", "work"
    _G.rex = { block_id = "viewer", session_id = "session", args = args,
      exec = setmetatable({ start = function(argv)
        local name = argv[1] == "git" and argv[12] or "other"
        for i, arg in ipairs(argv) do if arg == "hosted" then name = argv[i + 1] end end
        local job = { argv = argv, kind = name }
        function job:running() return not self.done and not self.killed end
        function job:wait() return self.result end
        function job:kill() self.killed = true end
        jobs[#jobs + 1] = job
        return job
      end }, { __call = function(_, argv) error("This would block the viewer: " .. table.concat(argv, " "), 0) end }),
      block = { call = function() return { status = "ok", path = "/r", entries = {} } end },
      json = { encode = function(value) encoded = value return "{}" end, decode = function(value) return value end },
      -- What the new pane is told to show.
      session = { new_split = function() splits[#splits + 1] = encoded return "child" end } }
    ui = dofile(root .. "/lib/ui.lua")
    _G.ui = ui
    ui.set_motion(false)
    ui.reload_state = nil
    -- Never the settings of whoever runs this.
    local preferences = ui.preferences
    ui.preferences = function(plugin) return preferences(plugin, false) end
    local build = ui.app
    ui.app = function(opts)
      local page = build(opts)
      function page:run() app = self return self end
      return page
    end
    assert(loadfile(root .. "/plugins/files/browser.lua"))()
    draw()
    poll()
  end
  local function open_log()
    launch{ log_ref = "main", log_label = "main" }
  end
  local function open_tabs()
    launch{}
    answer("rev-parse", ok("/r\ntrue\n"))
    answer("symbolic-ref", ok("main\n"))
  end

  before_each(function()
    old_rex, old_ui = rawget(_G, "rex"), rawget(_G, "ui")
    jobs, clock = {}, 1000
  end)
  after_each(function() _G.rex, _G.ui = old_rex, old_ui end)

  it("keeps the selected commit when newer ones arrive", function()
    open_log()
    assert.truthy(draw():find("Loading", 1, true))
    answer("log", commits(50, 1))
    app.focus:select_id(sha(48))
    press("refresh")
    assert.truthy(draw():find("Commit 50", 1, true))
    answer("log", commits(53, 1))
    assert.equal(53, #app.focus.items)
    assert.equal(sha(48), app.focus:current().id)
  end)

  it("reads the whole list again for older commits and keeps the rows until then", function()
    open_log()
    assert.equal(101, size(answer("log", commits(400, 300))))
    app.focus:select_id("more")
    press("open")
    assert.equal(101, #app.focus.items)
    assert.equal(201, size(answer("log", commits(400, 200))))
    assert.equal(201, #app.focus.items)
    assert.equal(sha(300), app.focus:current().id)
    press("refresh")
    assert.equal(201, size(open("log")[1]))
  end)

  it("never lets a shorter refresh answer for a longer list", function()
    open_log()
    answer("log", commits(400, 300))
    press("refresh")
    local short = open("log")[1]
    assert.equal(101, size(short))
    press(app:binding("\12"))
    assert.is_true(short.killed)
    assert.equal(1, #open("log"))
    press(app:binding("\12"))
    assert.equal(201, size(answer("log", commits(400, 200))))
    assert.equal(201, #app.focus.items)
  end)

  it("keeps the rows after a failure, says why, and recovers", function()
    open_log()
    answer("log", commits(50, 1))
    press("refresh")
    answer("log", no("fatal: bad object"))
    local text = draw()
    assert.truthy(text:find("Commit 50", 1, true))
    assert.truthy(text:find("Not up to date · fatal: bad object", 1, true))
    press("refresh")
    answer("log", commits(50, 1))
    assert.falsy(draw():find("Not up to date", 1, true))
  end)

  it("can ask for older commits again after that failed", function()
    open_log()
    answer("log", commits(400, 300))
    press(app:binding("\12"))
    answer("log", no("fatal: bad object"))
    assert.equal(101, #app.focus.items)
    press(app:binding("\12"))
    assert.equal(201, size(answer("log", commits(400, 200))))
  end)

  it("keeps an answer between tabs until it is stale", function()
    open_tabs()
    press("tab")
    answer("log", commits(50, 1))
    press("backtab")
    press("tab")
    assert.equal(0, #open("log"))
    press("backtab")
    clock = clock + 60
    poll()
    press("tab")
    assert.truthy(draw():find("Commit 50", 1, true))
    assert.equal(1, #open("log"))
  end)

  it("stops a read when its tab closes, and starts again on return", function()
    open_tabs()
    press("tab")
    local first = open("log")[1]
    press("backtab")
    assert.is_true(first.killed)
    press("tab")
    answer("log", commits(50, 1))
    assert.truthy(draw():find("Commit 50", 1, true))
  end)

  it("reads a very long log again only on request", function()
    open_tabs()
    press("tab")
    answer("log", commits(2000, 1900))
    for n = 2, 11 do
      press(app:binding("\12"))
      answer("log", commits(2000, 2000 - n * 100))
    end
    assert.equal(1101, #app.focus.items)
    press("backtab")
    clock = clock + 600
    poll()
    press("tab")
    assert.equal(0, #open("log"))
    press("refresh")
    assert.equal(1101, size(open("log")[1]))
  end)

  local branches = table.concat({ "refs/heads/main", sha(1), "*", "", "", "First", "" }, "\0") .. "\n"
    .. table.concat({ "refs/heads/topic", sha(2), " ", "", "", "Second", "" }, "\0") .. "\n"

  it("asks again for the lists of another branch", function()
    open_tabs()
    press("backtab")
    answer("for-each-ref", ok(branches))
    assert.truthy(draw():find("topic", 1, true))
    press("tab")
    press("refresh")
    answer("rev-parse", ok("/r\ntrue\n"))
    answer("symbolic-ref", ok("topic\n"))
    press("backtab")
    assert.equal(1, #open("for-each-ref"))
  end)

  it("says that a very long log is of another branch until it is read again", function()
    open_tabs()
    press("tab")
    answer("log", commits(2000, 1900))
    for n = 2, 11 do
      press(app:binding("\12"))
      answer("log", commits(2000, 2000 - n * 100))
    end
    -- The branch is looked up on its own here, so that the log is not read.
    for _, entry in pairs(ui.queries(app.host).entries) do
      if entry.key[2] == "repo" then ui.queries(app.host):invalidate(entry.key) end
    end
    poll()
    answer("rev-parse", ok("/r\ntrue\n"))
    answer("symbolic-ref", ok("topic\n"))
    assert.equal(0, #open("log"))
    assert.truthy(draw():find("Another branch now · Ctrl+R", 1, true))
    press("refresh")
    answer("log", commits(2000, 900))
    assert.falsy(draw():find("Another branch now", 1, true))
  end)

  describe("diff pane", function()
    local patch = "@@ -1 +1 @@\n-old\n+new\n"
    before_each(function() launch{ file_diff = { sha = sha(1), path = "one.lua", label = "0000001" } } end)

    it("opens before Git answers, and copies what it shows", function()
      assert.truthy(draw():find("Loading", 1, true))
      assert.is_nil((app:selection_value()))
      answer("show", ok(patch))
      assert.truthy(draw():find("+new", 1, true))
      assert.equal(patch, app:selection_value())
    end)

    it("keeps the patch after a failed refresh and recovers", function()
      answer("show", ok(patch))
      press("refresh")
      assert.truthy(draw():find("+new", 1, true))
      answer("show", no("fatal: gone"))
      local text = draw()
      assert.truthy(text:find("+new", 1, true))
      assert.truthy(text:find("Not up to date · fatal: gone", 1, true))
      assert.equal(patch, app:selection_value())
      press("refresh")
      answer("show", ok(patch))
      assert.falsy(draw():find("Not up to date", 1, true))
    end)

    it("says why there is no patch, also in a narrow pane", function()
      answer("show", no("fatal: gone"))
      assert.truthy(draw():find("fatal: gone", 1, true))
      assert.truthy(table.concat(app:frame(30, 8), "\n"):find("fatal: gone", 1, true))
    end)
  end)

  it("looks a review's commit up without holding the pane, and opens only the last choice", function()
    local splits = {}
    launch({ project = { provider = "GitHub", host = "github.com", path = "org/repo", remote = "origin" },
      hosted_item = { kind = "review", id = "review:4", number = 4, title = "Review", state = "opened" } }, splits)
    local rows = {}
    for n = 1, 2 do rows[n] = { id = sha(n), subject = "Commit " .. n, author = "Ada", date = "" } end
    answer("review", ok({ commits = { items = rows }, files = { items = {} } }))
    assert.truthy(draw():find("Commit 2", 1, true))
    press("down")
    press("open")
    local first = assert(open("cat-file")[1])
    assert.truthy(draw():find("Commit 1", 1, true))
    press("down")
    press("open")
    assert.is_true(first.killed)
    assert.equal(0, #splits)
    answer("cat-file", ok(""))
    assert.equal(1, #splits)
    assert.equal(sha(2), splits[1].commit_id)
    press("open")
    answer("cat-file", no("missing"))
    assert.equal("revision", splits[2].hosted_item.kind)
  end)

  it("keeps the rows while merged branches are being hidden", function()
    open_tabs()
    press("backtab")
    answer("for-each-ref", ok(branches))
    press("toggle_merged")
    assert.truthy(draw():find("topic", 1, true))
    answer("for-each-ref", ok(branches))
    assert.truthy(draw():find("topic", 1, true))
    answer("for-each-ref", ok("refs/heads/main\nrefs/heads/topic\n"))
    local text = draw()
    assert.falsy(text:find("topic", 1, true))
    assert.truthy(text:find("main", 1, true))
    press("toggle_merged")
    assert.truthy(draw():find("topic", 1, true))
  end)

  it("keeps branches after a failure and says why", function()
    open_tabs()
    press("backtab")
    answer("for-each-ref", ok(branches))
    press("refresh")
    answer("for-each-ref", no("fatal: broken"))
    local text = draw()
    assert.truthy(text:find("topic", 1, true))
    assert.truthy(text:find("Not up to date · fatal: broken", 1, true))
  end)

  it("keeps worktrees after a failure and says why", function()
    open_tabs()
    press("backtab")
    press("backtab")
    answer("worktree", ok("worktree /r\0HEAD " .. sha(1) .. "\0branch refs/heads/main\0\0"))
    answer("for-each-ref", ok(""))
    press("refresh")
    answer("worktree", no("fatal: broken"))
    local text = draw()
    assert.truthy(text:find("main", 1, true))
    assert.truthy(text:find("Not up to date · fatal: broken", 1, true))
  end)
end)
