-- Activity with a host that answers later: nothing may run in the input loop.
-- Run with: busted (from .config/rex)
local json = require("tests.support.json")
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."

describe("Activity", function()
  local ui, backend, host, jobs, block, old_rex, clock, replies, current, system
  local shell = { foreground = { pid = 100, name = "zsh" } }
  local away = { foreground = { pid = 900, name = "ssh" } }
  local started = "Mon Feb  1 01:02:03 2021"
  local pass = ("100 1 2.1 4096 501 S 00:01 @ root\n110 100 9.0 4096 501 S 00:01 @ python3\n"):gsub("@", started)
    .. "\n@@args\n\n@@files\n\n@@metrics\n\n@@root\n100\n@@uid\n501\n"

  local function step(argv)
    local line = table.concat(argv, " ")
    if line:find("build.py", 1, true) then return "build" end
    if argv[1] == "ssh" and argv[2] == "-G" then return "config" end
    if line:find("-O check", 1, true) then return "master" end
    if line:find("client-port", 1, true) then return "port" end
    if argv[1] == "id" or argv[1] == "uname" then return argv[1] end
    if argv[1] == "/usr/bin/nettop" then return "nettop" end
    if line:find("'%-%-install'$") then return "install" end
    if argv[1] == "rex" then return "forwards" end
    local far = argv[1] == "ssh" and "far " or "near "
    for _, name in ipairs({ "sample", "pass", "ports" }) do
      if line:find("activity'? '?" .. name) then return far .. name end
    end
    return line
  end

  local function launch(args, tab)
    local source = assert(io.open(root .. "/plugins/activity/viewer.lua")):read("*a")
    local facade = setmetatable({}, { __index = ui })
    function facade.preferences(plugin)
      local prefs = ui.preferences(plugin, false)
      if args.paused then prefs:set("sampling", false) end
      return prefs
    end
    function facade.plugin_dir() return root .. "/plugins/activity/" end
    function facade.app(opts)
      opts.host = host
      local page = ui.app(opts)
      function page:run(_, active)
        current = active or function() return self end
      end
      return page
    end
    args.icons, args.interval = false, 2
    host.args, host.session_id, host.block_id = args, "session:test", "viewer"
    assert((loadstring or load)("local ui, rex, io = ...\n" .. source, "@viewer.lua"))(facade, host, io)
    for _ = 1, ({ Processes = 1, Ports = 2 })[tab] or 0 do current():handle("tab") end
    return current()
  end

  -- What was started since the last look.
  local seen
  local function fresh()
    local out = {}
    for i = seen + 1, #jobs do out[#out + 1] = jobs[i].step end
    seen = #jobs
    return table.concat(out, ", ")
  end
  local function has(name)
    for _, job in ipairs(jobs) do if job.step == name then return job end end
  end
  -- One second of the run loop. Every job that runs is answered first, but for
  -- the steps in waiting.
  local waiting
  local function turn(page)
    for _, job in ipairs(jobs) do
      if not job.result and not job.killed and not job.held and not waiting[job.step] then
        local reply = replies[job.step]
        assert(reply, "No reply for " .. job.step)
        job.result = type(reply) == "table" and reply or { ok = true, code = 0, stdout = reply, stderr = "" }
      end
    end
    clock = clock + 1
    page:poll_work(clock)
    if page.on_tick then page:on_tick(os.time()) end
  end
  local function plain(page, w, h)
    local rows, out = page:frame(w or 100, h or 30), {}
    for i = 1, h or 30 do out[i] = (rows[i] or ""):gsub("\27%[[%d;]*m", "") end
    return table.concat(out, "\n")
  end

  before_each(function()
    old_rex, jobs, seen, clock, block, system = rawget(_G, "rex"), {}, 0, 100, shell, "Linux"
    waiting = {}
    package.loaded["dot.backend"] = nil
    backend = require("dot.backend")
    backend.locate = function() return root .. "/backend" end
    ui = dofile(root .. "/lib/ui.lua")
    ui.pane_hidden = function() return false end
    ui.here = function() return { known_sysname = function() return system end } end
    ui.host.mux_dir = function() return "/tmp/mux" end
    ui.host.read_argv = function() return { "ssh", "rigbox" } end
    local forwards = "{\"forwards\":[]}"
    replies = { build = ("a"):rep(64) .. " /dev/null\n", config = "user me\nhostname rigbox\nport 22\n",
      master = "", port = "4242\n", id = "501\n", forwards = forwards }
    for _, side in ipairs({ "near ", "far " }) do
      replies[side .. "sample"], replies[side .. "pass"] = "@@unsupported\nFixture\n", pass
      replies[side .. "ports"] = "@@ss\n@@forwards\n" .. forwards .. "\n"
    end
    host = { json = json, session = {} }
    host.block = { call = function(_, method) return method == "process" and block or nil end }
    host.exec = setmetatable({ start = function(argv, options)
      local job = { argv = argv, options = options, step = step(argv) }
      function job:running() return not self.result and not self.killed end
      function job:wait() return self.result end
      function job:kill() self.killed = true end
      jobs[#jobs + 1] = job
      return job
    end }, { __call = function(_, argv)
      error("This holds up the viewer: " .. step(argv), 2)
    end })
    _G.rex = host
    ui.host.reset()
  end)
  after_each(function()
    _G.rex = old_rex
    package.loaded["dot.backend"] = nil
  end)

  describe("the system", function()
    local function tabs(page) return (plain(page, 140, 30):match("^[^\n]*")) end

    it("costs no command where a file names it", function()
      for name, cycles in pairs({ Linux = false, Darwin = true }) do
        system = name
        local page = launch({ source_block = "work" })
        assert.is_truthy(tabs(page):find("Overview", 1, true))
        assert.equal(cycles, tabs(page):find("Cycles", 1, true) ~= nil)
        for _ = 1, 4 do turn(page) end
        assert.is_nil(has("uname"))
      end
    end)

    it("is asked in the background elsewhere, and the tab in use stays", function()
      system, replies.uname = nil, "Linux\n"
      local page = launch({ source_block = "work" })
      assert.is_nil(tabs(page):find("Overview", 1, true))
      assert.is_truthy(tabs(page):find("Processes", 1, true))
      assert.is_truthy(tabs(page):find("Ports", 1, true))
      for _ = 1, 6 do turn(page) end
      assert.is_truthy(tabs(page):find("Overview", 1, true))
      assert.is_nil(tabs(page):find("Cycles", 1, true))
      assert.is_truthy(plain(page):find("python3", 1, true), "Still the Processes tab")
      assert.equal(page, current())
      local asked = 0
      for _, job in ipairs(jobs) do if job.step == "uname" then asked = asked + 1 end end
      assert.equal(1, asked)
      page:handle("backtab")
      replies["near sample"] = "@@unsupported\nFixture\n"
      assert.is_not.equal(page, current())
      assert.is_truthy(tabs(current()):find("Overview", 1, true))
      assert.is_nil(plain(current(), 140, 30):find("Cycles", 1, true), "Linux has no cycle counters")
    end)

    it("leaves Processes and Ports where nothing else works or no answer comes", function()
      for _, reply in ipairs({ "FreeBSD\n", { ok = false, code = 1, stdout = "", stderr = "no uname" } }) do
        system, replies.uname, jobs = nil, reply, {}
        local page = launch({ source_block = "work" })
        for _ = 1, 6 do turn(page) end
        assert.is_nil(tabs(page):find("Overview", 1, true))
        assert.is_truthy(plain(page):find("python3", 1, true))
        page:handle("tab")
        for _ = 1, 3 do turn(current()) end
        assert.is_truthy(tabs(current()):find("Ports", 1, true))
      end
    end)
  end)

  -- Every text that a page can still reach, but for what the fake host keeps.
  local function holds(page, canary)
    local seen_values = { [host] = true, [jobs] = true, [replies] = true, [_G] = true, [package.loaded] = true }
    local function walk(value)
      if type(value) == "string" then return value:find(canary, 1, true) ~= nil end
      if type(value) ~= "table" and type(value) ~= "function" and type(value) ~= "thread" or seen_values[value] then
        return false
      end
      seen_values[value] = true
      if type(value) == "function" then
        for i = 1, 250 do
          local name, inner = debug.getupvalue(value, i)
          if not name then break end
          if walk(inner) then return true end
        end
        return false
      end
      if type(value) == "table" then
        for k, v in next, value do if walk(k) or walk(v) then return true end end
        return walk(debug.getmetatable(value))
      end
      return false
    end
    return walk(page)
  end

  describe("a first read", function()
    local claims = { "No items", "No listening ports", "No active interface traffic", "No threshold crossings",
      "No readings", "No visible remote connections" }
    local function open(tab)
      launch({ source_block = "work" })
      for _ = 1, tab do current():handle("tab") end
      return current()
    end
    -- The first frame, then a read that takes its time.
    local function check(tab, text)
      local page = open(tab)
      for _ = 1, 7 do
        local shown = plain(page, 100, 44)
        for _, claim in ipairs(claims) do assert.is_nil(shown:find(claim, 1, true), claim) end
        assert.is_truthy(shown:find(text, 1, true), text)
        turn(page)
      end
    end

    it("never says that there is nothing while it runs", function()
      for _, side in ipairs({ "near ", "far " }) do
        for _, step_name in ipairs({ "pass", "sample", "ports" }) do waiting[side .. step_name] = true end
      end
      for tab, text in pairs({ [0] = "Waiting for the first sample", [2] = "Loading…", [3] = "Measuring…",
        [4] = "Measuring…", [5] = "Measuring…", [6] = "Waiting for the first sample", [7] = "Measuring…" }) do
        check(tab, text)
      end
      local page = launch({ source_block = "work" }, "Processes")
      turn(page)
      assert.is_truthy(plain(page):find("Reading processes…", 1, true))
      assert.is_nil(plain(page):find("No items", 1, true))
      waiting = {}
      for _ = 1, 3 do turn(page) end
      assert.is_truthy(plain(page):find("python3", 1, true))
      assert.is_nil(plain(page):find("Reading", 1, true))
      -- Another scope is another first read.
      waiting["near pass"] = true
      page:handle("toggle_all")
      turn(page)
      assert.is_truthy(plain(page):find("Reading processes…", 1, true))
    end)

    it("names the other machine", function()
      block, waiting["far pass"] = away, true
      local page = launch({ source_block = "work" }, "Processes")
      for _ = 1, 8 do turn(page) end
      assert.is_truthy(plain(page):find("Reading rigbox…", 1, true))
    end)

    it("that failed leaves no card measuring", function()
      block = away
      replies["far sample"] = { ok = false, code = 255, stdout = "", stderr = "Permission denied (publickey)." }
      for tab = 3, 7 do
        local page = open(tab)
        for _ = 1, 12 do turn(page) end
        local shown = plain(page, 100, 44)
        assert.is_truthy(shown:find("No readings", 1, true), "Tab " .. tab)
        assert.is_nil(shown:find("Measuring…", 1, true) or shown:find("No active", 1, true)
          or shown:find("No threshold", 1, true), "Tab " .. tab)
      end
    end)
  end)

  describe("a command line", function()
    -- What the Processes tab cleans for display, by the words of the last process.
    local cleaned
    local function answer(args, start)
      local text = pass:gsub("@@args\n", function() return "@@args\n110 " .. started .. " " .. args .. "\n" end)
      -- Another start time is another process with the same PID.
      if start then text = text:gsub("(\n110 [^\n]-)" .. started, "%1" .. start) end
      replies["near pass"] = text
    end
    local function open(args)
      answer(args)
      local clean = ui.text
      cleaned = 0
      function ui.text(value, ...)
        if tostring(value):find("server.py", 1, true) then cleaned = cleaned + 1 end
        return clean(value, ...)
      end
      local page = launch({ source_block = "work" }, "Processes")
      for _ = 1, 3 do turn(page) end
      return page
    end
    -- Another pass has answered.
    local function again(page)
      local passes = 0
      for _, job in ipairs(jobs) do if job.step == "near pass" then passes = passes + 1 end end
      page:refresh("manual")
      for _ = 1, 3 do turn(page) end
      local now = 0
      for _, job in ipairs(jobs) do if job.step == "near pass" then now = now + 1 end end
      assert.is_true(now > passes)
    end

    it("is searched as it is shown, without what is hidden", function()
      local page = open("/usr/bin/python3 server.py --token hidden-value")
      local function matches(text)
        page:handle("text", "/")
        page:handle("insert", text)
        turn(page)
        local value = page:selected_value()
        page:handle("quit")
        return value
      end
      assert.equal("110", matches("server.py --token"))
      assert.is_nil(matches("hidden-value"))
    end)

    it("is cleaned once while it stays the same, and shown anew when it changes", function()
      local page = open("/usr/bin/python3 server.py --port 3000")
      assert.is_truthy(plain(page, 140):find("server.py --port 3000", 1, true))
      local first = cleaned
      assert.is_true(first > 0)
      again(page)
      assert.equal(first, cleaned)
      assert.is_truthy(plain(page, 140):find("server.py --port 3000", 1, true))
      answer("/usr/bin/python3 server.py --port 4000")
      again(page)
      assert.is_true(cleaned > first)
      assert.is_truthy(plain(page, 140):find("server.py --port 4000", 1, true))
    end)

    it("hides a secret in every pass and is not kept", function()
      local options = { "--token", "--db-password", "--api_key", "--KEY", "Bearer", "--my-secret", "--cookie" }
      for _, option in ipairs(options) do
        jobs, seen = {}, 0
        local page = open("/usr/bin/python3 server.py " .. option .. " hidden-value")
        for _ = 1, 2 do
          local shown = plain(page, 140)
          assert.is_truthy(shown:find("server.py " .. option .. " …", 1, true), option)
          assert.is_nil(shown:find("hidden-value", 1, true), option)
          assert.is_false(holds(page, "hidden-value"), option)
          local before = cleaned
          again(page)
          assert.is_true(cleaned > before, "Not kept: " .. option)
        end
      end
      local page = open("/usr/bin/python3 server.py https://me:hidden-value@host/x --monkey 1 --tokens 2 --nation 3")
      for _ = 1, 2 do
        assert.is_truthy(plain(page, 160):find("https://…@host/x --monkey 1 --tokens 2 --nation 3", 1, true))
        local before = cleaned
        again(page)
        assert.is_true(cleaned > before)
      end
    end)

    it("belongs to its process, also when the PID is used again", function()
      local page = open("/usr/bin/python3 server.py --port 3000")
      answer("/usr/bin/python3 server.py --token hidden-value")
      again(page)
      local shown = plain(page, 140)
      assert.is_truthy(shown:find("server.py --token …", 1, true), "Changed arguments of the same process")
      assert.is_nil(shown:find("hidden-value", 1, true) or shown:find("3000", 1, true))
      answer("/usr/bin/python3 server.py --port 3000", "Tue Feb  2 01:02:03 2021")
      again(page)
      shown = plain(page, 140)
      assert.is_truthy(shown:find("server.py --port 3000", 1, true), "A new process with this PID")
      assert.is_nil(shown:find("--token", 1, true))
    end)
  end)

  it("samples the pane's machine, and nothing before it is known", function()
    block = away
    local page = launch({ source_block = "work" })
    turn(page)
    assert.equal("config", fresh():match("^[^,]+"))
    for _ = 1, 12 do turn(page) end
    assert.is_truthy(has("far sample"))
    assert.is_nil(has("near sample"), "This machine is never sampled for a remote pane")
  end)

  it("names the machine and the reason when it cannot be reached", function()
    block = away
    replies["far sample"] = { ok = false, code = 255, stdout = "", stderr = "Permission denied (publickey)." }
    local page = launch({ source_block = "work" })
    for _ = 1, 12 do turn(page) end
    assert.is_truthy(plain(page):find("rigbox: Sign in with ssh", 1, true))
    replies["far sample"] = { ok = false, code = 1, stdout = "", stderr = "no /proc" }
    page:refresh("manual")
    for _ = 1, 3 do turn(page) end
    assert.is_truthy(plain(page):find("rigbox: no /proc", 1, true), "A reason nobody knows is shown as it came")
  end)

  it("keeps a details pane on the machine of its process", function()
    block = away
    local page = launch({ source_block = "work", detail_pid = 110, host_id = "ssh:me@rigbox" })
    assert.equal("pending", page.where.kind)
    for _ = 1, 14 do turn(page) end
    assert.equal("ssh:me@rigbox", page.where.id)
    assert.is_truthy(has("far pass"))
    assert.is_nil(has("near pass"))
    assert.is_true(ui.host.ready(page))
  end)

  it("reads nothing in a details pane when the work pane has moved", function()
    local page = launch({ source_block = "work", detail_pid = 110, host_id = "ssh:me@rigbox" })
    for _ = 1, 8 do turn(page) end
    assert.is_nil(has("near pass") or has("far pass") or has("near sample"))
    assert.is_truthy(plain(page):find("Process host changed", 1, true))
    assert.is_false(ui.host.ready(page))
  end)

  it("scans the ports of the pane's machine only", function()
    block = away
    local page = launch({ source_block = "work" }, "Ports")
    for _ = 1, 14 do turn(page) end
    assert.is_truthy(has("far ports"))
    assert.is_nil(has("near ports"))
  end)

  it("installs the backend again when the far cache was cleaned", function()
    block = away
    local page = launch({ source_block = "work" }, "Processes")
    for _ = 1, 14 do turn(page) end
    replies["far pass"] = { ok = false, code = 75, stdout = "", stderr = "rex-backend-missing\n" }
    replies.install = { ok = false, code = 1, stdout = "", stderr = "No space left" }
    page:refresh("manual")
    for _ = 1, 4 do turn(page) end
    assert.is_truthy(has("install"))
  end)

  it("says that Processes still looks for the host", function()
    assert.is_truthy(plain(launch({ source_block = "work" }, "Processes")):find("Finding the host…", 1, true))
  end)

  it("reads the tree once the host is known", function()
    block = away
    local page = launch({ source_block = "work" }, "Processes")
    assert.equal("pending", page.where.kind)
    assert.is_falsy(ui.host.ready(page))
    plain(page)
    for _ = 1, 14 do turn(page) end
    assert.is_nil(has("near pass"), "The local tree is never read for a remote pane")
    assert.is_truthy(has("far pass"))
    assert.is_truthy(plain(page):find("python3", 1, true))
    assert.is_true(ui.host.ready(page))
  end)

  it("ends a search when the pane moves, and starts one typed too early", function()
    local page = launch({ source_block = "work" }, "Processes")
    assert.equal("pending", page.where.kind)
    page:handle("text", "/")
    page:handle("insert", "python")
    page:poll_source(assert(page.source.due))
    for _ = 1, 8 do
      turn(page)
      page:poll_source(clock)
    end
    assert.equal("110", page:selected_value())
    block = away
    for _ = 1, 14 do turn(page) end
    assert.is_nil(page.source)
  end)

  local function count(name)
    local n = 0
    for _, job in ipairs(jobs) do if job.step == name then n = n + 1 end end
    return n
  end
  local function last(name)
    for i = #jobs, 1, -1 do if jobs[i].step == name then return jobs[i] end end
  end

  describe("the samples", function()
    local function linux(model)
      return table.concat({ "@@linux", "cpus 1", "tick 100", "page 4096", "host box 6.8.0", "model " .. model,
        "@@lstat", "cpu 400 0 10 200 0 0 0 0", "cpu0 400 0 10 200 0 0 0 0", "procs_running 1", "btime 1700000000",
        "@@meminfo", "MemTotal: 16000000 kB", "MemFree: 4000000 kB", "MemAvailable: 9000000 kB",
        "@@vmstat", "pgmajfault 1", "pgfault 1", "@@loadavg", "1.50 1.00 0.50 2/100 123", "@@netdev",
        "@@diskstats", "sda 1 1", "@@pstat", "100 1 50 1 10 1000 builder", "@@lconn", "" }, "\n")
    end
    local mac = table.concat({ "@@sysctl", "17179869184", "8", "{ sec = 1796914609, usec = 1 }", "Apple M1",
      "vm.swapusage: total = 8192.00M  used = 1024.00M  free = 1024.00M", "vm.loadavg: { 2.50 2.00 1.50 }",
      "@@vm", "Mach Virtual Memory Statistics: (page size of 16384 bytes)", "Pages free: 6348.",
      "@@net", "@@disk", "@@ps", "@@conn", "@@top", "Processes: 1 total, 1 running, 0 sleeping, 4 threads",
      "CPU usage: 30.0% user, 10.0% sys, 60.0% idle", "PID PPID %CPU MEM CYCLES INSTRS COMMAND",
      "501 1 0.0 1200M 0 0 node", "Processes: 1 total, 1 running, 0 sleeping, 4 threads",
      "CPU usage: 55.5% user, 30.0% sys, 14.5% idle", "PID PPID %CPU MEM CYCLES INSTRS COMMAND",
      "501 1 88.0 1200M 3000 6000 node", "" }, "\n")

    it("come every interval, less often without input and rarely while hidden", function()
      replies["near sample"] = linux("Test CPU")
      local page = launch({ source_block = "work" })
      for _ = 1, 4 do turn(page) end
      assert.is_truthy(plain(page, 140, 40):find("Test CPU", 1, true))
      -- Each answer takes one turn here, so a round every 2 s comes every third.
      local before = count("near sample")
      for _ = 1, 9 do turn(page) end
      assert.equal(3, count("near sample") - before)
      for _ = 1, 10 do turn(page) end
      before = count("near sample")
      for _ = 1, 22 do turn(page) end
      assert.equal(2, count("near sample") - before)
      ui.pane_hidden = function() return true end
      for _ = 1, 12 do turn(page) end
      before = count("near sample")
      for _ = 1, 28 do turn(page) end
      assert.is_true(count("near sample") - before <= 1)
    end)

    it("keep no secret from the command lines of a wide pane", function()
      -- Addresses that the length limit cut off.
      local function cut(pid, address)
        return ("    %d alex     "):format(pid) .. ("x"):rep(200 - 17 - #address - 1) .. " " .. address
      end
      local function round(port)
        return linux("Test CPU") .. table.concat({ "@@pargs",
          "    100 alex     /bin/builder --port " .. port .. " --token canary-token --later canary-later",
          "    101 alex     /bin/fetch https://me:canary-login@host/x",
          "canary-orphan", "@@canary", "canary-section",
          cut(102, "https://me:canary-cut"), cut(103, "https://me@corp.test:canary-cut"),
          cut(104, "https://me:p@canary-cut"), "" }, "\n")
      end
      local function clean(page, port)
        local shown = plain(page, 180, 40)
        assert.is_truthy(shown:find("builder --port " .. port .. " --token …", 1, true), port)
        assert.is_nil(shown:find("canary", 1, true))
        local kept = "@@pargs\n    100 alex     /bin/builder --port " .. port
        assert.is_true(holds(page, kept), "The kept round is searched")
        assert.is_false(holds(page, "canary"))
      end
      replies["near sample"] = round(1)
      local page = launch({ source_block = "work" })
      plain(page, 180, 40)
      for _ = 1, 4 do turn(page) end
      clean(page, 1)
      -- A round that broke off, before and after a good one.
      replies["near sample"] = { ok = false, code = 1, stdout = round(2), stderr = "broke off" }
      page:refresh("manual")
      for _ = 1, 3 do turn(page) end
      assert.is_true(holds(page, "broke off"))
      assert.is_false(holds(page, "canary"))
      page:handle("pause")
      replies["near sample"] = round(3)
      page:refresh("manual")
      for _ = 1, 4 do turn(page) end
      clean(page, 3)
      for _ = 1, 9 do turn(page) end
      clean(page, 3)
    end)

    it("wait for a request while paused", function()
      replies["near sample"] = linux("Test CPU")
      local page = launch({ source_block = "work" })
      for _ = 1, 3 do turn(page) end
      page:handle("pause")
      for _ = 1, 3 do turn(page) end
      local before = count("near sample")
      for _ = 1, 9 do turn(page) end
      assert.equal(before, count("near sample"))
      page:refresh("manual")
      for _ = 1, 9 do turn(page) end
      assert.equal(before + 1, count("near sample"), "One round for one request")
      page:handle("tab")
      for _ = 1, 8 do turn(current()) end
      current():handle("backtab")
      assert.equal(page, current())
      for _ = 1, 3 do turn(page) end
      assert.equal(before + 1, count("near sample"), "Coming back is no request")
      page:handle("pause")
      for _ = 1, 4 do turn(page) end
      assert.is_true(count("near sample") > before + 1)
    end)

    it("are read on every request while paused, also right after a failure", function()
      replies["near sample"] = { ok = false, code = 1, stdout = "", stderr = "no /proc" }
      local page = launch({ source_block = "work", paused = true })
      for _ = 1, 3 do turn(page) end
      for i = 1, 3 do
        page:refresh("manual")
        for _ = 1, 2 do turn(page) end
        assert.equal(i, count("near sample"))
      end
    end)

    it("show their first round as work on Linux too", function()
      replies["near sample"] = linux("Test CPU")
      local page = launch({ source_block = "work" })
      local start = host.exec.start
      host.exec.start = function(argv, options)
        local job = start(argv, options)
        job.held = job.step == "near sample"
        return job
      end
      for _ = 1, 3 do turn(page) end
      assert.is_true(page:working(clock + 1))
      for _, job in ipairs(jobs) do job.held = nil end
      turn(page) turn(page)
      assert.is_false(page:working(clock + 1))
    end)

    it("do not start in a pane that opens paused", function()
      replies["near sample"] = linux("Test CPU")
      local page = launch({ source_block = "work", paused = true })
      for _ = 1, 8 do turn(page) end
      assert.equal(0, count("near sample"))
      page:handle("pause")
      for _ = 1, 3 do turn(page) end
      assert.is_true(count("near sample") > 0)
    end)

    it("leave the screen when their machine stops answering or the pane moves", function()
      replies["near sample"], replies["far sample"] = linux("Near CPU"), linux("Far CPU")
      block = away
      local page = launch({ source_block = "work" })
      for _ = 1, 12 do turn(page) end
      assert.is_truthy(plain(page, 140, 40):find("Far CPU", 1, true))
      replies["far sample"] = { ok = false, code = 255, stdout = "", stderr = "Connection refused" }
      for _ = 1, 4 do turn(page) end
      local shown = plain(page, 140, 40)
      assert.is_nil(shown:find("Far CPU", 1, true))
      assert.is_truthy(shown:find("rigbox: The host refused the SSH connection", 1, true))
      for _, text in ipairs({ "Loading", "Waiting", "measuring" }) do
        assert.is_nil(shown:find(text, 1, true), "Nothing is loading after a failure: " .. text)
      end
      block = shell
      local start = host.exec.start
      host.exec.start = function(argv, options)
        local job = start(argv, options)
        job.held = job.step == "far sample"
        return job
      end
      for _ = 1, 14 do turn(page) end
      assert.is_truthy(plain(page, 140, 40):find("Near CPU", 1, true))
      block = away
      for _ = 1, 24 do turn(page) end
      assert.is_true(last("far sample").held)
      assert.is_nil(plain(page, 140, 40):find("Near CPU", 1, true))
    end)

    it("slow down after failures, say why and recover on request", function()
      replies["near sample"] = linux("Test CPU")
      local page = launch({ source_block = "work" })
      for _ = 1, 4 do turn(page) end
      replies["near sample"] = { ok = false, code = 1, stdout = "", stderr = "no /proc" }
      local before = count("near sample")
      for _ = 1, 60 do turn(page) end
      assert.is_true(count("near sample") - before <= 5, "Got " .. count("near sample") - before)
      local shown = plain(page, 140, 40)
      assert.is_truthy(shown:find("Sampling failed: no /proc", 1, true))
      assert.is_truthy(shown:find("Test CPU", 1, true), "The last readings of this machine stay")
      assert.is_truthy(shown:find("not updating", 1, true))
      assert.is_nil(shown:find("● live", 1, true))
      replies["near sample"] = linux("Test CPU")
      page:refresh("manual")
      for _ = 1, 2 do turn(page) end
      assert.is_nil(plain(page, 140, 40):find("Sampling failed", 1, true))
    end)

    it("never cross from one machine to the other", function()
      replies["near sample"], replies["far sample"] = linux("Near CPU"), linux("Far CPU")
      local page = launch({ source_block = "work" })
      for _ = 1, 4 do turn(page) end
      -- A round of the first machine is still running when the pane moves.
      local start = host.exec.start
      host.exec.start = function(argv, options)
        local job = start(argv, options)
        job.held = job.step == "near sample"
        return job
      end
      for _ = 1, 3 do turn(page) end
      local late = last("near sample")
      block = away
      for _ = 1, 12 do turn(page) end
      late.result = { ok = true, code = 0, stdout = linux("Near CPU"), stderr = "" }
      for _ = 1, 3 do turn(page) end
      local shown = plain(page, 140, 40)
      assert.is_truthy(shown:find("Far CPU", 1, true))
      assert.is_nil(shown:find("Near CPU", 1, true))
      assert.is_true(late.killed)
    end)

    it("show their first round and a request as work, not the wait of the next on a Mac", function()
      system = "Darwin"
      replies["near sample"], replies.nettop = mac, ",bytes_in,bytes_out,\nnode.501,10,20,\n"
      local page = launch({ source_block = "work" })
      local start = host.exec.start
      host.exec.start = function(argv, options)
        local job = start(argv, options)
        job.held = job.step == "near sample" or job.step == "nettop"
        return job
      end
      local function answer()
        for _, job in ipairs(jobs) do job.held = nil end
      end
      for _ = 1, 3 do turn(page) end
      assert.is_true(page:working(clock + 1))
      assert.equal(0, count("nettop"), "The first round says which system this is")
      answer()
      for _ = 1, 6 do turn(page) end
      assert.equal(2, count("near sample"))
      assert.equal(1, count("nettop"))
      assert.is_false(page:working(clock + 1), "top and nettop only wait here")
      page:refresh("manual")
      turn(page)
      assert.equal(3, count("near sample"))
      assert.is_true(page:working(clock + 1))
    end)

    it("start at a steady pace however long one takes", function()
      replies["near sample"] = linux("Test CPU")
      local now = 100
      local clock_of = stub(os, "clock", function() return now end)
      local page = launch({ source_block = "work" })
      local start = host.exec.start
      host.exec.start = function(argv, options)
        local job = start(argv, options)
        if job.step == "near sample" then
          job.held = true
          job.ready = now + 1.9
        end
        return job
      end
      local before
      for i = 1, 140 do
        now = now + 0.1
        clock = now - 1
        for _, job in ipairs(jobs) do if job.ready and now >= job.ready then job.held = nil end end
        turn(page)
        if i == 40 then before = count("near sample") end
      end
      clock_of:revert()
      local rounds = count("near sample") - before
      assert.is_true(rounds >= 4, "A round of 1.9 s every 2 s, got " .. rounds .. " in 10 s")
    end)

    describe("of nettop", function()
      local clock_of, bytes
      before_each(function()
        system, bytes = "Darwin", 0
        clock_of = stub(os, "clock", function() return clock end)
      end)
      after_each(function() clock_of:revert() end)
      -- Two readings make a rate: a megabyte more each time.
      local function run(page, rounds)
        for _ = 1, rounds do
          if not replies.broken then
            bytes = bytes + 1e6
            replies.nettop = (",bytes_in,bytes_out,\nnode.501,%d,0,\n"):format(bytes)
          end
          turn(page)
        end
      end
      local function breaks(reply) replies.nettop, replies.broken = reply, true end

      it("stay when it fails, with the reason until it answers again", function()
        replies["near sample"] = mac
        local page = launch({ source_block = "work" })
        run(page, 12)
        local rate = plain(page, 160, 40):match("node[^\n]*↓ [%d.]+ [KM]B")
        assert.is_truthy(rate, plain(page, 160, 40))
        assert.is_nil(plain(page, 160, 40):find("not updating", 1, true))
        breaks({ ok = false, code = 1, stdout = "", stderr = "nettop: not permitted" })
        run(page, 8)
        local shown = plain(page, 160, 40)
        assert.is_truthy(shown:find("Per-process network is not updating: nettop: not permitted", 1, true), shown)
        assert.equal(rate, shown:match("node[^\n]*↓ [%d.]+ [KM]B"), "The last rate stays")
        replies.broken = nil
        page:refresh("manual")
        run(page, 4)
        assert.is_nil(plain(page, 160, 40):find("not updating", 1, true))
      end)

      it("say so when it answers without readings", function()
        replies["near sample"] = mac
        breaks("")
        local page = launch({ source_block = "work" })
        run(page, 8)
        assert.is_truthy(plain(page, 160, 40):find("not updating: nettop gave no readings", 1, true))
        assert.is_truthy(plain(page, 160, 40):find("node", 1, true), "The processes themselves are fine")
      end)

      it("leave a gap in the chart of a process instead of an old value", function()
        replies["near sample"] = mac
        replies["near pass"] = pass:gsub("110 100", "501 100")
        local page = launch({ source_block = "work", detail_pid = 501, host_id = "local" })
        run(page, 12)
        assert.is_truthy(plain(page, 120, 40):find("MB/s  ·  peak", 1, true), plain(page, 120, 40))
        breaks({ ok = false, code = 1, stdout = "", stderr = "nettop: not permitted" })
        run(page, 12)
        local shown = plain(page, 120, 40)
        assert.is_truthy(shown:find("Not updating", 1, true), shown)
        assert.is_truthy(shown:match("↓ [%d.]+ [KM]B/s"), "The last rate stays among the resources")
      end)

      it("name the reason in a details pane too", function()
        replies["near sample"] = mac
        breaks({ ok = false, code = 1, stdout = "", stderr = "nettop: not permitted" })
        local page = launch({ source_block = "work", detail_pid = 110, host_id = "local" })
        run(page, 8)
        assert.is_truthy(plain(page, 100, 40):find("not updating: nettop: not permitted", 1, true))
      end)
    end)

    it("never start nettop for Linux", function()
      replies["near sample"] = linux("Test CPU")
      local page = launch({ source_block = "work" })
      for _ = 1, 8 do turn(page) end
      assert.equal(0, count("nettop"))
    end)
  end)

  it("looks for the pane's session through the ssh process that runs now", function()
    block = away
    local page = launch({ source_block = "work" }, "Processes")
    for _ = 1, 14 do turn(page) end
    assert.is_truthy(table.concat(last("port").argv, " "):find("900", 1, true))
    -- ssh ended and was started again to the same machine.
    block = { foreground = { pid = 901, name = "ssh" } }
    for _ = 1, 24 do turn(page) end
    assert.is_truthy(table.concat(last("port").argv, " "):find("901", 1, true))
  end)

  describe("a signal", function()
    local function confirm(page)
      for _ = 1, 8 do turn(page) end
      plain(page)
      page:handle("last")
      page:handle("TERM")
      page:handle("\25")
      page:handle("confirm")
    end
    it("says that it may have arrived when no answer comes", function()
      replies["/bin/kill -TERM 110"] = { ok = false, code = -1, stdout = "", stderr = "" }
      local page = launch({ source_block = "work" }, "Processes")
      confirm(page)
      for _ = 1, 6 do turn(page) end
      assert.is_truthy(plain(page):find("No answer, the signal may have arrived", 1, true))
    end)

    it("gives the reason when the host cannot be read before it", function()
      local page = launch({ source_block = "work" }, "Processes")
      confirm(page)
      replies["near pass"] = { ok = false, code = 1, stdout = "", stderr = "ps: out of memory" }
      for _ = 1, 6 do turn(page) end
      assert.is_nil(has("/bin/kill -TERM 110"))
      assert.is_truthy(plain(page):find("Not sent: Could not read", 1, true))
    end)
  end)

  describe("the process tree", function()
    local function tree_text(cpu, extra)
      return ("100 1 2.1 4096 501 S 00:01 @ root\n110 100 " .. cpu .. " 4096 501 S 00:01 @ python3\n" .. (extra or ""))
        :gsub("@", started)
    end
    local function answer(table_text, args, files)
      return table_text .. "\n@@args\n" .. (args or "") .. "\n@@files\n" .. (files or "")
        .. "\n@@metrics\n\n@@root\n100\n@@uid\n501\n"
    end

    it("keeps command lines and CPU history from pass to pass", function()
      replies["near pass"] = answer(tree_text("9.0"),
        "100 " .. started .. " root --all\n110 " .. started .. " python3 serve.py\n", "p100\0p110\0")
      local page = launch({ source_block = "work" }, "Processes")
      for _ = 1, 4 do turn(page) end
      assert.is_truthy(plain(page):find("serve.py", 1, true))
      replies["near pass"] = answer(tree_text("12.0"))
      for _ = 1, 6 do turn(page) end
      assert.is_truthy(plain(page):find("serve.py", 1, true))
      local child = page.focus.items[2]
      assert.is_true(#child.history > 1)
      assert.equal(12, child.history[#child.history])
      local known = last("near pass").argv
      assert.is_truthy(table.concat(known, " "):find("1%d0,1%d0"), "What was read is not asked for again")
    end)

    it("sweeps the divider only when the processes change", function()
      local page = launch({ source_block = "work" }, "Processes")
      for _ = 1, 4 do turn(page) end
      local pulses, pulse = 0, page.pulse
      function page:pulse(...) pulses = pulses + 1 return pulse(self, ...) end
      replies["near pass"] = answer(tree_text("12.0"))
      for _ = 1, 4 do turn(page) end
      assert.equal(0, pulses)
      assert.is_truthy(plain(page):find("12", 1, true))
      replies["near pass"] = answer(tree_text("12.0", "120 100 0.0 10 501 S 00:01 @ node\n"))
      for _ = 1, 4 do turn(page) end
      assert.equal(1, pulses)
    end)

    it("keeps the last tree of this machine and says why it is old", function()
      local page = launch({ source_block = "work" }, "Processes")
      for _ = 1, 4 do turn(page) end
      replies["near pass"] = { ok = false, code = 1, stdout = "", stderr = "ps: no" }
      for _ = 1, 8 do turn(page) end
      local shown = plain(page)
      assert.is_truthy(shown:find("python3", 1, true))
      assert.is_truthy(shown:find("Could not read the host's process table", 1, true))
      replies["near pass"] = pass
      page:refresh("manual")
      for _ = 1, 2 do turn(page) end
      assert.is_nil(plain(page):find("Could not read", 1, true))
    end)

    it("removes the tree of another machine that stops answering", function()
      block = away
      local page = launch({ source_block = "work" }, "Processes")
      for _ = 1, 14 do turn(page) end
      assert.is_truthy(plain(page):find("python3", 1, true))
      replies["far pass"] = { ok = false, code = 255, stdout = "", stderr = "Connection refused" }
      for _ = 1, 8 do turn(page) end
      local shown = plain(page)
      assert.is_nil(shown:find("python3", 1, true))
      assert.is_truthy(shown:find("rigbox: ", 1, true))
    end)

    it("reads less often without input", function()
      local page = launch({ source_block = "work" }, "Processes")
      for _ = 1, 4 do turn(page) end
      for _ = 1, 30 do turn(page) end
      local before = count("near pass")
      for _ = 1, 20 do turn(page) end
      assert.is_true(count("near pass") - before <= 3, "Got " .. count("near pass") - before)
      assert.is_true(count("near pass") - before >= 1)
    end)

    it("starts over when the scope changes and never mixes the two", function()
      local page = launch({ source_block = "work" }, "Processes")
      for _ = 1, 4 do turn(page) end
      page:handle("toggle_all")
      assert.is_nil(plain(page):find("python3", 1, true))
      for _ = 1, 4 do turn(page) end
      assert.is_truthy(plain(page):find("python3", 1, true))
      assert.is_truthy(table.concat(last("near pass").argv, " "):find("pass all", 1, true))
    end)

    it("shows the last tree of a machine or scope at once when it returns", function()
      local page = launch({ source_block = "work" }, "Processes")
      for _ = 1, 4 do turn(page) end
      page:handle("toggle_all")
      for _ = 1, 3 do turn(page) end
      page:handle("toggle_all")
      assert.is_truthy(plain(page):find("python3", 1, true))
      replies["far pass"] = pass:gsub("python3", "ruby")
      -- The last local tree is that of the ssh process that led away.
      replies["near pass"] = answer(tree_text("9.0", "900 100 0.0 10 501 S 00:01 @ ssh\n"))
      block = away
      for _ = 1, 14 do turn(page) end
      local shown = plain(page)
      assert.is_truthy(shown:find("ruby", 1, true))
      assert.is_nil(shown:find("python3", 1, true))
      block = shell
      replies["near pass"] = { ok = false, code = 1, stdout = "", stderr = "" }
      for _ = 1, 12 do turn(page) end
      assert.equal("ssh", page.focus.items[1].name)
      assert.is_nil(plain(page):find("ruby", 1, true))
    end)

    it("reads again right after a signal", function()
      replies["/bin/kill -TERM 110"] = ""
      local page = launch({ source_block = "work" }, "Processes")
      for _ = 1, 8 do turn(page) end
      -- Nothing is read on schedule in the next seconds.
      ui.pane_hidden = function() return true end
      for _ = 1, 6 do turn(page) end
      plain(page)
      for _, key in ipairs({ "last", "TERM", "\25", "confirm" }) do page:handle(key) end
      for _ = 1, 8 do
        if has("/bin/kill -TERM 110") then break end
        turn(page)
      end
      assert.is_truthy(has("/bin/kill -TERM 110"))
      local before = count("near pass")
      for _ = 1, 2 do turn(page) end
      assert.equal(before + 1, count("near pass"))
    end)

    it("reads a paused details pane only when asked", function()
      local page = launch({ source_block = "work", detail_pid = 110, host_id = "local" })
      assert.is_truthy(plain(page):find("Loading…", 1, true))
      for _ = 1, 5 do turn(page) end
      assert.is_nil(plain(page):find("Loading…", 1, true))
      assert.is_true(count("near pass") >= 1)
      page:handle("pause")
      for _ = 1, 3 do turn(page) end
      local before = count("near pass")
      for _ = 1, 6 do turn(page) end
      assert.equal(before, count("near pass"))
      page:refresh("manual")
      turn(page)
      assert.equal(before + 1, count("near pass"))
    end)
  end)

  it("searches processes without holding up the page", function()
    local page = launch({ source_block = "work" }, "Processes")
    for _ = 1, 6 do turn(page) end
    page:handle("text", "/")
    page:handle("insert", "python")
    page:poll_source(assert(page.source.due))
    -- The rows are those of the list, so there is nothing to wait for.
    assert.is_nil(page.source.pending_read)
    assert.equal("110", page:selected_value())
  end)

  it("keeps the chosen process when one pass fails", function()
    block = away
    local page = launch({ source_block = "work" }, "Processes")
    for _ = 1, 14 do turn(page) end
    page:handle("text", "/")
    page:handle("insert", "1")
    turn(page)
    page:handle("down")
    assert.equal("110", page:selected_value())
    local works = replies["far pass"]
    replies["far pass"] = { ok = false, code = 255, stdout = "", stderr = "connection lost" }
    page:handle("refresh")
    for _ = 1, 3 do turn(page) end
    assert.is_nil(page:selected_value())
    replies["far pass"] = works
    page:handle("refresh")
    for _ = 1, 3 do turn(page) end
    assert.equal("110", page:selected_value())
  end)

  it("searches the machine of the pane, and shows nothing once that is lost", function()
    block = away
    local page = launch({ source_block = "work" }, "Processes")
    for _ = 1, 14 do turn(page) end
    page:handle("text", "/")
    page:handle("insert", "python")
    for _ = 1, 4 do turn(page) end
    assert.equal("110", page:selected_value())
    assert.is_nil(has("near pass"))
    replies["far pass"] = { ok = false, code = 255, stdout = "", stderr = "connection lost" }
    page:handle("refresh")
    for _ = 1, 3 do turn(page) end
    assert.is_nil(page:selected_value())
    assert.is_truthy(plain(page):find("Ctrl+R", 1, true) or plain(page):find("⌃R", 1, true))
  end)
end)
