-- Port mappings against a simulated Rex: every forward here is a table entry.
-- Run with: busted (from .config/rex)
local json = require("tests.support.json")
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."

describe("Port mappings", function()
  local ui, host, jobs, forwards, old_rex, clock, current, block, reply, before_new, clients
  local route = { server = "Studio", client = "Desk", hostname = "laptop", id = "client:here" }

  local function open(id, port, client)
    forwards[#forwards + 1] = { block_id = id, state = "active", direction = "local", client_label = client or "laptop",
      listen = "127.0.0.1:" .. port, connect = "127.0.0.1:8000", connections = 0 }
  end
  local function has(id)
    for _, item in ipairs(forwards) do if item.block_id == id then return true end end
    return false
  end
  local function named(name)
    local out = {}
    for _, job in ipairs(jobs) do if job.name == name then out[#out + 1] = job end end
    return out
  end

  local function name_of(argv)
    if argv[1] == "rex" and argv[2] == "forward" then return argv[3] end
    local line = table.concat(argv, " ")
    if line:find("client.action", 1, true) then return "request" end
    return line:match("activity (%l+)") or argv[1]
  end
  -- What a command prints when it ends. A test replaces one through reply.
  local function answer(job)
    local name, argv = job.name, job.argv
    if reply[name] then return reply[name](argv) end
    if name == "ls" then return { ok = true, stdout = json.encode({ forwards = forwards }) } end
    if name == "ports" then
      return { ok = true, stdout = "@@ss\ntcp LISTEN 0 1 0.0.0.0:8000 *:*\n@@forwards\n"
        .. json.encode({ forwards = forwards }) .. "\n" }
    end
    if name == "close" then
      for i, item in ipairs(forwards) do
        if item.block_id == argv[6] then table.remove(forwards, i) return { ok = true, stdout = "" } end
      end
      return { ok = false, stderr = "No such forward" }
    end
    return { ok = true, stdout = "" }
  end
  local function turn(page, count)
    for _ = 1, count or 1 do
      for _, job in ipairs(jobs) do
        if not job.result and not job.killed and not job.stays then job.result = answer(job) end
      end
      clock = clock + 1
      page:poll_work(clock)
    end
  end
  local function plain(page)
    local rows, out = page:frame(100, 20), {}
    for i = 1, 20 do out[i] = (rows[i] or ""):gsub("\27%[[%d;]*m", "") end
    return table.concat(out, "\n")
  end
  local function shows(page, text)
    local seen = plain(page)
    assert(seen:find(text, 1, true), "Expected " .. text .. " in:\n" .. seen)
  end

  local function launch(forward)
    local source = assert(io.open(root .. "/plugins/activity/viewer.lua")):read("*a")
    local facade = setmetatable({}, { __index = ui })
    function facade.preferences(plugin) return ui.preferences(plugin, false) end
    function facade.plugin_dir() return root .. "/plugins/activity/" end
    function facade.app(opts)
      opts.host = host
      local page = ui.app(opts)
      function page:run(_, active) current = active or function() return self end end
      return page
    end
    host.args = { source_block = "work", icons = false, forward = forward }
    assert((loadstring or load)("local ui, rex, io = ...\n" .. source, "@viewer.lua"))(facade, host, io)
    current():handle("tab")
    current():handle("tab")
    local page = current()
    turn(page, 6)
    plain(page)
    return page
  end
  local function map(page, port)
    page:handle("open")
    page:handle("select_all")
    page:handle("insert", tostring(port))
    page:handle("open")
  end

  before_each(function()
    old_rex, jobs, clock, forwards, reply, before_new = rawget(_G, "rex"), {}, 100, {}, {}, nil
    clients = {}
    block = { foreground = { pid = 100, name = "zsh" } }
    package.loaded["dot.backend"] = nil
    require("dot.backend").locate = function() return root .. "/backend" end
    ui = dofile(root .. "/lib/ui.lua")
    ui.pane_hidden = function() return false end
    ui.here = function() return { known_sysname = function() return "Linux" end } end
    ui.host.read_argv = function() return { "ssh", "rigbox" } end
    host = { json = json, session_id = "session:test", block_id = "viewer" }
    host.session = { list_blocks = function() return { blocks = {} } end }
    host.call = function(name)
      if name == "client.list" then return { clients = clients } end
      return { hosts = { { label = "Desk" } } }
    end
    host.block = { call = function(_, method) return method == "process" and block or nil end }
    host.exec = setmetatable({ start = function(argv, options)
      local job = { argv = argv, options = options, name = name_of(argv) }
      function job:running() return not self.result and not self.killed end
      function job:wait() return self.result end
      function job:kill() self.killed = true end
      jobs[#jobs + 1] = job
      if job.name == "new" then
        job.stays = not reply.new
        job.pid = 1000 + #jobs
        if job.stays then
          local port = argv[7]:match(":(%d+):")
          open("new" .. #jobs, port == "0" and 49152 or port)
          forwards[#forwards].client = "client:" .. job.pid
          clients[#clients + 1] = { client_id = "client:" .. job.pid,
            principal = { transport = "unix", pid = job.pid } }
          if before_new then before_new() end
        end
      end
      return job
    end }, { __call = function(_, argv)
      error("This holds up the viewer: " .. table.concat(argv, " "), 2)
    end })
    _G.rex = host
    ui.host.reset()
  end)
  after_each(function()
    _G.rex = old_rex
    package.loaded["dot.backend"] = nil
  end)

  it("maps in the background and closes the old mapping last", function()
    open("old", 9000)
    local page = launch()
    map(page, 9001)
    shows(page, "Mapping 127.0.0.1:8000")
    assert.equal(0, #named("new"))
    turn(page, 10)
    assert.equal(1, #named("new"))
    assert.is_false(has("old"))
    assert.equal(1, #forwards)
    shows(page, "9001")
  end)

  it("keeps the old mapping when the new port is refused", function()
    open("old", 9000)
    local page = launch()
    reply.new = function() return { ok = false, stderr = "bind: address already in use" } end
    map(page, 9001)
    turn(page, 10)
    assert.is_true(has("old"))
    assert.equal(0, #named("close"))
    shows(page, "Port 9001: address already in use")
  end)

  it("finds the mapping although the reply was lost", function()
    open("old", 9000)
    local page = launch(route)
    reply.request = function()
      open("arrived", 9001)
      return { ok = false, stderr = "connection reset" }
    end
    map(page, 9001)
    turn(page, 12)
    assert.equal(1, #named("request"))
    assert.is_true(has("arrived"))
    -- Nothing proves that it is this pane's, so the old one is not closed.
    assert.is_true(has("old"))
    shows(page, "The old mapping stays open.")
  end)

  describe("that someone else opened", function()
    it("is not taken for a change to a free port", function()
      open("old", 9000)
      local page = launch()
      open("other", 9500, "desk")
      map(page, 0)
      turn(page, 10)
      assert.equal(1, #named("new"))
      assert.is_true(has("other"))
      assert.is_false(has("old"))
      shows(page, "49152")
      assert.equal(2, #forwards)
    end)

    it("is not taken for a new mapping", function()
      local page = launch()
      open("other", 9500, "desk")
      map(page, 0)
      turn(page, 10)
      assert.equal(1, #named("new"))
      assert.equal(2, #forwards)
    end)

    it("is not taken on the viewing Mac", function()
      open("old", 9000)
      local page = launch(route)
      open("other", 9500)
      reply.request = function()
        open("mine", 49152)
        return { ok = true, stdout = json.encode({ result = { port = 49152 } }) }
      end
      map(page, 0)
      turn(page, 12)
      assert.equal(1, #named("request"))
      assert.is_true(has("mine") and has("other"))
      assert.is_false(has("old"))
    end)

    it("is not taken on the viewing Mac after another port was confirmed", function()
      open("old", 9000)
      local page = launch(route)
      reply.request = function()
        open("other", 9500)
        return { ok = true, stdout = json.encode({ result = { port = 49152 } }) }
      end
      map(page, 0)
      turn(page, 10)
      assert.is_true(has("old"))
      open("mine", 49152)
      turn(page, 8)
      assert.is_true(has("mine") and has("other"))
      assert.is_false(has("old"))
    end)

    it("is not taken while this one is on its way", function()
      open("old", 9000)
      local page = launch()
      local own
      before_new = function()
        own = table.remove(forwards)
        open("other", 9500, "desk")
      end
      map(page, 0)
      turn(page, 12)
      assert.is_true(has("old"), "Another computer's mapping proves nothing")
      forwards[#forwards + 1] = own
      turn(page, 6)
      assert.is_false(has("old"))
      assert.is_true(has("other"))
      shows(page, "49152")
    end)
  end)

  it("keeps the old mapping when Rex does not name the process of the new one", function()
    open("old", 9000)
    local page = launch()
    before_new = function() clients[1].principal = { transport = "tailscale" } end
    map(page, 9001)
    turn(page, 50)
    assert.equal(2, #forwards)
    assert.is_nil(named("new")[1].killed, "It works, so it stays")
    shows(page, "maybe by another pane. The old mapping stays open.")
  end)

  it("does not believe a process ID from another computer", function()
    open("old", 9000)
    local page = launch()
    before_new = function()
      clients[1].principal = { transport = "tailscale", pid = clients[1].principal.pid }
    end
    map(page, 9001)
    turn(page, 50)
    assert.is_true(has("old"))
  end)

  it("starts a forward that writes nothing for each connection", function()
    local page = launch()
    map(page, 9001)
    turn(page, 10)
    local job = named("new")[1]
    assert.same({ "rex", "forward", "new", "-s", "session:test", "-L", "127.0.0.1:9001:127.0.0.1:8000" }, job.argv)
    assert.same({ detach = true }, job.options)
  end)

  it("shows what a lost request opened instead of asking again", function()
    local page = launch(route)
    reply.request = function() return { ok = false, stderr = "connection reset" } end
    map(page, 0)
    turn(page, 40)
    shows(page, "No port confirmed by the viewing Mac: connection reset")
    open("late", 49152)
    map(page, 0)
    turn(page, 12)
    assert.equal(1, #named("request"), "A second try must not open a second forward")
    assert.is_true(has("late"))
    assert.equal(1, #forwards)
    shows(page, "49152")
  end)

  it("keeps both when a lost request opened a replacement", function()
    open("old", 9000)
    local page = launch(route)
    reply.request = function() return { ok = false, stderr = "connection reset" } end
    map(page, 0)
    turn(page, 40)
    assert.is_true(has("old"))
    open("late", 49152)
    page:refresh("manual")
    turn(page, 4)
    shows(page, "49152")
    page:handle("first")
    map(page, 0)
    turn(page, 12)
    assert.equal(1, #named("request"))
    assert.is_true(has("late") and has("old"))
    shows(page, "maybe by another pane. The old mapping stays open.")
  end)

  it("never takes the mapping it changes for the new one", function()
    local page = launch(route)
    reply.request = function() return { ok = false, stderr = "connection reset" } end
    map(page, 0)
    turn(page, 40)
    open("late", 49152)
    page:refresh("manual")
    turn(page, 4)
    shows(page, "49152")
    -- The list shows what the lost request opened. This changes that mapping.
    map(page, 0)
    turn(page, 40)
    assert.equal(2, #named("request"))
    assert.is_true(has("late"), "The only mapping stays when no new one appears")
    assert.equal(0, #named("close"))
  end)

  it("opens nothing when the pane has moved to another machine", function()
    local page = launch()
    map(page, 9001)
    block = { foreground = { pid = 900, name = "ssh" } }
    reply.ssh = function(argv)
      return { ok = true, stdout = argv[2] == "-G" and "user me\nhostname rigbox\nport 22\n" or "" }
    end
    turn(page, 12)
    assert.equal(0, #named("new"))
    shows(page, "Not mapped: The pane is on another host now")
  end)

  it("finishes a requested change after the pane has moved", function()
    open("old", 9000)
    local page = launch(route)
    reply.request = function()
      block = { foreground = { pid = 900, name = "ssh" } }
      return { ok = true, stdout = json.encode({ result = { port = 9001 } }) }
    end
    reply.ssh = function(argv)
      return { ok = true, stdout = argv[2] == "-G" and "user me\nhostname rigbox\nport 22\n" or "" }
    end
    map(page, 9001)
    turn(page, 8)
    assert.is_true(has("old"), "Nothing closes before the new forward is listed")
    open("arrived", 9001)
    turn(page, 8)
    assert.is_false(has("old"))
    assert.is_true(has("arrived"))
    -- The page shows the other machine now, where this mapping has no place.
    assert.equal(0, #page.focus.items)
  end)

  it("opens a search result that the list has not loaded", function()
    local page = launch()
    local listed = "@@ss\n\n@@forwards\n{\"forwards\":[]}\n"
    reply.ports = function() return { ok = true, stdout = listed } end
    page:refresh("manual")
    turn(page, 4)
    assert.is_nil(plain(page):find("8000", 1, true))
    reply.ports = nil
    page:handle("text", "/")
    page:handle("insert", "8000")
    page:poll_source(assert(page.source.due))
    for _ = 1, 4 do
      turn(page)
      page:poll_source(clock)
    end
    page:handle("open")
    assert.is_nil(page.source)
    assert.is_truthy(page.focus.cell_editor)
  end)

  describe("the scan", function()
    local function scans() return #named("ports") end

    it("keeps the rows in place under an open form and shows the news after it", function()
      local page = launch()
      page:handle("open")
      reply.ports = function() return { ok = true, stdout = "@@ss\n\n@@forwards\n{\"forwards\":[]}\n" } end
      turn(page, 6)
      shows(page, "0.0.0.0:8000")
      page:handle("quit")
      assert.is_nil(plain(page):find("0.0.0.0:8000", 1, true))
    end)

    it("waits longer after each failure and recovers on request", function()
      local page = launch()
      reply.ports = function() return { ok = false, stderr = "ss: not permitted" } end
      local before = scans()
      turn(page, 60)
      assert.is_true(scans() - before <= 6, "Failures have to slow the scan down, got " .. scans() - before)
      shows(page, "ss: not permitted")
      shows(page, "0.0.0.0:8000")
      reply.ports = nil
      page:refresh("manual")
      turn(page, 2)
      assert.is_nil(plain(page):find("not permitted", 1, true))
    end)

    it("shows the last rows of a machine at once when the pane returns", function()
      local home, page = block, launch()
      shows(page, "0.0.0.0:8000")
      reply.python3 = function() return { ok = true, stdout = ("a"):rep(64) .. " /dev/null\n" } end
      reply.ssh = function(argv)
        if argv[2] == "-G" then return { ok = true, stdout = "user me\nhostname rigbox\nport 22\n" } end
        local far = argv[#argv]:find("ports", 1, true)
        return { ok = true, stdout = far
          and "@@ss\ntcp LISTEN 0 1 0.0.0.0:7070 *:*\n@@forwards\n{\"forwards\":[]}\n" or "" }
      end
      block = { foreground = { pid = 900, name = "ssh" } }
      turn(page, 12)
      shows(page, "7070")
      assert.is_nil(plain(page):find("0.0.0.0:8000", 1, true))
      local during
      reply.ports = function()
        during = during or plain(page)
        return { ok = false, stderr = "ss: not permitted" }
      end
      block = home
      turn(page, 12)
      assert.is_truthy(during:find("0.0.0.0:8000", 1, true))
      assert.is_nil(during:find("7070", 1, true))
    end)

    it("shows a failure as it came on this machine", function()
      reply.ports = function() return { ok = false, code = 255, stderr = "Connection refused" } end
      local page = launch()
      shows(page, "Connection refused")
      assert.is_nil(plain(page):find("SSH", 1, true))
    end)

    it("removes the rows of another machine that stops answering", function()
      block = { foreground = { pid = 900, name = "ssh" } }
      local gone = false
      reply.ssh = function(argv)
        if argv[2] == "-G" then return { ok = true, stdout = "user me\nhostname rigbox\nport 22\n" } end
        if gone then return { ok = false, code = 255, stderr = "Connection refused" } end
        local far = argv[#argv]:find("ports", 1, true)
        return { ok = true, stdout = far
          and "@@ss\ntcp LISTEN 0 1 0.0.0.0:7070 *:*\n@@forwards\n{\"forwards\":[]}\n" or "" }
      end
      reply.python3 = function() return { ok = true, stdout = ("a"):rep(64) .. " /dev/null\n" } end
      local page = launch()
      turn(page, 8)
      shows(page, "7070")
      gone = true
      turn(page, 6)
      assert.is_nil(plain(page):find("7070", 1, true))
      shows(page, "rigbox: The host refused the SSH connection")
      assert.equal(0, #named("new"))
    end)
  end)

  describe("when the pane moves", function()
    local function move(page)
      block = { foreground = { pid = 900, name = "ssh" } }
      reply.ssh = function(argv)
        return { ok = true, stdout = argv[2] == "-G" and "user me\nhostname rigbox\nport 22\n" or "" }
      end
      turn(page, 8)
    end

    it("closes the edit form", function()
      local page = launch()
      page:handle("open")
      assert.is_truthy(page.focus.cell_editor)
      move(page)
      assert.is_nil(page.focus.cell_editor)
      shows(page, "The work pane is on another host now")
      page:handle("open")
      turn(page, 8)
      assert.equal(0, #named("new"))
    end)

    it("shows no row of the old machine while the new one is read", function()
      local page = launch()
      shows(page, "0.0.0.0:8000")
      reply.python3 = function() return { ok = true, stdout = ("a"):rep(64) .. " /dev/null\n" } end
      local seen = {}
      block = { foreground = { pid = 900, name = "ssh" } }
      reply.ssh = function(argv)
        seen[#seen + 1] = #page.focus.items
        return { ok = true, stdout = argv[2] == "-G" and "user me\nhostname rigbox\nport 22\n" or "" }
      end
      turn(page, 12)
      assert.is_true(#seen > 2)
      assert.equal(0, seen[#seen], "The last request ran after the move was known")
      assert.equal(0, #page.focus.items)
    end)

    it("ends the search", function()
      local page = launch()
      page:handle("text", "/")
      page:handle("insert", "8000")
      page:poll_source(assert(page.source.due))
      move(page)
      assert.is_nil(page.source)
    end)
  end)

  it("maps the row it was asked for when the selection moves", function()
    open("old", 9000)
    local page = launch()
    map(page, 9001)
    page:handle("last")
    turn(page, 10)
    assert.equal("127.0.0.1:9001:127.0.0.1:8000", named("new")[1].argv[7])
  end)

  it("believes the list when the reply to a close is lost", function()
    open("old", 9000)
    local page = launch()
    reply.close = function()
      table.remove(forwards, 1)
      return { ok = false, stderr = "timeout" }
    end
    page:handle("backspace")
    turn(page, 8)
    assert.equal(1, #named("close"))
    shows(page, "Closed 127.0.0.1:9000")
  end)

  it("stops a forward that never appears", function()
    local page = launch()
    reply.ls = function() return { ok = true, stdout = "{\"forwards\":[]}" } end
    map(page, 9001)
    turn(page, 40)
    assert.is_true(named("new")[1].killed)
    shows(page, "Forward missing from this session")
  end)

  it("opens nothing after the viewer closed", function()
    local page = launch()
    map(page, 9001)
    page.closed = true
    turn(page, 12)
    assert.equal(0, #named("new"))
    assert.is_false(ui.saving(page))
  end)
end)
