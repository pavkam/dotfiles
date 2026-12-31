-- Activity with a host that answers later: nothing may run in the input loop.
-- Run with: busted (from .config/rex)
local json = require("tests.support.json")
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."

describe("Activity", function()
  local ui, backend, host, jobs, block, old_rex, clock, replies, current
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
    if argv[1] == "id" then return "id" end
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
    function facade.preferences(plugin) return ui.preferences(plugin, false) end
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
  -- One second of the run loop. Every job that runs is answered first.
  local function turn(page)
    for _, job in ipairs(jobs) do
      if not job.result and not job.killed and not job.held then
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
    old_rex, jobs, seen, clock, block = rawget(_G, "rex"), {}, 0, 100, shell
    package.loaded["dot.backend"] = nil
    backend = require("dot.backend")
    backend.locate = function() return root .. "/backend" end
    ui = dofile(root .. "/lib/ui.lua")
    ui.pane_hidden = function() return false end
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
      -- The tabs depend on the system, so this one is asked before the first frame.
      if argv[1] == "uname" then return { ok = true, stdout = "Linux\n" } end
      error("This holds up the viewer: " .. step(argv), 2)
    end })
    _G.rex = host
    ui.host.reset()
  end)
  after_each(function()
    _G.rex = old_rex
    package.loaded["dot.backend"] = nil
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
    assert.is_truthy(plain(page):find("rigbox: Permission denied", 1, true))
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

  it("searches processes without holding up the page", function()
    local page = launch({ source_block = "work" }, "Processes")
    for _ = 1, 6 do turn(page) end
    page:handle("text", "/")
    page:handle("insert", "python")
    page:poll_source(assert(page.source.due))
    assert.is_truthy(page.source.pending_read)
    for _ = 1, 4 do
      turn(page)
      page:poll_source(clock)
    end
    assert.equal("110", page:selected_value())
  end)
end)
