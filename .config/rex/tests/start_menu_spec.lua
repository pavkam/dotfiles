-- Rows and ranking of the start menu.
-- Run with: busted (from .config/rex)
local items = dofile("plugins/start_menu/items.lua")

local function repo(name, worktrees)
  return { path = "/home/me/dev/" .. name, name = name, folder = "~/dev", branch = "main", worktrees = worktrees or {} }
end

local function data()
  return {
    home = "/home/me", scanned = true, limits = { repos = { 5, 12 }, sessions = { 3, 6 } },
    repos = { repo("api", { repo("api-fix"), repo("api-next") }), repo("website"), repo("rapid") },
    pinned = { { name = "Home (~)", run = "", cwd = "/home/me", description = "", icon = "", tag = "", pinned = true } },
    groups = {},
    sessions = {
      { agent = "claude", id = "1", title = "Fix the login page", cwd = "/home/me/dev/website", branch = "main" },
      { agent = "codex", id = "2", title = "Tidy up", cwd = "/home/me/dev/api", branch = "api-next" },
    },
  }
end

local function tools(position, extra)
  local items = { { name = "htop", run = "htop", cwd = "/home/me", description = "Processes", icon = "", tag = "" } }
  for _, item in ipairs(extra or {}) do items[#items + 1] = item end
  return { id = "group:1", title = "Tools", icon = "", position = position or "top", items = items }
end

local function all(trees) return { repos = 12, sessions = 6, trees = trees or 0 } end

local function list(rows, field)
  local result = {}
  for i, row in ipairs(rows) do result[i] = row[field or "name"] end
  return result
end

describe("start menu rows", function()
  it("lists Home and the repositories, then sessions", function()
    assert.same({ "Home (~)", "api", "website", "rapid", "Fix the login page", "Tidy up" },
      list(items.recent(data(), all())))
  end)

  it("draws the menu's own groups above the folders or below the sessions", function()
    local menu = data()
    menu.groups = { tools("top") }
    assert.same({ "htop", "Home (~)", "api", "website", "rapid", "Fix the login page", "Tidy up" },
      list(items.recent(menu, all())))
    menu.groups = { tools("bottom") }
    assert.same({ "Home (~)", "api", "website", "rapid", "Fix the login page", "Tidy up", "htop" },
      list(items.recent(menu, all())))
    assert.same({ "folders", "sessions", "group:1" }, list(items.groups(menu), "id"))
  end)

  it("numbers the digits down the screen, through the groups", function()
    local menu = data()
    menu.groups = { tools("top") }
    local rows = items.recent(menu, all())
    assert.same({ "1", "2", "3" }, { rows[1].key, rows[2].key, rows[3].key })
    assert.equal("group:1", rows[1].group)
    assert.equal("folders", rows[2].group)
  end)

  it("skips a group without entries", function()
    local menu = data()
    menu.groups = { { id = "group:1", title = "Empty", position = "top", items = {} } }
    assert.same({ "folders", "sessions" }, list(items.groups(menu), "id"))
  end)

  it("numbers what a digit opens and skips worktrees", function()
    local rows = items.recent(data(), all(1))
    assert.same({ "Home (~)", "api", "api-fix", "website" }, { rows[1].name, rows[2].name, rows[3].name, rows[4].name })
    assert.same({ "1", "2", nil, "3" }, { rows[1].key, rows[2].key, rows[3].key, rows[4].key })
    assert.equal(1, rows[3].more)
  end)

  it("stops numbering at 9", function()
    local many = data()
    for i = 1, 9 do many.repos[#many.repos + 1] = repo("extra" .. i) end
    local rows = items.recent(many, all())
    assert.equal("9", rows[9].key)
    assert.is_nil(rows[10].key)
  end)

  it("numbers nothing before the first scan, when rows still move", function()
    local early = data()
    early.scanned = false
    assert.is_nil(items.recent(early, all())[1].key)
  end)
end)

describe("start menu plan", function()
  local function busy()
    local many = data()
    many.repos = {}
    for i = 1, 14 do many.repos[i] = repo("r" .. i, { repo("w" .. i) }) end
    for i = 3, 8 do many.sessions[i] = { agent = "claude", id = tostring(i), title = "s" .. i, cwd = "/", branch = "" } end
    return many
  end

  it("starts at 5 repositories and 3 sessions in a short pane", function()
    assert.same({ repos = 5, sessions = 3, trees = 0 }, items.plan(busy(), 10))
  end)

  it("adds rows only while every command and session still fits", function()
    -- 5 repositories, Home, 3 sessions, two headings and the gap between them take 14 rows.
    assert.same({ repos = 5, sessions = 3, trees = 0 }, items.plan(busy(), 14))
    assert.same({ repos = 6, sessions = 4, trees = 0 }, items.plan(busy(), 16))
    assert.same({ repos = 12, sessions = 6, trees = 0 }, items.plan(busy(), 29))
    assert.same({ repos = 12, sessions = 6, trees = 3 }, items.plan(busy(), 36))
  end)

  it("gives columns side by side the full height each", function()
    assert.same({ repos = 9, sessions = 6, trees = 0 }, items.plan(busy(), 12, 130))
  end)

  it("keeps room for every entry of a group of the menu's own", function()
    local menu = busy()
    menu.groups = { tools("top", { { name = "a", run = "a", cwd = "" }, { name = "b", run = "b", cwd = "" } }) }
    -- The group adds 3 rows, 2 for its heading and 1 for the gap: 20 rows in all.
    assert.same({ repos = 5, sessions = 3, trees = 0 }, items.plan(menu, 20))
    assert.same({ repos = 6, sessions = 3, trees = 0 }, items.plan(menu, 21))
    assert.same({ repos = 6, sessions = 4, trees = 0 }, items.plan(menu, 22))
  end)

  it("puts three groups side by side only in a wide pane", function()
    local menu = busy()
    menu.groups = { tools("top") }
    assert.equal(12, items.plan(menu, 16, 200).repos)
    assert.is_true(items.plan(menu, 16, 130).repos < 12)
  end)

  it("keeps a number set in the config", function()
    local few = busy()
    few.limits = { repos = { 1, 1 }, sessions = { 0, 0 } }
    local plan = items.plan(few, 50)
    assert.same({ 1, 0 }, { plan.repos, plan.sessions })
    plan.trees = 0
    assert.same({ "Home (~)", "r1" }, list(items.recent(few, plan)))
  end)
end)

describe("start menu pins", function()
  local function pinned()
    local menu = data()
    menu.pinned[1].name = "Home"
    menu.groups = { tools("bottom") }
    table.insert(menu.repos, 1, repo(".dotfiles", { repo("fix") }))
    menu.repos[1].pinned = true
    return menu
  end

  it("lists Home and the dotfiles first", function()
    local rows = items.recent(pinned(), all())
    assert.same({ "Home", ".dotfiles", "api", "website", "rapid", "Fix the login page" }, { (table.unpack or unpack)(list(rows), 1, 6) })
    assert.same({ "1", "2", "3" }, { rows[1].key, rows[2].key, rows[3].key })
  end)

  it("lists the dotfiles on top of the configured number", function()
    local few = pinned()
    few.limits = { repos = { 1, 1 }, sessions = { 0, 0 } }
    assert.same({ "Home", ".dotfiles", "api", "htop" }, list(items.recent(few, { repos = items.plan(few, 50).repos, sessions = 0, trees = 0 })))
    few.limits.repos = { 0, 0 }
    assert.same({ "Home", ".dotfiles", "htop" }, list(items.recent(few, { repos = items.plan(few, 50).repos, sessions = 0, trees = 0 })))
  end)

  it("keeps one agent for a repository and its worktrees", function()
    local rows = items.recent(pinned(), all(1))
    assert.same({ "/home/me", "/home/me/dev/.dotfiles", "/home/me/dev/.dotfiles" },
      { items.folder(rows[1]), items.folder(rows[2]), items.folder(rows[3]) })
    assert.same({ kind = "repo", path = "/home/me/dev/fix", repo = "/home/me/dev/.dotfiles" }, items.choice(rows[3]))
    assert.is_nil(items.folder(items.search(pinned(), "htop")[1]))
    assert.equal("/home/me", items.folder(items.search(pinned(), "Home")[1]))
    assert.is_nil(items.folder(items.search(pinned(), "login")[1]))
  end)
end)

describe("start menu search", function()
  it("ranks a name's start above a match inside it", function()
    assert.same({ "api", "rapid" }, { list(items.search(data(), "api"))[1], list(items.search(data(), "api"))[4] })
  end)

  it("finds worktrees and sessions beyond the limits", function()
    local few = data()
    few.limits = { repos = { 1, 1 }, sessions = { 1, 1 } }
    assert.same({ "repo:/home/me/dev/api-next", "session:codex:2" }, list(items.search(few, "apinext"), "id"))
  end)

  it("finds sessions by title and folder", function()
    assert.equal("session:claude:1", items.search(data(), "login")[1].id)
    assert.same({ "website", "Fix the login page" }, list(items.search(data(), "website")))
  end)

  it("puts a typed folder path first", function()
    assert.equal("Home (~)", items.search(data(), "~")[1].name)
  end)

  it("numbers nothing and finds nothing for nonsense", function()
    assert.is_nil(items.search(data(), "api")[1].key)
    assert.same({}, items.search(data(), "zzzz"))
  end)

  it("matches across word starts and not out of order", function()
    assert.is_true(items.fuzzy("sm", "start-menu") > items.fuzzy("sm", "passes them"))
    assert.is_nil(items.fuzzy("ms", "sm"))
  end)
end)

describe("start menu choice", function()
  it("names what the backend opens", function()
    local menu = data()
    menu.groups = { tools("bottom") }
    local rows = items.recent(menu, all(1))
    assert.same({ kind = "repo", path = "/home/me/dev/api-fix", repo = "/home/me/dev/api" }, items.choice(rows[3]))
    assert.same({ kind = "cmd", cwd = "/home/me", run = "htop" }, items.choice(rows[8]))
    assert.same({ kind = "session", agent = "claude", id = "1", cwd = "/home/me/dev/website" }, items.choice(rows[6]))
  end)
end)

describe("start menu pane", function()
  local json = require("tests.support.json")
  local ui = dofile("lib/ui.lua")
  local saved, clock, jobs, host, path, known_name

  -- Each host has a cache and jobs of its own.
  local function rig()
    jobs = {}
    host = { json = json, session_id = "s", block_id = "viewer", block = { call = function() end },
      session = { list_blocks = function() return { blocks = {} } end }, call = function() return {} end, exec = {} }
    function host.exec.start(argv, options)
      local asks_name = #argv == 1 and argv[1] == "hostname"
      assert.is_true(asks_name or argv[3] == "start_menu")
      local job = { name = asks_name and "hostname" or argv[4], words = argv,
        input = options.stdin and json.decode(options.stdin) }
      function job:running() return not self.result and not self.killed end
      function job:kill() self.killed = true end
      function job:wait()
        -- Only a write is waited for, when the pane is gone.
        if not self.result and self.name == "pick" then self.result = { ok = true, stdout = "waited\n" } end
        assert(self.result and not self.killed, "Only ready work can be collected")
        return self.result
      end
      jobs[#jobs + 1], jobs[job.name] = job, job
      return job
    end
  end
  before_each(function()
    saved, clock, path = { rex = _G.rex, ui = _G.ui }, math.ceil(os.clock()), os.tmpname()
    os.remove(path)
    ui.host.reset()
    known_name = "desk"
    ui.here().known_hostname = function() return known_name end
    rig()
  end)
  after_each(function()
    _G.rex, _G.ui = saved.rex, saved.ui
    os.remove(path)
  end)

  local function view(extra)
    local result = data()
    for _, part in ipairs({ result.repos, result.repos[1].worktrees }) do
      for _, row in ipairs(part) do
        row.kind, row.color, row.time, row.dirty, row.ahead, row.behind = "python", "#ffffff", os.time(), 0, 0, 0
        row.commits, row.files = {}, {}
      end
    end
    for _, session in ipairs(result.sessions) do session.time, session.prompt, session.live = os.time(), "", false end
    result.pinned = {}
    result.title, result.problem, result.icons = "Start", "", false
    result.agent, result.folder_agents = "claude", { ["/home/me/dev/website"] = "codex" }
    result.agents = { { name = "shell", icon = "" }, { name = "claude", icon = "" }, { name = "codex", icon = "" } }
    for name, value in pairs(extra or {}) do result[name] = value end
    return result
  end
  local function launch(auto, reload_state)
    local app
    if not reload_state then rig() end
    host.args = { result = path, auto = auto }
    local facade = setmetatable({ reload_state = reload_state }, { __index = ui })
    function facade.plugin_dir() return "plugins/start_menu/" end
    function facade.preferences() return ui.preferences("start_menu", false) end
    function facade.app(opts)
      opts.host = host
      app = ui.app(opts)
      function app:run(status) self.status = status end
      return app
    end
    _G.rex, _G.ui = host, facade
    assert(loadfile("plugins/start_menu/viewer.lua"))()
    return app
  end
  -- One pass of the run loop: collect, draw, then what follows a paint.
  local function pass(app, seconds)
    clock = clock + (seconds or 1)
    app:poll_work(clock)
    local text = table.concat((app:frame(90, 40)), "\n"):gsub("\27%[[%d;]*m", "")
    if app.on_paint then app:on_paint() end
    return text
  end
  local function reply(app, name, value)
    assert(jobs[name]:running(), name .. " is not running")
    jobs[name].result = { ok = true, stdout = type(value) == "string" and value or json.encode(value) }
    return pass(app)
  end
  local function fail(app, name, why)
    jobs[name].result = { ok = false, stdout = "", stderr = why }
    return pass(app)
  end
  local function has(text, words) assert(text:find(words, 1, true), "Missing " .. words .. " in\n" .. text) end
  local function lacks(text, words) assert(not text:find(words, 1, true), words .. " in\n" .. text) end
  local function ready(auto)
    local app = launch(auto)
    pass(app)
    reply(app, "list", view())
    pass(app)
    return app
  end
  local function shell()
    local file = io.open(path)
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    return text
  end
  local function count(name)
    local n = 0
    for _, job in ipairs(jobs) do if job.name == name then n = n + 1 end end
    return n
  end

  it("paints before it reads anything, then shows the last scan and a fresh one", function()
    local app = launch()
    app:frame(90, 40)
    assert.equal(0, #jobs)
    has(pass(app), "Loading…")
    assert.equal("list", jobs[1].name)
    local text = reply(app, "list", view())
    has(text, "website")
    has(text, "Fix the login page")
    pass(app)
    assert.equal("scan", jobs[2].name)
    local fresh = view()
    fresh.repos[2].name = "website-two"
    has(reply(app, "scan", fresh), "website-two")
    assert.equal(1, app.focus.index)
  end)

  it("draws the menu's own group above the folders, with descriptions lined up", function()
    local app = launch()
    pass(app)
    local group = tools("top", { { name = "Downloads", run = "", cwd = "/home/me/Downloads", description = "To sort",
      icon = "folder", tag = "files", color = 75 } })
    local text = reply(app, "list", view({ groups = { group } }))
    has(text, "Tools")
    has(text, "htop")
    has(text, "Downloads  To sort")
    has(text, "files")
    assert.is_true(text:find("Tools", 1, true) < text:find("Open", 1, true))
    assert.is_true(text:find("Downloads", 1, true) < text:find("website", 1, true))
    local rows = app.focus.rows
    assert.equal("group:1", app.focus:current().group)
    assert.equal("htop", rows[1].item.name)
  end)

  it("draws an agent with the toolkit's icon for its program and keeps a space clear of the glyph", function()
    local app = launch()
    pass(app)
    local menu = view({ icons = true })
    menu.agents = { { name = "shell", program = "shell" }, { name = "claude-max", program = "claude" } }
    menu.repos[1].dirty = 3
    local text = reply(app, "list", menu)
    has(text, "● 3") -- a bullet and its number are apart
    local codex = utf8.char(0xF121)
    has(text, codex .. "  Tidy up")
    has(text, utf8.char(0xF069) .. "  Fix the login page")
    assert.equal(ui.glyph("claude"), ui.identity_glyph("claude"))
    assert.equal(ui.glyph("cursor"), ui.identity_glyph("cursor-agent"))
  end)

  it("draws a repository with the toolkit's icon for its kind of project, and plain git for any other", function()
    local app = launch()
    pass(app)
    local menu = view({ icons = true })
    menu.repos[1].kind, menu.repos[2].kind = "rust", "nonsense"
    local text = reply(app, "list", menu)
    has(text, utf8.char(0xE7A8) .. " api")
    has(text, utf8.char(0xE702) .. " website")
    assert.equal(utf8.char(0xE7A8), ui.glyph("proj_rust", "nerd"))
    assert.equal("rs", ui.glyph("proj_rust", "unicode"))
  end)

  it("draws the plain marker of a kind of project when icons are off", function()
    local app = launch()
    pass(app)
    local menu = view({ icons = false })
    menu.repos[1].kind, menu.repos[2].kind = "rust", "nonsense"
    local text = reply(app, "list", menu)
    has(text, "rs api")
    has(text, "git website")
  end)

  -- As on a Mac, where no file tells the name.
  describe("without the name of this machine", function()
    before_each(function() known_name = nil end)

    local function title_row(text)
      for line in (text .. "\n"):gmatch("(.-)\n") do if line:find("Start", 1, true) then return line end end
      error("No title in\n" .. text)
    end

    it("paints first and changes nothing but the name when it comes", function()
      local app = launch()
      app:frame(90, 40)
      assert.equal(0, #jobs)
      pass(app)
      assert.equal(1, count("hostname"))
      local before = reply(app, "list", view())
      has(before, "website")
      jobs.hostname.result = { ok = true, stdout = "studio.local\n" }
      local after = pass(app)
      has(title_row(after), "Start  studio")
      -- The cat moves by itself, so its columns are left out.
      local function rest(text)
        local rows = {}
        for line in (text .. "\n"):gmatch("(.-)\n") do rows[#rows + 1] = line end
        return table.concat(rows, "\n", 8, 36)
      end
      assert.equal(rest(before), rest(after))
      assert.equal(1, count("hostname"))
    end)

    it("stays usable while the name is slow or can't be read", function()
      local app = ready()
      assert.is_true(jobs.hostname:running())
      app:handle("text", "2")
      pass(app)
      assert.equal("pick", jobs[#jobs].name)
      app = ready()
      lacks(fail(app, "hostname", "gone"), "gone")
      has(title_row(pass(app)), "Start")
      has(pass(app), "website")
      jobs.hostname = nil
      for _ = 1, 20 do pass(app, 10) end
      assert.is_true(count("hostname") > 1, "Asked again later")
      reply(app, "hostname", "studio\n")
      has(title_row(pass(app)), "Start  studio")
    end)
  end)

  it("opens no file while it draws", function()
    -- A viewer that has just started, so nothing is known yet.
    local shared, sys, open, opened = ui, package.loaded["dot.sys"], io.open, {}
    package.loaded["dot.sys"] = nil
    ui = dofile("lib/ui.lua")
    local ok, problem = pcall(function()
      local app = launch()
      local frame = app.frame
      function app:frame(...)
        rawset(io, "open", function(name, ...)
          opened[#opened + 1] = name
          return open(name, ...)
        end)
        local drawn = { pcall(frame, self, ...) }
        rawset(io, "open", open)
        assert(drawn[1], drawn[2])
        return drawn[2], drawn[3], drawn[4]
      end
      app:frame(90, 40)
      pass(app)
      has(reply(app, "list", view()), "Start")
      pass(app)
    end)
    ui, package.loaded["dot.sys"] = shared, sys
    assert(ok, problem)
    assert.same({}, opened)
  end)

  it("shows the name at once when a file tells it", function()
    local app = launch()
    pass(app)
    has(reply(app, "list", view()), "Start  desk")
    assert.equal(0, count("hostname"))
  end)

  it("keeps the rows when a scan fails, says so and recovers", function()
    local app = ready()
    local text = fail(app, "scan", "git is gone\n")
    has(text, "website")
    has(text, "Can't scan repositories: git is gone")
    app:handle("refresh")
    pass(app)
    assert.equal(1, count("list"))
    assert.equal(2, count("scan"))
    has(pass(app), "website")
    text = reply(app, "scan", view())
    lacks(text, "Can't scan")
    has(text, "website")
  end)

  it("ends with the reason when there is nothing to list, so the shell opens the other menu", function()
    host.args = { result = path }
    local app
    local facade = setmetatable({}, { __index = ui })
    function facade.plugin_dir() return "plugins/start_menu/" end
    function facade.preferences() return ui.preferences("start_menu", false) end
    function facade.app(opts)
      opts.host = host
      app = ui.app(opts)
      function app:run()
        pass(self)
        fail(self, "list", "No start menu settings at menu.yaml\n")
        assert.is_true(self.closed)
      end
      return app
    end
    _G.rex, _G.ui = host, facade
    local ok, why = pcall(assert(loadfile("plugins/start_menu/viewer.lua")))
    assert.is_false(ok)
    has(why, "No start menu settings at menu.yaml")
    assert.is_nil(shell())
  end)

  it("holds keys pressed before the rows are here, in their order", function()
    local app = launch()
    pass(app)
    app:handle("text", "w")
    app:handle("text", "e")
    app:handle("open")
    app:handle("click", 5, 5)
    pass(app)
    assert.equal(0, count("pick"))
    reply(app, "list", view())
    pass(app)
    assert.same({ agent = "codex", choice = { kind = "repo",
      path = "/home/me/dev/website", repo = "/home/me/dev/website" } }, jobs.pick.input)
  end)

  it("opens a numbered row pressed at once, and lets Esc or Ctrl+C leave", function()
    local app = launch()
    pass(app)
    app:handle("text", "2")
    reply(app, "list", view())
    pass(app)
    assert.equal("/home/me/dev/website", jobs.pick.input.choice.path)
    for _, key in ipairs({ "quit", "close" }) do
      app = launch()
      pass(app)
      app:handle(key)
      assert.is_true(app.closed)
      app:shutdown()
      assert.equal(0, count("pick"))
      assert.is_nil(shell())
    end
  end)

  it("tells the shell only once the choice is saved, and only the first choice", function()
    local app = ready(true)
    app:handle("open")
    app:handle("text", "2")
    app:handle("open")
    app:handle("quit")
    pass(app)
    assert.equal(1, count("pick"))
    assert.equal("--auto", jobs.pick.words[5])
    assert.is_nil(app.closed)
    assert.is_nil(shell())
    reply(app, "pick", "/home/me/dev/api\nclaude\nclose\n")
    assert.is_true(app.closed)
    assert.equal("/home/me/dev/api\nclaude\nclose\n", shell())
    app:shutdown()
    assert.equal(1, count("pick"))
  end)

  it("stays open when the choice can't be saved, and opens on the next try", function()
    local app = ready()
    app:handle("open")
    pass(app)
    has(fail(app, "pick", "disk full\n"), "Can't open api: disk full")
    assert.is_nil(app.closed)
    assert.is_nil(shell())
    app:handle("open")
    pass(app)
    assert.equal(2, count("pick"))
    reply(app, "pick", "/home/me/dev/api\n\n")
    assert.is_true(app.closed)
    assert.equal("/home/me/dev/api\n\n", shell())
  end)

  it("says when the result file can't be written", function()
    path = path .. "/missing/choice"
    local app = ready()
    app:handle("open")
    pass(app)
    has(reply(app, "pick", "/home/me/dev/api\n\n"), "the result file can't be written")
    assert.is_nil(app.closed)
  end)

  it("leaves no answer for the shell when the disk is full", function()
    local full = io.open("/dev/full", "w")
    if not full then return pending("needs /dev/full") end
    full:close()
    local app = ready()
    app:handle("open")
    pass(app)
    os.execute("ln -s /dev/full " .. path)
    has(reply(app, "pick", "/home/me/dev/api\n\n"), "Can't open api: the result file can't be written")
    assert.is_nil(app.closed)
    assert.is_nil(shell())
    -- Once there is room, the same choice goes through.
    app:handle("open")
    pass(app)
    reply(app, "pick", "/home/me/dev/api\n\n")
    assert.is_true(app.closed)
    assert.equal("/home/me/dev/api\n\n", shell())
  end)

  it("opens with the agent of the repository, or the one chosen for this time", function()
    local app = ready()
    app:handle("text", "2")
    pass(app)
    assert.equal("codex", jobs.pick.input.agent)
    app = ready()
    app:handle("tab")
    pass(app)
    app:handle("text", "2")
    pass(app)
    assert.equal("codex", jobs.pick.input.agent)
    app = ready()
    app:handle("backtab")
    pass(app)
    app:handle("text", "2")
    pass(app)
    assert.equal("shell", jobs.pick.input.agent)
  end)

  it("remembers a newly chosen agent when it leaves for the shell, and waits for that", function()
    local app = ready()
    app:handle("tab")
    pass(app)
    app:handle("quit")
    assert.is_true(app.closed)
    assert.is_true(app:holds_close())
    has(pass(app), "Saving…")
    assert.same({ agent = "codex" }, jobs.pick.input)
    reply(app, "pick", "")
    assert.is_false(app:holds_close())
    assert.is_true(app.closed)
    app:shutdown()
    assert.equal(1, count("pick"))
    assert.is_nil(shell())
    app = ready()
    app:handle("quit")
    app:shutdown()
    assert.equal(0, count("pick"))
  end)

  it("says when the agent can't be remembered, and then leaves", function()
    local app = ready()
    app:handle("tab")
    app:handle("quit")
    app:holds_close()
    pass(app)
    has(fail(app, "pick", "disk full\n"), "The agent isn't remembered: disk full")
    assert.is_true(app:holds_close())
    assert.falsy(app.closed)
    app:handle("quit")
    assert.is_true(app.closed)
    assert.is_false(app:holds_close())
    app:shutdown()
    assert.equal(1, count("pick"))
    -- Another agent is another try.
    app = ready()
    app:handle("tab")
    app:handle("quit")
    app:holds_close()
    pass(app)
    fail(app, "pick", "disk full\n")
    app:holds_close()
    app:handle("tab")
    app:handle("quit")
    pass(app)
    assert.equal(2, count("pick"))
  end)

  it("remembers the agent when the menu is closed without a key", function()
    local app = ready()
    app:handle("tab")
    app.closed = true
    app:shutdown()
    assert.equal(1, count("pick"))
    assert.same({ agent = "codex" }, jobs.pick.input)
  end)

  it("finishes a choice when the pane goes away", function()
    local app = ready()
    app:handle("open")
    pass(app)
    app:shutdown()
    assert.equal(1, count("pick"))
    assert.equal("waited\n", shell())
  end)

  it("keeps its rows and a chosen agent through a reload", function()
    local app = ready()
    app:handle("tab")
    pass(app)
    local state = app:reload_state()
    app = launch(nil, state)
    has(pass(app), "website")
    assert.equal(1, count("list"))
    app:handle("open")
    pass(app)
    assert.equal("codex", jobs.pick.input.agent)
  end)
end)
