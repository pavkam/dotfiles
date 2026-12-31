-- Who receives a decision, drawn by the real Tasks viewer against a fake Rex
-- host. Nothing here reaches a board, a pane, Mesh or the network.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")

local function plain(text) return (text:gsub("\27%[[%d;]*m", "")) end

describe("Decision recipient", function()
  -- panes: what runs in each pane, by computer. "here" is this one. The viewer
  -- asks for it with "rex block call" and "rex hosts list", which never leave
  -- this fake. lookups lists those commands.
  local item, host, form, drawing, calls, panes, failure, held, lookups, blocks

  local function frame(w, h)
    w, h = w or 100, h or 26
    drawing = true
    local ok, lines = pcall(form.frame, form, w, h)
    drawing = false
    assert(ok, lines)
    for i = 1, h do
      lines[i] = plain(lines[i] or "")
      assert.is_true(ui.width(lines[i]) <= w, lines[i])
    end
    return table.concat(lines, "\n"), lines
  end

  -- One pass starts the read of the task and one delivers it. Nothing is drawn yet.
  local function receive()
    for _ = 1, 2 do form:poll_work(os.clock()) end
  end

  -- The passes of the run loop that deliver background work, without a terminal.
  local function settle(w, h)
    for _ = 1, 8 do
      if form.pending_read then form:poll_read() end
      if form.readers then form:poll_named(math.huge) end
      if form.poll_work then form:poll_work(os.clock() + 1) end
      if form.on_tick then form:on_tick(os.time() + 60) end
      frame(w, h)
    end
    return frame(w, h)
  end

  -- The whole recipient, without the budget at the right end of the row.
  local function recipient(w, h)
    local screen, lines = frame(w, h)
    for _, line in ipairs(lines) do
      local mark = line:find("→ Assign to ", 1, true) or line:find("≡ Queue for ", 1, true)
      if mark then return (line:sub(mark):gsub("%s*↻.*$", ""):gsub("%s+$", "")) end
    end
    error("No recipient in\n" .. screen)
  end

  local function open(args)
    local options = { store = "store", source_block = "fixture", board = "local" }
    for key, value in pairs(args or { decision_id = item.id }) do options[key] = value end
    -- A viewer is a process of its own, so it never sees the cache of the last one.
    local fresh = {}
    for key, value in pairs(host) do fresh[key] = value end
    host = fresh
    host.args = options
    local facade = setmetatable({}, { __index = ui })
    function facade.preferences() return ui.preferences("tasks", false) end
    function facade.plugin_dir() return tasks.plugin .. "/" end
    function facade.app(opts)
      opts.host = host
      form = ui.app(opts)
      function form.run(page, _, active)
        form = active and active() or page
        return form
      end
      return form
    end
    local source = assert(io.open(tasks.plugin .. "/viewer.lua"))
    local code = source:read("*a")
    source:close()
    assert((loadstring or load)("local ui, rex = ...\n" .. code, "@tasks/viewer.lua"))(facade, host)
  end

  local function running(app, owner)
    return { app = app, owner = owner or 42, label = "worker" }
  end

  -- One reply of the rex command line. A pane has an application record with
  -- its owner, and a foreground program, which is process 42.
  local function answer(argv)
    local where, block, method = "here", nil, argv[#argv]
    for i, word in ipairs(argv) do
      if word == "-S" then where = argv[i + 1] elseif word == "-b" then block = argv[i + 1]
      elseif word == "inspect" then block, method = argv[i + 3], "inspect"
      elseif word == "hosts" then method = "hosts" end
    end
    if failure then return { ok = false, stderr = failure } end
    if method == "hosts" then return { ok = true, stdout = { hosts = {
      { from = "home", host = { label = "Hub" } }, { from = "home", host = { label = "Lab box" } } } } } end
    local pane = (panes[where] or {})[block]
    if not pane then return { ok = false, stderr = "No such block" } end
    if method == "inspect" then return { ok = true, stdout = { block = { label = pane.label } } } end
    if method == "process" then
      return { ok = true, stdout = { foreground = { pid = 42, name = "node" }, child = { pid = 42, name = "node" } } }
    end
    return { ok = true, stdout = { records = { { app = "node", effective_app = pane.app,
      owner = { pid = pane.owner, name = "node" } } } } }
  end

  before_each(function()
    drawing, held, failure, calls, lookups = false, false, nil, { drawing = 0, writes = 0 }, {}
    panes, blocks = { here = {} }, {}
    item = { id = 8, kind = "task", title = "Release", effective_status = "needs decision", status = "needs decision",
      project = 1, lane = 3, project_title = "Rex", lane_title = "Design", version = 18, recipient_version = 3,
      destination = "lead", decision_request = "Ship it?",
      coordinator = { agent = "Lead", block_id = "block:lead", pane_name = "" } }
    local function count() if drawing then calls.drawing = calls.drawing + 1 end end
    host = { session_id = "test", block_id = "viewer",
      json = { encode = function(value) return value end, decode = function(value) return value end },
      session = { list_blocks = function() count() return { blocks = blocks } end },
      block = { call = function() count() return {} end },
      call = function() count() return {} end,
      exec = { start = function(argv, options)
        count()
        local lookup = argv[1] == "rex"
        local request = options and options.stdin
        if type(request) == "table" and request.op == "decide" then calls.writes = calls.writes + 1 end
        local job = { argv = argv }
        function job:running() return lookup and held and not self.killed end
        function job:kill() self.killed = true end
        function job.wait()
          if lookup then return answer(argv) end
          return { ok = true, stdout = type(request) == "table" and request.op == "screen"
            and { revision = 1, item = item } or item }
        end
        if lookup then lookups[#lookups + 1] = job end
        return job
      end } }
  end)

  for destination, verb in pairs({ lead = "→ Assign to ", ["lead queue"] = "≡ Queue for " }) do
    it("shows the saved harness in the first loaded frame for the " .. destination, function()
      item.destination = destination
      for _, kind in ipairs({ "claude", "codex" }) do
        item.coordinator.pane_program = kind
        open()
        receive()
        assert.are.equal(verb .. ui.identity("Lead", kind), recipient())
      end
    end)
  end

  it("lets the saved harness win over what runs in that pane now", function()
    item.coordinator.pane_program, panes.here["block:lead"] = "codex", running("claude-code")
    open()
    settle()
    assert.are.equal("→ Assign to " .. ui.identity("Lead", "codex"), recipient())
    assert.are.equal(0, #lookups)
  end)

  it("names the lead at once and adds the harness when the lookup answers", function()
    held, panes.here = true, { ["block:other"] = running("codex"), ["block:lead"] = running("claude-code") }
    open()
    receive()
    assert.are.equal("→ Assign to Lead", recipient())
    settle()
    assert.are.equal("→ Assign to Lead", recipient())
    held = false
    settle()
    assert.are.equal("→ Assign to " .. ui.identity("Lead", "claude"), recipient())
  end)

  it("never calls Rex or a command while drawing", function()
    panes.here["block:lead"] = running("claude-code")
    -- A generic agent name is the case that looks up the pane label today.
    item.coordinator.agent, item.coordinator.pane_name = "agent", "rex-ux-lead"
    blocks = { { block_id = "block:lead", label = "rex-ux-lead", creator_name = "com.superlogical.terminal" } }
    open()
    receive()
    assert.truthy(recipient():find("rex-ux-lead", 1, true))
    settle()
    assert.are.equal(0, calls.drawing)
  end)

  it("keeps the bare name when nothing is known or the lookup fails", function()
    open()
    settle()
    assert.are.equal("→ Assign to Lead", recipient())
    failure = "Connection refused"
    open()
    settle()
    assert.are.equal("→ Assign to Lead", recipient())
  end)

  it("never guesses the harness from a name or a pane label", function()
    item.coordinator.agent = "codex"
    blocks = { { block_id = "block:lead", label = "claude", creator_name = "com.superlogical.terminal" } }
    panes.here["block:other"] = running("claude-code")
    open()
    settle()
    assert.are.equal("→ Assign to codex", recipient())
  end)

  it("ignores the record an agent left behind on a pane that is a shell again", function()
    panes.here["block:lead"] = running("claude-code", 7)
    open()
    settle()
    assert.are.equal("→ Assign to Lead", recipient())
  end)

  it("asks the computer of the lead, never a pane here with the same ID", function()
    blocks = { { block_id = "block:lead", label = "local pane", creator_name = "com.superlogical.terminal" } }
    host.block.call = function(_, method)
      return method == "program_status" and { records = { { app = "node", effective_app = "claude-code" } } } or {}
    end
    panes = { here = { ["block:lead"] = running("claude-code") }, Hub = {} }
    -- A computer that no longer has the pane, one that Rex does not know, and
    -- a remote board, which does not say where an unqualified ID belongs.
    for _, case in ipairs({ { "block:lead@hub" }, { "block:lead@gone" }, { "block:lead", "team" } }) do
      item.coordinator.block_id = case[1]
      open({ decision_id = item.id, board = case[2] or "local" })
      settle()
      assert.truthy(recipient():find("^→ Assign to Lead%f[^%w]"), recipient())
    end
    item.coordinator.block_id = "block:lead@hub"
    panes.Hub["block:lead"] = running("codex")
    open()
    settle()
    assert.truthy(recipient():find("→ Assign to " .. ui.identity("Lead", "codex"), 1, true), recipient())
  end)

  it("stays usable during a lookup that never ends and stops it on close", function()
    held = true
    open()
    settle()
    form:handle("text", "Wait")
    assert.truthy(frame():find("Wait", 1, true))
    form:handle(form:binding("F2"))
    form:poll_work(os.clock())
    assert.are.equal(1, calls.writes)
    form:shutdown()
    for _, job in ipairs(lookups) do assert.is_true(job.killed) end
  end)

  it("uses unicode icons when the icon font is off", function()
    item.coordinator.pane_program = "claude"
    open({ decision_id = item.id, icons = false })
    settle()
    assert.are.equal("→ Assign to " .. ui.identity("Lead", "claude", false), recipient())
  end)

  it("keeps the harness and name together in a phone-size pane", function()
    item.coordinator.pane_program, item.destination = "claude", "lead queue"
    item.ttl, item.return_limit = 1, 3
    open()
    settle(32, 14)
    assert.are.equal("≡ Queue for " .. ui.identity("Lead", "claude"), recipient(32, 14))
  end)

  it("never shows the harness without the name, down to 14 columns and less", function()
    for _, destination in ipairs({ "lead", "lead queue" }) do
      item.destination = destination
      item.coordinator = { agent = "rex-ux-lead", block_id = "block:lead", pane_name = "", pane_program = "codex" }
      open()
      settle(14, 20)
      for width = 12, 60 do
        local screen = frame(width, 20)
        local mark = destination == "lead" and "→ " or "≡ "
        assert.truthy(screen:find(ui.glyph("codex") .. " rex", 1, true), width .. "\n" .. screen)
        assert.truthy(screen:find(mark, 1, true), width .. "\n" .. screen)
      end
    end
  end)

  it("says so when there is no lead", function()
    item.coordinator, item.destination = nil, "general queue"
    open()
    assert.truthy(settle():find("No lead  ↩ Return to queue", 1, true), frame())
    assert.are.equal(0, calls.writes)
  end)

  it("copies a name whole, with or without a harness", function()
    -- The icon is one cell wide and never copied. So is the A of this name.
    for _, kind in ipairs({ false, "claude" }) do
      item = { id = 5, kind = "comment", title = "", description = "Narrow layout ready", effective_status = "open",
        project = 1, parent = 8, agent = "A lead", block_id = "block:a", pane_name = "", pane_program = kind or "",
        recent_activity = {}, relations = {} }
      open({ record_id = 5, record_kind = "comment", collection = "details" })
      settle()
      form.focus:handle("select_all")
      assert.truthy(form.focus:selected_text():find("by A lead", 1, true), form.focus:selected_text())
    end
  end)
end)
