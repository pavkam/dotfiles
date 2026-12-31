-- The Browser address picker with a fake Rex host. A test answers each command
-- itself, so a reply can be late, lost or wrong.
-- Run with: busted (from .config/rex)
local json = require("tests.support.json")
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local SITE = "https://example.org/"
local MOVED = "The pane is on another host now"

describe("Browser", function()
  local saved, clock, jobs, held, reply, pane, splits, focused, detached, installed, known_name

  -- The pane runs a local shell, a local container or an ssh client.
  local function at_local() pane = { process = { foreground = { name = "bash", pid = 1 }, child = { pid = 1 } } } end
  local function at_ssh(name)
    pane = { process = { foreground = { name = "ssh", pid = name == "one" and 7 or 8 }, child = { pid = 1 } },
      argv = "ssh " .. name, host = name }
  end
  local function at_container()
    pane = { process = { foreground = { name = "docker", pid = 9 }, child = { pid = 1 } },
      argv = "docker exec -it web bash" }
  end

  before_each(function()
    saved, clock = { rex = _G.rex, ui = _G.ui, which = getmetatable(ui.here()).which }, math.ceil(os.clock())
    jobs, held, splits, focused, detached, installed = {}, {}, {}, {}, {}, true
    ui.host.reset()
    known_name = "desk"
    ui.here().known_hostname = function() return known_name end
    at_local()
    reply = {
      list = function() return { { url = SITE, pinned = false } } end,
      address = function(job)
        local url = job.stdin:match("^%d+$") and "http://localhost:" .. job.stdin or job.stdin
        return { url = url, this_machine = (url:find("://localhost", 1, true) or url:find("0.0.0.0", 1, true)) ~= nil }
      end,
      add = function() return { { url = SITE } } end,
      pin = function(job) return { { url = job.stdin, pinned = true } } end,
      unpin = function(job) return { { url = job.stdin, pinned = false } } end,
      remove = function() return json.array() end,
      clear = function() return json.array() end,
      listening = function() return { text = "@@ports 0.0.0.0:3000 \n@@ss\nLISTEN 0 5 0.0.0.0:3000 0.0.0.0:* "
        .. "users:((\"node\",pid=9,fd=3))\n" } end,
      tabs = function() return { browsers = { { key = "k", pane = { pane = "target" } } } } end,
      ["new-tab"] = function() return { text = "" } end,
      ["free-port"] = function() return { text = "45001\n" } end,
      forward = function() return { text = "" } end,
      cancel = function() return { text = "" } end,
      external = function() return { text = "" } end,
    }
  end)
  after_each(function()
    _G.rex, _G.ui = saved.rex, saved.ui
  end)

  local function name_of(argv)
    local text = table.concat(argv, " ")
    if argv[1] == "ps" then return "ps" end
    if argv[1] == "id" then return "uid" end
    if text:find("build.py", 1, true) then return "build" end
    if argv[1] == "terminal-browser" then return argv[2] == "ls" and "tabs" or argv[2] end
    if argv[1] == "open" or argv[1] == "xdg-open" then return "external" end
    if argv[1] == "ssh" then
      if argv[2] == "-G" or text:find(" -G ", 1, true) then return "config" end
      for i, word in ipairs(argv) do if word == "-O" then return argv[i + 1] end end
      return text:find("listening", 1, true) and "listening" or "true"
    end
    if argv[3] == "browser" then return argv[4] end
    if argv[3] == "host" then return argv[4] end
    return argv[1]
  end
  local function answer(job)
    local make = reply[job.name]
    local value = make and make(job)
    if job.name == "build" then value = { text = ("a"):rep(64) .. " /dev/null\n" }
    elseif job.name == "ps" then value = { text = pane.argv .. "\n" }
    elseif job.name == "uid" then value = { text = "1000\n" }
    elseif job.name == "config" then value = { text = "hostname " .. pane.host .. "\nuser me\nport 22\n" }
    elseif job.name == "check" then value = { code = 255, err = "No master" }
    elseif value == nil then value = { text = "" } end
    -- The three ways a command ends in Rex: cut off, never started and done.
    if value.lost then
      return { ok = false, code = -1, timed_out = true, signal = "SIGTERM", stdout = "", stderr = "" }
    end
    if value.missing then return nil, "executable file not found in PATH" end
    if value.code then return { ok = false, code = value.code, stdout = "", stderr = value.err or "" } end
    return { ok = true, code = 0, stdout = value.text or json.encode(value), stderr = "" }
  end

  local function launch(args, reload_state)
    local app
    args = args or {}
    args.history_store = args.history_store or "/nonexistent"
    local host = { args = args, json = json, session_id = "s", block_id = "picker", exec = {},
      block = { call = function(_, method)
        if method == "process" then return pane.process end
        if method == "list_dir" then return { status = "ok", path = "/" } end
      end },
      session = { new_split = function(spec) splits[#splits + 1] = spec return {} end,
        set_block_label = function() return {} end,
        focus_block = function(spec) focused[#focused + 1] = spec.block_id return {} end },
      call = function() return {} end }
    function host.exec.start(argv, options)
      options = options or {}
      local job = { argv = argv, name = name_of(argv), stdin = options.stdin }
      if options.detach then detached[#detached + 1] = argv return job end
      function job:running() return self.result == nil and not self.killed end
      function job:kill() self.killed = true end
      function job:wait()
        if not self.result then self:finish() end
        return self.result or nil, self.err
      end
      function job:finish()
        local result, err = answer(self)
        self.result, self.err = result or false, err
      end
      if not held[job.name] then job:finish() end
      jobs[#jobs + 1] = job
      return job
    end
    setmetatable(host.exec, { __call = function(_, argv, options) return host.exec.start(argv, options):wait() end })
    local facade = setmetatable({ reload_state = reload_state }, { __index = ui })
    function facade.plugin_dir() return root .. "/plugins/browser/" end
    function facade.here()
      return { which = function() return installed and "/bin/terminal-browser" or nil end }
    end
    function facade.app(opts)
      opts.host = host
      app = ui.app(opts)
      function app:run(status) self.status = status end
      return app
    end
    _G.rex, _G.ui = host, facade
    assert(loadfile(root .. "/plugins/browser/viewer.lua"))()
    return app
  end

  local function pass(app, times, seconds)
    for _ = 1, times or 40 do
      clock = clock + (seconds or 0.05)
      app:poll_work(clock)
      if app.closed then app:holds_close() end
    end
    return (table.concat((app:frame(110, 26)), "\n"):gsub("\27%[[%d;]*m", ""))
  end
  local function gone(app) return app.closed and not app:holds_close() end
  local function has(text, words) assert(text:find(words, 1, true), "Missing " .. words .. " in\n" .. text) end
  local function lacks(text, words) assert(not text:find(words, 1, true), words .. " in\n" .. text) end
  local function all(name)
    local found = {}
    for _, job in ipairs(jobs) do if job.name == name then found[#found + 1] = job end end
    return found
  end
  local function count(name) return #all(name) end
  local function last(name) local found = all(name) return found[#found] end
  local function release(name)
    held[name] = nil
    for _, job in ipairs(all(name)) do if job:running() then job:finish() end end
  end
  local function enter(app, text)
    if text then app:handle("insert", text) end
    app:handle("open")
  end
  local function started(args)
    local app = launch(args)
    pass(app)
    return app
  end
  local function in_tab(more)
    local args = { target = "target" }
    for name, value in pairs(more or {}) do args[name] = value end
    return args
  end

  describe("open", function()
    it("opens a page beside the picker, saves it and closes", function()
      local app = started()
      enter(app, SITE)
      pass(app)
      assert.is_true(gone(app))
      assert.same({ "terminal-browser", "open", SITE }, splits[1].layout.block.options.command)
      assert.equal(SITE, last("add").stdin)
    end)

    it("never opens a page twice because the history failed", function()
      for _, args in ipairs({ {}, in_tab() }) do
        jobs, splits = {}, {}
        local add = reply.add
        reply.add = function() return { code = 1, err = "disk full" } end
        local app = started(args)
        enter(app, SITE)
        local text = pass(app)
        has(text, "Enter saves it · Page opened, but not saved in the history")
        has(text, "disk full")
        assert.is_nil(app.closed)
        assert.is_false(app:can_reload())
        assert.equal(0, #focused)
        reply.add = add
        app:handle("open")
        pass(app)
        assert.is_true(gone(app))
        assert.equal(2, count("add"))
        assert.equal(1, args.target and count("new-tab") or #splits)
      end
      assert.same({ "target" }, focused)
    end)

    it("opens another address, or the same one again after the field changed", function()
      reply.add = function() return { code = 1, err = "disk full" } end
      local app = started(in_tab())
      enter(app, SITE)
      pass(app)
      app:handle("insert", "other")
      lacks(pass(app), "Enter saves it")
      assert.is_true(app:can_reload())
      app:handle("open")
      pass(app)
      assert.equal(2, count("new-tab"))
      assert.equal(SITE .. "other", last("new-tab").argv[5])
    end)

    it("asks before it repeats an open without an answer", function()
      local app = started(in_tab())
      reply["new-tab"] = function() return { lost = true } end
      enter(app, SITE)
      has(pass(app, 40), "Enter opens it again · No answer from the browser, the page may be open already")
      assert.equal(1, count("new-tab"))
      assert.equal(0, count("add"))
      reply["new-tab"] = function() return { missing = true } end
      app:handle("open")
      local gone_text = pass(app)
      has(gone_text, "not found in PATH")
      lacks(gone_text, "may be open")
      jobs = {}
      app:handle("open")
      pass(app)
      reply["new-tab"] = function() return { code = 1, err = "No such browser" } end
      app:handle("open")
      local text = pass(app)
      has(text, "No such browser")
      lacks(text, "may be open")
      assert.equal(2, count("new-tab"))
    end)

    it("keeps what Enter does in sight in a narrow pane", function()
      local function narrow(app)
        pass(app)
        return (table.concat((app:frame(46, 12)), "\n"):gsub("\27%[[%d;]*m", ""))
      end
      reply["new-tab"] = function() return { lost = true } end
      local app = started(in_tab())
      enter(app, SITE)
      has(narrow(app), "Enter opens it again")
      reply["new-tab"] = function() return { text = "" } end
      reply.add = function() return { code = 1, err = "disk full" } end
      app:handle("open")
      has(narrow(app), "Enter saves it")
    end)

    it("runs one open at a time", function()
      held["new-tab"] = true
      local app = started(in_tab())
      enter(app, SITE)
      pass(app)
      app:handle("open")
      has(pass(app), "Still opening a page")
      release("new-tab")
      pass(app)
      assert.equal(1, count("new-tab"))
      assert.is_true(gone(app))
    end)

    it("opens nothing after Esc, and finishes a page that was asked for", function()
      held.address = true
      local app = started(in_tab())
      enter(app, SITE)
      pass(app)
      app:handle("quit")
      pass(app)
      assert.is_false(gone(app))
      release("address")
      pass(app)
      assert.is_true(gone(app))
      assert.equal(0, count("new-tab"))
      held["new-tab"] = true
      app = started(in_tab())
      enter(app, SITE)
      pass(app)
      app:handle("quit")
      release("new-tab")
      pass(app)
      assert.is_true(gone(app))
      assert.equal(1, count("new-tab"))
      assert.equal(1, count("add"))
    end)

    it("stays open when the history fails after Esc", function()
      held["new-tab"] = true
      reply.add = function() return { code = 1, err = "disk full" } end
      local app = started(in_tab())
      enter(app, SITE)
      pass(app)
      app:handle("quit")
      release("new-tab")
      has(pass(app), "Page opened, but not saved in the history")
      app.notice = nil -- it expires
      has(pass(app), "Enter saves it")
      assert.is_nil(app.closed)
    end)

    it("opens nothing when the pane is closed on the way", function()
      held.address = true
      local app = started(in_tab())
      enter(app, SITE)
      pass(app)
      app:shutdown()
      assert.equal(0, count("new-tab"))
    end)

    it("says what is missing", function()
      installed = false
      local app = started()
      enter(app, SITE)
      has(pass(app), "Install terminal-browser on this machine")
      installed = true
      reply.tabs = function() return { browsers = json.array() } end
      app = started(in_tab())
      enter(app, SITE)
      has(pass(app), "Browser unavailable")
      assert.equal(0, count("new-tab"))
    end)

    it("uses the desktop's browser in the background", function()
      held.external = true
      local app = started()
      local function external()
        for _, action in ipairs(app.actions()) do
          if action.label:find("^External browser") then return action.run() end
        end
      end
      app:handle("down")
      external()
      pass(app)
      assert.equal(1, count("external"))
      assert.is_true(last("external"):running())
      reply.external = function() return { lost = true } end
      release("external")
      has(pass(app), "may be open already")
      reply.external = nil
      release("external")
      external()
      pass(app)
      assert.is_nil(app.closed)
      assert.equal(0, count("add"))
    end)
  end)

  describe("localhost", function()
    local work = { work_block = "work" }
    local function forwarded(place)
      at_ssh(place or "one")
      local app = started(in_tab(work))
      enter(app, "4000")
      return app
    end

    it("opens here only for a pane on this machine", function()
      local app = started(in_tab(work))
      enter(app, "4000")
      pass(app)
      assert.equal("http://localhost:4000", last("new-tab").argv[5])
      assert.equal(0, count("forward"))
    end)

    it("goes through a forward for an ssh pane, which ends with the tab", function()
      local app = forwarded()
      pass(app)
      assert.is_true(gone(app))
      assert.equal("http://localhost:45001", last("new-tab").argv[5])
      assert.equal("http://localhost:4000", last("add").stdin)
      assert.equal(1, #detached)
      local text = table.concat(detached[1], " ")
      has(text, "close-tunnel 45001 ssh")
      has(text, "-O cancel -L 127.0.0.1:45001:127.0.0.1:4000 -- one")
    end)

    it("knows 0.0.0.0 as well, and keeps a forward that a page may use", function()
      at_ssh("one")
      reply["new-tab"] = function() return { lost = true } end
      local app = started(in_tab(work))
      enter(app, "http://0.0.0.0:8000/x?y=1")
      has(pass(app), "the page may be open already")
      assert.equal("http://localhost:45001/x?y=1", last("new-tab").argv[5])
      assert.equal(0, count("cancel"))
      has(table.concat(detached[1], " "), "-L 127.0.0.1:45001:127.0.0.1:8000 -- one")
    end)

    it("is refused in a container, where only an explicit choice opens this machine's", function()
      at_container()
      local app = started(in_tab(work))
      enter(app, "4000")
      has(pass(app), "localhost is on Local › web, which this browser can't reach")
      assert.equal(0, count("new-tab"))
      for _, action in ipairs(app.actions()) do
        if action.label:find("^External browser") then action.run() end
      end
      pass(app)
      assert.equal(0, count("external"))
      for _, action in ipairs(app.actions()) do
        if action.label == "Open on desk" then
          assert.is_true(action.enabled())
          action.run()
        end
      end
      pass(app)
      assert.equal("http://localhost:4000", last("new-tab").argv[5])
    end)

    it("is offered without the name of this machine until that is known", function()
      known_name, held.hostname = nil, true
      reply.hostname = function() return { text = "studio.local\n" } end
      at_container()
      local app = launch(in_tab(work))
      app:frame(110, 26)
      assert.equal(0, count("hostname"))
      local function offers(label)
        for _, action in ipairs(app.actions()) do if action.label == label then return true end end
        return false
      end
      pass(app)
      assert.equal(1, count("hostname"))
      assert.is_true(offers("Open on this machine"))
      assert.is_true(offers("External browser · this machine"))
      has(pass(app), SITE)
      release("hostname")
      pass(app)
      assert.is_true(offers("Open on studio"))
      assert.equal(1, count("hostname"))
    end)

    it("is refused behind another host", function()
      at_ssh("one")
      local app = started(in_tab(work))
      app.where = setmetatable({ via = { { kind = "ssh", label = "two" } } }, { __index = app.where })
      enter(app, "4000")
      has(pass(app), "can't reach")
      assert.equal(0, count("new-tab") + count("forward"))
    end)

    it("opens nothing when the pane has moved, with other addresses unaffected", function()
      held.address = true
      local app = started(in_tab(work))
      enter(app, "4000")
      pass(app, 2)
      at_ssh("one")
      release("address")
      has(pass(app, 4), MOVED)
      assert.equal(0, count("new-tab") + count("forward"))
      app:handle("clear")
      enter(app, SITE)
      pass(app)
      assert.equal(SITE, last("new-tab").argv[5])
    end)

    it("ends the forward on the first host when the pane moves in between", function()
      held.forward = true
      local app = forwarded()
      pass(app)
      at_ssh("two")
      release("forward")
      has(pass(app), MOVED)
      assert.equal(0, count("new-tab"))
      has(table.concat(last("cancel").argv, " "), "-- one")
      assert.equal(0, #detached)
    end)

    it("removes the forward after Esc, and leaves it to the watcher when that fails", function()
      held.forward = true
      local app = forwarded()
      pass(app)
      app:handle("quit")
      release("forward")
      pass(app)
      assert.is_true(gone(app))
      assert.equal(0, count("new-tab") + #detached)
      assert.equal(1, count("cancel"))
      held.forward = true
      reply.cancel = function() return { lost = true } end
      app = forwarded()
      pass(app)
      app:handle("quit")
      release("forward")
      pass(app)
      assert.equal(1, #detached)
    end)

    it("watches a forward without an answer, and never uses an old one", function()
      reply.forward = function() return { lost = true } end
      local app = forwarded()
      has(pass(app), "Can't reach one:4000")
      assert.equal(1, #detached)
      has(table.concat(detached[1], " "), "-- one")
      assert.equal(0, count("new-tab"))
      reply.forward = nil
      reply["free-port"] = function() return { text = "45002\n" } end
      reply["new-tab"] = function() return { code = 1, err = "No such browser" } end
      app:handle("open")
      pass(app)
      reply["free-port"] = function() return { text = "45003\n" } end
      app:handle("open")
      pass(app)
      assert.equal("http://localhost:45003", last("new-tab").argv[5])
      assert.equal(2, count("cancel"))
    end)

    it("does not open again on another host after the history failed", function()
      reply.add = function() return { code = 1, err = "disk full" } end
      local app = forwarded()
      has(pass(app), "Enter saves it")
      at_ssh("two")
      lacks(pass(app, 40, 0.5), "Enter saves it")
      app:handle("open")
      pass(app)
      assert.equal(2, count("new-tab"))
    end)

    it("waits for the host with an address given at the start", function()
      at_ssh("one")
      local app = launch(in_tab{ work_block = "work", url = "4000" })
      assert.equal(0, count("address"))
      assert.is_false(app:can_reload())
      pass(app, 20)
      assert.equal("http://localhost:45001", last("new-tab").argv[5])
      -- Typing drops it.
      jobs = {}
      app = launch(in_tab{ work_block = "work", url = "4000" })
      app:handle("insert", "x")
      pass(app, 20)
      assert.equal(0, count("address") + count("new-tab"))
      -- A reload does not open it again.
      jobs = {}
      app = launch(in_tab{ work_block = "work", url = SITE }, {})
      pass(app, 20)
      assert.equal(0, count("address"))
    end)

    it("is refused while the host is unknown or gone", function()
      held.ps = true
      at_ssh("one")
      local app = launch(in_tab(work))
      pass(app, 2)
      enter(app, "4000")
      lacks(pass(app, 1), "on Finding host")
      has(pass(app), "Still looking for the work pane's host")
      pane = {}
      app = started(in_tab(work))
      has(pass(app), "The work pane is gone")
      enter(app, "4000")
      has(pass(app), "The work pane is gone")
      assert.equal(0, count("new-tab"))
    end)
  end)

  describe("history", function()
    it("sends the wanted pin, also twice in a row", function()
      held.pin, held.unpin = true, true
      local app = started()
      app:handle("down")
      app:handle("down")
      assert.equal(SITE, app:selection_value())
      app:handle("pin")
      app:handle("pin")
      pass(app)
      release("pin")
      pass(app)
      assert.equal(1, count("pin"))
      assert.equal(1, count("unpin"))
      assert.equal(SITE, last("unpin").stdin)
      release("unpin")
      reply.list = function() return { { url = SITE, pinned = true } } end
      reply.pin = function() return { lost = true } end
      pass(app)
      reply.list = function() return { { url = SITE, pinned = false } } end
      app:handle("refresh")
      pass(app)
      app:handle("pin")
      has(pass(app), "History unavailable")
      app:handle("pin")
      pass(app)
      assert.equal(3, count("pin"))
      assert.equal(1, count("unpin"))
    end)

    it("never calls the history empty before it was read", function()
      held.list = true
      reply.list = function() return { code = 1, err = "database is locked" } end
      local app = started()
      local text = pass(app)
      has(text, "Loading…")
      has(text, "3000   node") -- the listeners are there already
      lacks(text, "No recent addresses")
      release("list")
      text = pass(app)
      has(text, "History unavailable")
      has(text, "database is locked")
      lacks(text, "No recent addresses")
      reply.list = function() return json.array() end
      app:handle("refresh")
      has(pass(app), "No recent addresses")
    end)

    it("reads the history again by itself after a failure, and rests once it has it", function()
      reply.list = function() return { code = 1, err = "database is locked" } end
      local app = started()
      has(pass(app), "History unavailable")
      local failed = count("list")
      reply.list = function() return { { url = SITE, pinned = false } } end
      local text = pass(app, 30, 0.6)
      has(text, "example.org")
      lacks(text, "database is locked")
      local read = count("list")
      assert.is_true(read > failed)
      reply.list = function() return { code = 1, err = "database is locked" } end
      pass(app, 60, 1)
      assert.equal(read, count("list")) -- the file didn't change
      app:handle("refresh")
      text = pass(app)
      has(text, "example.org") -- known pages stay
      has(text, "database is locked")
      reply.list = function() return { { url = "https://other.example/", pinned = false } } end
      has(pass(app, 30, 0.6), "other.example")
    end)

    describe("written by another pane", function()
      local store, writes, urls

      -- The change counter of SQLite, and what a read finds.
      local function write(...)
        writes, urls = writes + 1, { ... }
        local out = assert(io.open(store, "wb"))
        out:write(("S"):rep(24), string.char(0, 0, 0, writes), ("x"):rep(72))
        out:close()
      end
      local function watch(app)
        app.auto_refresh.run(app)
        return pass(app)
      end

      before_each(function()
        store, writes = os.tmpname(), 0
        write(SITE)
        reply.list = function()
          local items = {}
          for i, url in ipairs(urls) do items[i] = { url = url, pinned = false } end
          return items
        end
      end)
      after_each(function() os.remove(store) end)

      it("shows a write between the first read and the first check", function()
        held.list = true
        local app = launch{ history_store = store }
        pass(app)
        last("list"):finish() -- has its rows, and is not taken yet
        write("https://late.example/", SITE)
        lacks(pass(app), "late.example")
        held.list = nil
        has(watch(app), "late.example")
        local read = count("list")
        for _ = 1, 5 do watch(app) end
        assert.equal(read, count("list")) -- nothing else was written
      end)

      it("shows a write that follows a change made here", function()
        local app = started{ history_store = store }
        reply.pin = function(job)
          write(SITE)
          local answered = { { url = job.stdin, pinned = true } }
          write("https://late.example/", SITE)
          return answered
        end
        app:handle("down")
        app:handle("down")
        app:handle("pin")
        has(pass(app), "late.example")
        write("https://later.example/", SITE)
        has(watch(app), "later.example")
        local read = count("list")
        for _ = 1, 5 do watch(app) end
        assert.equal(read, count("list"))
      end)

      it("waits for the retry while the history cannot be read", function()
        reply.list = function() return { code = 1, err = "database is locked" } end
        local app = started{ history_store = store }
        local read = count("list")
        for _ = 1, 5 do app.auto_refresh.run(app) end
        pass(app, 1)
        assert.equal(read, count("list"))
      end)
    end)

    it("searches the whole history, and never shows an answer that comes late", function()
      held.search = true
      reply.search = function(job) return { items = { { url = "https://" .. job.stdin .. ".example/" } } } end
      local app = started()
      app:handle("down")
      app:handle("text", "/")
      app:handle("insert", "one")
      pass(app)
      local old = last("search")
      assert.equal("one", old.stdin)
      app:handle("clear")
      app:handle("insert", "two")
      assert.is_true(old.killed)
      pass(app)
      assert.equal(2, count("search"))
      last("search"):finish()
      local text = pass(app)
      has(text, "two.example")
      lacks(text, "one.example")
      reply.search = function() return { code = 1, err = "database is locked" } end
      app:handle("refresh")
      pass(app)
      last("search"):finish()
      text = pass(app)
      has(text, "two.example")
      has(text, "database is locked")
    end)

    it("says when the address was removed elsewhere", function()
      local app = started()
      app:handle("down")
      app:handle("down")
      reply.pin = function() return { { url = "https://other.example/" } } end
      reply.list = reply.pin
      app:handle("pin")
      local text = pass(app)
      has(text, "no longer in the history")
      has(text, "other.example")
      lacks(text, SITE)
    end)

    it("keeps the rows when a read or a write fails, and recovers", function()
      local app = started()
      reply.list = function() return { code = 1, err = "database is locked" } end
      app:handle("refresh")
      local text = pass(app)
      has(text, SITE)
      has(text, "database is locked")
      reply.remove = function() return { code = 1, err = "disk full" } end
      app:handle("down")
      app:handle("down")
      app:handle("remove")
      text = pass(app)
      has(text, SITE)
      has(text, "disk full")
      reply.list = function() return { { url = SITE }, { url = "https://new.example/" } } end
      app:handle("refresh")
      text = pass(app)
      has(text, "new.example")
      lacks(text, "locked")
    end)
  end)

  describe("listeners", function()
    it("shows a failure, keeps the rows and recovers", function()
      local app = started()
      has(pass(app), "3000   node")
      reply.listening = function() return { code = 1, err = "ss: Cannot open netlink socket" } end
      app:handle("refresh")
      local text = pass(app)
      has(text, "Can't read listeners")
      has(text, "3000   node")
      reply.listening = function() return { text = "@@ports \n@@ss\n\n" } end
      app:handle("refresh")
      text = pass(app)
      lacks(text, "Can't read listeners")
      lacks(text, "3000   node")
    end)

    it("shows a failure without any earlier rows", function()
      reply.listening = function() return { code = 1, err = "ss or lsof is not installed" } end
      has(pass(started()), "Can't read listeners")
    end)

    it("names a problem on this side instead of a silent host", function()
      at_ssh("one")
      local broken = stub(require("dot.backend"), "blob",
        function() return nil, "Cannot build the Rex backend: no space left" end)
      finally(function() broken:revert() end)
      local text = pass(started({ work_block = "work" }))
      has(text, "Can't read listeners · Cannot build the Rex backend: no space left")
    end)

    it("asks for the owners again only when the sockets changed, on Ctrl+R or on another host", function()
      at_ssh("one")
      local app = started({ work_block = "work" })
      local listing = reply.listening
      has(pass(app), "3000   node")
      local function known() return table.concat(last("listening").argv, " "):find("0.0.0.0:3000", 1, true) ~= nil end
      assert.is_false(known())
      reply.listening = function() return { text = "@@same\n" } end
      local asked = count("listening")
      has(pass(app, 24, 0.5), "3000   node")
      assert.is_true(count("listening") > asked and known())
      reply.listening = listing
      app:handle("refresh")
      pass(app)
      assert.is_false(known())
      held.listening = true
      at_ssh("two")
      lacks(pass(app, 8, 1), "3000   node")
      assert.is_false(known())
      reply.listening = function() return { text = "@@same\n" } end
      release("listening")
      lacks(pass(app, 8, 0.2), "3000   node")
    end)
  end)
end)
