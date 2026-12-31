-- The Git log, branches and worktrees in Files, with answers that take their time.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."

describe("Files Git lists", function()
  local ui, app, jobs, clock, old_rex, old_ui

  local function ok(text) return { ok = true, code = 0, stdout = text, stderr = "" } end
  local function no(text, code) return { ok = false, code = code or 1, stdout = "", stderr = text } end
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
        local name = argv[1] == "git" and argv[12] or argv[1]
        for i, arg in ipairs(argv) do if arg == "hosted" then name = argv[i + 1] end end
        if args.without_git and argv[1] == "git" then return nil, "git: executable file not found in PATH" end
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

  it("reads a folder that failed again by itself", function()
    launch{}
    answer("rex", no("Offline"))
    assert.truthy(draw():find("Offline", 1, true))
    assert.equal(0, #open("rex"))
    for _ = 1, 10 do
      clock = clock + 1
      poll()
      draw()
    end
    answer("rex", ok({ status = "ok", path = "/r", entries = { { name = "sub" } } }))
    assert.truthy(draw():find("sub", 1, true))
    clock = clock + 600
    poll()
    assert.equal(0, #open("rex"))
  end)

  it("reads a folder of another machine again, except after a failed sign-in", function()
    for _, case in ipairs({ { "Connection refused", true }, { "me@box: Permission denied (publickey).", false } }) do
      jobs = {}
      launch{ ssh_host = "box" }
      local reads = 0
      for _ = 1, 40 do
        for _, job in ipairs(jobs) do
          if not job.done and not job.killed then
            job.done, job.result = true, job.kind == "python3" and ok("ab12 /blob") or no(case[1], 255)
            if table.concat(job.argv, " "):find("'files' 'list'", 1, true) then reads = reads + 1 end
          end
        end
        clock = clock + 1
        poll()
        draw()
      end
      assert.equal(case[2], reads > 1, case[1] .. ": " .. reads)
      assert.is_true(reads >= 1 and reads < 8, case[1] .. ": " .. reads)
    end
  end)

  describe("an open search", function()
    local function find(text)
      app:handle("text", "/")
      app:handle("insert", text)
      app:poll_work(assert(app.source.due))
      draw()
    end
    local function folder(path, name)
      return ok({ status = "ok", path = path, entries = { { name = name } } })
    end
    -- A query that is asked again by itself, as after a while.
    local function again(name)
      ui.queries(app.host):invalidate{ "files", name }
      poll()
    end

    it("ends when the folder on screen changes", function()
      launch{}
      answer("rex", folder("/r", "sub"))
      app.focus:visit("/r/sub")
      find("two")
      poll()
      assert.truthy(app.source)
      app.needs_frame = nil
      answer("rex", folder("/r/sub", "deep"))
      -- The frame that takes the answer asks for the next one, which ends it.
      -- Nothing can be done with a result that arrives in between.
      assert.is_true(app.needs_frame)
      poll()
      for _, read in ipairs(open("python3")) do
        assert.equal("/r/sub", read.argv[5], "The read of the old folder has stopped")
      end
      assert.is_nil(app:selected_value())
      app:handle("open")
      draw()
      assert.is_true(app.source == nil)
      assert.truthy(draw():find("deep", 1, true))
    end)

    it("ends when the Git tabs belong to another repository", function()
      open_tabs()
      press("tab")
      answer("log", commits(50, 1))
      find("Commit")
      again("repo")
      answer("rev-parse", ok("/r\ntrue\n"))
      answer("symbolic-ref", ok("main\n"))
      assert.truthy(app.source, "The same repository keeps it")
      again("repo")
      answer("rev-parse", ok("/r/nested\ntrue\n"))
      answer("symbolic-ref", ok("main\n"))
      assert.is_true(app.source == nil)
    end)

    it("drops the word Cached once the provider has answered again", function()
      open_tabs()
      local row = { id = "review:4", kind = "review", number = 4, title = "Fix the bug", state = "opened",
        url = "https://github.com/org/one/pull/4", updated = "" }
      answer("detect", ok({ provider = "GitHub", host = "github.com", path = "org/one", remote = "origin" }))
      press("backtab")
      answer("activity", ok({ reviews = { items = { row } }, issues = { items = {} }, runs = { items = {} } }))
      find("bug")
      -- The page that failed is still to come, so it has a cursor.
      answer("search", ok({ items = {}, error = "Reviews: away", next_cursor = "page 1" }))
      assert.truthy(draw():find("Cached · ", 1, true), draw())
      press("refresh")
      answer("search", ok({ items = { row } }))
      assert.falsy(draw():find("Cached", 1, true))
      assert.truthy(draw():find("Fix the bug", 1, true))
      assert.equal("review:4", app.source:current().id)
    end)

    it("ends when the provider shows another project", function()
      open_tabs()
      local function project(path)
        return ok({ provider = "GitHub", host = "github.com", path = path, remote = "origin" })
      end
      answer("detect", project("org/one"))
      press("backtab")
      assert.truthy(draw():find("GitHub", 1, true))
      find("bug")
      assert.truthy(app.source)
      again("provider")
      answer("detect", project("org/one"))
      assert.truthy(app.source, "The same project keeps it")
      again("provider")
      answer("detect", project("org/two"))
      assert.is_true(app.source == nil)
    end)
  end)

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

  describe("when Git fails", function()
    local absent = "fatal: not a git repository (or any of the parent directories): .git"
    local function open_log_tab()
      open_tabs()
      press("tab")
      answer("log", commits(50, 1))
    end

    it("keeps the tab and its rows with the reason, and recovers", function()
      open_log_tab()
      press("refresh")
      answer("rev-parse", no("fatal: bad config line 6", 128))
      answer("env", no("fatal: bad config line 6", 128))
      answer("log", no("fatal: bad config line 6", 128))
      for _, pane in ipairs({ { 100, 24 }, { 46, 20 }, { 24, 9 } }) do
        local text = table.concat(app:frame(pane[1], pane[2]), "\n"):gsub("\27%[[%d;]*m", "")
        assert.truthy(text:find("Commit 50", 1, true))
        assert.truthy(text:find("bad config", 1, true), text)
      end
      press("refresh")
      answer("rev-parse", ok("/r\ntrue\n"))
      answer("symbolic-ref", ok("main\n"))
      answer("log", commits(51, 1))
      local text = draw()
      assert.truthy(text:find("Commit 51", 1, true))
      assert.falsy(text:find("Not up to date", 1, true))
    end)

    it("keeps the branch name when only HEAD cannot be read", function()
      open_log_tab()
      press("refresh")
      answer("rev-parse", ok("/r\ntrue\n"))
      answer("symbolic-ref", no("fatal: cannot read HEAD", 128))
      local text = draw()
      assert.truthy(text:find("main", 1, true))
      assert.falsy(text:find("detached", 1, true))
      assert.truthy(text:find("cannot read HEAD", 1, true))
    end)

    it("knows a detached HEAD by its exit code", function()
      open_log_tab()
      press("refresh")
      answer("rev-parse", ok("/r\ntrue\n"))
      answer("symbolic-ref", no("", 1))
      answer("rev-parse", ok("abc1234\n"))
      assert.truthy(draw():find("abc1234 (detached)", 1, true))
    end)

    it("keeps the tab while a damaged repository still has its .git", function()
      open_log_tab()
      press("refresh")
      answer("rev-parse", no(absent, 128))
      assert.same({ "test", "-e", "/r/.git" }, answer("test", ok("")).argv)
      assert.truthy(draw():find("Commit 50", 1, true))
      assert.truthy(draw():find("not a git repository", 1, true))
    end)

    it("lets the tab go without a word when the repository is gone", function()
      open_log_tab()
      press("refresh")
      answer("rev-parse", no(absent, 128))
      answer("test", no("", 1))
      local text = draw()
      assert.falsy(text:find("Git Log", 1, true))
      assert.falsy(text:find("not a git repository", 1, true))
    end)

    it("lets the tab go without a word inside .git, in any language", function()
      local bare = "fatal: this operation must be run in a work tree"
      for _, said in ipairs({ bare, "fatal: Kein Arbeitsverzeichnis" }) do
        jobs = {}
        open_log_tab()
        press("refresh")
        answer("rev-parse", no(said, 128))
        if said ~= bare then
          local argv = answer("env", no(bare, 128)).argv
          assert.same({ "rev-parse", "--show-toplevel", "--is-inside-work-tree" }, { argv[6], argv[7], argv[8] })
        end
        assert.equal(0, #open("env") + #open("test"))
        assert.falsy(draw():find("Git Log", 1, true))
        assert.falsy(draw():find("fatal", 1, true))
      end
    end)

    it("stays silent outside a repository, in any language", function()
      local bare = "fatal: this operation must be run in a work tree"
      for _, said in ipairs({ absent, "fatal: Kein Git-Repository", bare }) do
        jobs = {}
        launch{}
        answer("rev-parse", no(said, 128))
        if said:find("Kein", 1, true) then answer("env", no(absent, 128)) end
        assert.equal(0, #open("env") + #open("test"))
        assert.falsy(draw():find("fatal", 1, true))
        assert.falsy(draw():find("Git Log", 1, true))
      end
    end)

    it("stays silent on a machine without Git", function()
      launch{ without_git = true }
      poll()
      assert.falsy(draw():find("executable", 1, true))
    end)

    it("says why a repository cannot be read the first time", function()
      launch{}
      answer("rev-parse", no("fatal: detected dubious ownership", 128))
      answer("env", no("fatal: detected dubious ownership", 128))
      assert.truthy(draw():find("dubious ownership", 1, true))
    end)

    it("counts nothing before the first answer", function()
      open_tabs()
      press("backtab")
      answer("for-each-ref", no("fatal: broken", 128))
      press("backtab")
      answer("worktree", no("fatal: broken", 128))
      for _, key in ipairs({ "tab", "backtab" }) do
        for _, pane in ipairs({ { 100, 24 }, { 24, 9 } }) do
          local text = table.concat(app:frame(pane[1], pane[2]), "\n"):gsub("\27%[[%d;]*m", "")
          assert.falsy(text:find("0 ", 1, true), text)
          assert.truthy(text:find("broken", 1, true), text)
        end
        press(key)
      end
    end)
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

  describe("the lookup of the provider", function()
    local project = { provider = "GitHub", host = "github.com", path = "org/repo", remote = "origin" }
    local away = "Provider unavailable · Cannot reach the machine"
    local told
    local function has(text) return draw():find(text, 1, true) ~= nil end
    -- Every message that the page shows from now on.
    local function listen()
      local notify = app.notify
      told = {}
      function app:notify(text, ...)
        if text then told[#told + 1] = text end
        return notify(self, text, ...)
      end
    end
    local function fails(text) answer("detect", ok({ error = text or "Cannot reach the machine" })) end
    local function reload()
      app:handle(app:binding("\18"))
      draw()
      poll()
    end
    local function again()
      ui.queries(app.host):invalidate{ "files", "provider" }
      poll()
    end
    before_each(function()
      open_tabs()
      listen()
    end)

    it("says why it failed, and marks the Git tabs until it is known", function()
      fails()
      assert.same({ away }, told)
      assert.is_true(has(away))
      app:notify("Copied")
      press("tab")
      answer("log", commits(3, 1))
      assert.is_true(has("Provider unavailable"))
      assert.is_false(has("Cannot reach"))
      press("web")
      assert.is_true(has(away))
      app:notify("Copied")
      press("tab")
      assert.is_true(has("Provider unavailable"))
      -- A short pane has no row for the mark alone.
      assert.is_nil(table.concat(app:frame(46, 14), "\n"):find("Provider unavailable", 1, true))
      press("tab")
      assert.is_true(has("Provider unavailable"))
      assert.is_true(table.concat(app:frame(46, 14), "\n"):find("Provider unavailable", 1, true) ~= nil)
      reload()
      answer("detect", ok(project))
      assert.is_false(has("Provider unavailable"))
      assert.is_true(has("GitHub"))
    end)

    it("says the same reason again after Ctrl+R, but not after a quiet try", function()
      fails()
      again()
      fails()
      again()
      fails("Another reason")
      again()
      fails()
      assert.same({ away }, told)
      reload()
      local job = open("detect")[1]
      app.needs_frame = nil
      job.done, job.result = true, ok({ error = "Cannot reach the machine" })
      poll()
      assert.is_true(app.needs_frame, "The same words need a frame to be said")
      draw()
      assert.same({ away, away }, told)
    end)

    it("is silent when there is no provider", function()
      answer("detect", ok({}))
      press("tab")
      answer("log", commits(3, 1))
      assert.is_false(has("Provider"))
      reload()
      answer("detect", ok({}))
      assert.same({}, told)
    end)

    it("keeps a known project when a later try fails", function()
      answer("detect", ok(project))
      again()
      fails()
      assert.same({}, told)
      assert.is_true(has("GitHub"))
      reload()
      fails()
      assert.same({ away }, told)
      app:notify("Copied")
      press("tab")
      answer("log", commits(3, 1))
      assert.is_true(has("GitHub"))
      assert.is_false(has("Provider unavailable"))
    end)

    it("drops the mark with its repository", function()
      fails()
      press("tab")
      answer("log", commits(3, 1))
      app:notify("Copied")
      assert.is_true(has("Provider unavailable"))
      ui.queries(app.host):invalidate{ "files", "repo" }
      poll()
      answer("rev-parse", ok("/r/nested\ntrue\n"))
      answer("symbolic-ref", ok("main\n"))
      assert.is_false(has("Provider unavailable"))
      fails()
      assert.is_true(has(away))
    end)
  end)

  describe("the provider of a log pane", function()
    local project = { provider = "GitHub", host = "github.com", path = "org/repo", remote = "origin" }
    local function has(text)
      local screen = draw()
      assert(screen:find(text, 1, true), "No " .. text .. " in\n" .. screen)
    end
    local function activity()
      return ok({ reviews = { items = {} }, issues = { items = {} }, runs = { items = { { kind = "run", id = "run:1",
        number = 1, sequence = 1, title = "Build", workflow = "Build", state = "success", sha = sha(2),
        branch = "main" } } } })
    end
    before_each(function()
      open_log()
      answer("log", commits(3, 1))
    end)

    it("is looked up behind the commits, which show first", function()
      has("Commit 3")
      answer("symbolic-ref", ok("main\n"))
      assert.equal("main", open("detect")[1].argv[#open("detect")[1].argv])
      answer("detect", ok(project))
      answer("activity", activity())
      has("CI ✓ Passed")
    end)

    it("is not asked about activity when there is none, and nothing is said", function()
      answer("symbolic-ref", no("", 1))
      answer("detect", ok({}))
      assert.equal(0, #open("activity"))
      assert.is_nil(draw():find("Provider", 1, true))
    end)

    it("says when the lookup failed, stays marked, and Ctrl+R tries again", function()
      answer("symbolic-ref", ok("main\n"))
      answer("detect", ok({ error = "Cannot reach the machine" }))
      has("Cannot reach the machine")
      app:notify("Copied")
      has("Provider unavailable")
      assert.is_nil(draw():find("Cannot reach the machine", 1, true))
      press("web")
      has("Cannot reach the machine")
      has("Commit 3")
      press("refresh")
      answer("log", commits(3, 1))
      answer("symbolic-ref", ok("main\n"))
      answer("detect", ok(project))
      assert.equal(1, #open("activity"))
      app:notify("Copied")
      assert.is_nil(draw():find("Provider unavailable", 1, true))
    end)

    it("says the same reason again after Ctrl+R", function()
      for _ = 1, 2 do
        answer("symbolic-ref", ok("main\n"))
        answer("detect", ok({ error = "Cannot reach the machine" }))
        has("Provider unavailable · Cannot reach the machine")
        press(app:binding("\18"))
        assert.is_nil(draw():find("Cannot reach", 1, true))
        answer("log", commits(3, 1))
      end
    end)

    it("says when Git does not answer about the branch, and asks nobody else", function()
      answer("symbolic-ref", { ok = false, code = 255, stderr = "Connection refused" })
      has("Connection refused")
      assert.equal(0, #open("detect"))
    end)

    it("keeps what is known when a later lookup fails", function()
      answer("symbolic-ref", ok("main\n"))
      answer("detect", ok(project))
      answer("activity", activity())
      press("refresh")
      answer("log", commits(3, 1))
      answer("symbolic-ref", ok("main\n"))
      answer("detect", ok({ error = "Cannot reach the machine" }))
      has("CI ✓ Passed")
      has("Cannot reach the machine")
    end)
  end)

  describe("commit view", function()
    local project = { provider = "GitHub", host = "github.com", path = "org/repo", remote = "origin" }
    local patch = "@@ -1 +1 @@\n-old\n+new\n"
    local function about(subject)
      return ok(table.concat({ sha(1), "Ada", "1700000000", subject or "Fix #7\n\nLonger text",
        "\n1\t2\tone.lua" }, "\0") .. "\0")
    end
    local function related(title)
      return ok({ reviews = { items = {} }, runs = { items = {} }, issues = { items = { { kind = "issue",
        id = "issue:7", number = 7, title = title or "Broken search", state = "opened" } } } })
    end
    local function show(args, splits)
      args = args or {}
      args.commit_id = sha(1)
      launch(args, splits)
    end
    local function has(text)
      local screen = draw()
      assert(screen:find(text, 1, true), "No " .. text .. " in\n" .. screen)
    end
    local function lacks(text) assert.is_nil(draw():find(text, 1, true)) end

    it("opens before Git answers and reads each tab once", function()
      show()
      has("Loading…")
      assert.equal(1, #open("show"))
      answer("show", about())
      has("Fix #7")
      has("one.lua")
      press("tab")
      has("Loading…")
      answer("show", ok(patch))
      has("+new")
      press("tab")
      has("Fix #7")
      press("tab")
      has("+new")
      assert.equal(0, #open("show"))
      assert.equal(2, #jobs)
    end)

    it("says why there is nothing to show, and Ctrl+R tries again", function()
      show()
      answer("show", no("fatal: bad object"))
      has("fatal: bad object")
      lacks("Loading…")
      press("refresh")
      answer("show", about())
      has("Fix #7")
      lacks("bad object")
      press("tab")
      answer("show", no("fatal: no patch"))
      has("fatal: no patch")
      press("refresh")
      answer("show", ok(patch))
      has("+new")
    end)

    it("keeps the text when a refresh fails, and refreshes only the tab on screen", function()
      show()
      answer("show", about())
      press("tab")
      answer("show", ok(patch))
      press("refresh")
      assert.equal(1, #open("show"))
      assert.truthy(table.concat(open("show")[1].argv, " "):find("--patch", 1, true))
      answer("show", no("fatal: gone"))
      has("+new")
      has("Not up to date · fatal: gone")
      press("tab")
      has("Fix #7")
      assert.equal(0, #open("show"))
    end)

    it("shows what a refresh brought", function()
      show()
      answer("show", about())
      press("refresh")
      answer("show", about("Another message"))
      has("Another message")
      lacks("Fix #7")
      press("tab")
      answer("show", ok(patch))
      press("refresh")
      answer("show", ok((patch:gsub("new", "newer"))))
      has("+newer")
    end)

    it("stops a read when its tab or the pane is left", function()
      show()
      local first = open("show")[1]
      press("tab")
      assert.is_true(first.killed)
      local second = open("show")[1]
      press("tab")
      assert.is_true(second.killed)
      local third = open("show")[1]
      app:shutdown()
      assert.is_true(third.killed)
    end)

    it("asks for related activity once the message is known, and not again on the way back", function()
      show{ project = project }
      assert.equal(0, #open("commit"))
      answer("show", about())
      has("Loading related…")
      assert.equal("7", open("commit")[1].argv[#open("commit")[1].argv])
      answer("commit", related())
      has("Broken search")
      press("tab")
      answer("show", ok(patch))
      press("tab")
      has("Broken search")
      assert.equal(0, #open("commit"))
      press("refresh")
      assert.equal(1, #open("show"))
      assert.equal(1, #open("commit"))
      answer("commit", related("Still broken"))
      has("Still broken")
    end)

    it("keeps the commit when the provider fails", function()
      show{ project = project }
      answer("show", about())
      answer("commit", ok({ error = "Rate limited. Try again later" }))
      has("Fix #7")
      has("Rate limited")
      press("refresh")
      answer("commit", related())
      has("Broken search")
    end)

    it("does not move text under a selection", function()
      show{ project = project }
      answer("show", about())
      app.focus.anchor, app.focus.cursor = 0, 3
      local selected = app.focus:selected_text()
      answer("commit", related())
      lacks("Broken search")
      assert.equal(selected, app.focus:selected_text())
      app.focus.anchor = nil
      app:on_tick(os.time())
      has("Broken search")
    end)

    it("keeps nothing of a commit after the pane, and none for another host", function()
      show()
      answer("show", about())
      local entries, found = ui.queries(rex).entries, 0
      for _, entry in pairs(entries) do
        assert.equal(0, entry.keep)
        found = found + 1
      end
      assert.equal(1, found)
      local here = next(entries)
      show{ ssh_host = "box" }
      local there = next(ui.queries(rex).entries)
      assert.is_string(there)
      assert.are_not.equal(here, there)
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
