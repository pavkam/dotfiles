-- The Agent Usage panes: every agent's history and allowance is a read of its own.
-- Run with: busted (from .config/rex)
local json = require("tests.support.json")
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
ui.clipboard_writer = function() return { "pbcopy" } end

local stamp = os.time()
local function report()
  local found = { history_dates = {}, unit = "tokens", checked_at = stamp, history_note = "",
    totals = { today = 1500, week = 800000, month = 11200000000,
      daily = { 0, 0, 0, 0, 0, 798500, 1500 }, history = {}, hourly = {},
      previous_week = { 0, 0, 0, 0, 0, 0, 400000 } } }
  for i = 1, 30 do
    found.history_dates[i] = stamp - (30 - i) * 86400
    found.totals.history[i] = found.totals.daily[i - 23] or 0
  end
  for i = 1, 24 do found.totals.hourly[i] = i == 6 and 800000 or 0 end
  return found
end
local plan = { billing = "subscription", quota_note = "", windows = {
  { label = "All · 7d", remaining = 0, reset = stamp + 86400 }, { label = "Fable · 7d", remaining = 13 },
} }
local api = { billing = "api_key", windows = {}, quota_note = "API-key billing" }

describe("Agent Usage", function()
  local saved, clock, jobs, splits, host
  before_each(function()
    saved, clock, jobs, splits = { rex = _G.rex, ui = _G.ui }, math.ceil(os.clock()), {}, {}
    host = { json = json, session_id = "s", block_id = "viewer", block = { call = function() end },
      session = { new_split = function(spec) splits[#splits + 1] = spec return "child" end },
      call = function() return {} end, exec = {} }
    function host.exec.start(argv, options)
      if argv[1] == "pbcopy" then
        host.clipboard = options.stdin
        return { running = function() return false end, kill = function() end,
          wait = function() return { ok = true, stdout = "" } end }
      end
      assert.equal("agent_usage", argv[3])
      local job = { name = argv[4] .. (argv[5] or "") }
      function job:running() return not self.result and not self.killed end
      function job:kill() self.killed = true end
      function job:wait()
        assert(self.result and not self.killed, "Only ready work can be collected")
        return self.result
      end
      jobs[#jobs + 1], jobs[job.name] = job, job
      return job
    end
  end)
  after_each(function() _G.rex, _G.ui = saved.rex, saved.ui end)

  local function launch(args)
    local app
    host.args = args or {}
    local facade = setmetatable({}, { __index = ui })
    function facade.plugin_dir() return root .. "/plugins/agent_usage/" end
    function facade.relaunch(options) return { "rex", "do", "agent_usage", options } end
    function facade.app(opts)
      opts.host = host
      app = ui.app(opts)
      function app:run(status) self.status = status end
      return app
    end
    _G.rex, _G.ui = host, facade
    assert(loadfile(root .. "/plugins/agent_usage/viewer.lua"))()
    return app
  end
  local function poll(app, seconds)
    clock = clock + (seconds or 1)
    app:poll_work(clock)
  end
  local function screen(app, w, h)
    w, h = w or 100, h or 32
    local lines = app:frame(w, h)
    for i = 1, h do
      lines[i] = (lines[i] or ""):gsub("\27%[[%d;]*m", "")
      assert(ui.width(lines[i]) <= w, lines[i])
    end
    return table.concat(lines, "\n")
  end
  local function has(frame, ...)
    for _, text in ipairs({ ... }) do assert(frame:find(text, 1, true), "Missing " .. text .. " in\n" .. frame) end
  end
  local function lacks(frame, ...)
    for _, text in ipairs({ ... }) do assert(not frame:find(text, 1, true), text .. " in\n" .. frame) end
  end
  local function quiet(frame) lacks(frame, "Loading", "Scanning", "Checking", "Agent Usage", "session logs") end
  local function finish(app, name, reply)
    local job = assert(jobs[name], name)
    assert(job:running(), name .. " is not running")
    job.result = { ok = true, stdout = json.encode(reply) }
    poll(app)
    return screen(app)
  end
  -- Ends every try of a read without an answer.
  local function fail(app, name)
    for _ = 1, 9 do
      local job = jobs[name]
      if not job:running() then break end
      job.result = { ok = false, stderr = "gone" }
      poll(app, 0)
      poll(app, 30)
    end
    assert.is_false(jobs[name]:running())
    return screen(app)
  end
  local function click(app, y, x)
    app:handle("click", y, x)
    app:handle("release", y, x)
  end
  local function start()
    local app = launch()
    screen(app)
    poll(app)
    finish(app, "detect", { agents = { "codex", "claude" }, checked_at = stamp })
    poll(app)
    return app
  end
  local function loaded()
    local app = start()
    finish(app, "allowancecodex", api)
    finish(app, "allowanceclaude", plan)
    finish(app, "historycodex", report())
    finish(app, "historyclaude", report())
    return app
  end
  local function refresh(app)
    app:handle("refresh")
    poll(app)
  end

  it("paints before it looks for agents, and names them before the slow reads end", function()
    local app = launch()
    quiet(screen(app))
    assert.equal(0, #jobs)
    poll(app)
    assert.equal(1, #jobs)
    local frame = finish(app, "detect", { agents = { "codex", "claude" }, checked_at = stamp })
    quiet(frame)
    has(frame, "Claude Code", "Codex")
    lacks(frame, "Updated")
    assert.is_nil(app:selection_value())
    poll(app)
    local names = {}
    for i = 2, #jobs do names[i - 1] = jobs[i].name end
    assert.same({ "allowancecodex", "allowanceclaude", "historycodex", "historyclaude" }, names)
  end)

  it("fills each agent as its reads end and keeps the selection", function()
    local app = start()
    app:handle("down")
    local partial = finish(app, "allowanceclaude", plan)
    quiet(partial)
    has(partial, "13% left", "0% left", ui.padded_icon("subscription") .. "Subscription")
    lacks(partial, "Updated")
    has(finish(app, "historycodex", report()), "11.2B")
    assert.equal("claude", app.focus:current().id)
    finish(app, "allowancecodex", api)
    local final = finish(app, "historyclaude", report())
    has(final, "1.5K", "0.8M", "11.2B", "Updated", "Daily tokens", "Local")
    assert.equal("claude", app.focus:current().id)
    has(app:selection_value(), "Month\t11200000000 tokens")
  end)

  it("opens an agent beside the list and explains its billing", function()
    local app = loaded()
    app:handle("down")
    app:handle("details")
    assert.equal(1, #splits)
    assert.equal("vertical", splits[1].direction)
    assert.equal("viewer", splits[1].anchor_id)
    assert.equal("claude", splits[1].layout.block.options.command[4].detail_agent)
    assert.equal(0, #app.pages)
    app:handle("open")
    assert.equal(2, #splits)
    screen(app, 80, 18)
    click(app, 3, 5)
    has(screen(app, 100, 24), ui.padded_icon("key") .. "API-key billing")
    click(app, 3, 5)
    assert.equal("codex", splits[3].layout.block.options.command[4].detail_agent)
    lacks(app:selection_value(), ui.glyph("key"))
    for _, width in ipairs({ 15, 24, 32, 49, 80, 118 }) do screen(app, width, 18) end
  end)

  it("keeps the rows while it refreshes and joins reads that still run", function()
    local app = loaded()
    refresh(app)
    local count, running = #jobs, jobs.historyclaude
    assert.is_true(running:running())
    has(screen(app), "11.2B", "Updated")
    refresh(app)
    assert.equal(count, #jobs)
    assert.is_nil(running.killed)
  end)

  it("keeps the last answer of a read that fails, says so and recovers", function()
    local app = loaded()
    app:handle("down")
    refresh(app)
    finish(app, "detect", { agents = { "codex", "claude" }, checked_at = stamp })
    local frame = fail(app, "allowanceclaude")
    has(frame, "13% left", "11.2B", "Allowance unavailable · Showing ")
    lacks(frame, "Usage history unavailable")
    -- The other reads go on.
    local newer = report()
    newer.totals.month = 22200000000
    has(finish(app, "historyclaude", newer), "22.2B", "Allowance unavailable · Showing ")
    has(app:selection_value(), "Allowance unavailable · Showing ")
    refresh(app)
    lacks(finish(app, "allowanceclaude", plan), "Allowance unavailable")
  end)

  describe("marks the row of an agent whose read failed", function()
    local mark = " " .. ui.glyph("warning")
    local function line(frame, label)
      for text in frame:gmatch("[^\n]+") do
        if text:find(label, 1, true) and not text:find("─", 1, true) then return text end
      end
      error("No row " .. label .. " in\n" .. frame)
    end
    local function marked(app, failed, other)
      for _, width in ipairs({ 15, 18, 24, 32, 49, 80, 118 }) do
        for _, height in ipairs({ 9, 18, 32 }) do
          local frame = screen(app, width, height)
          local row = line(frame, failed)
          assert(row:find(mark, 1, true), ("No mark at %dx%d in\n%s"):format(width, height, frame))
          assert(not line(frame, other):find(mark, 1, true), frame)
        end
      end
    end

    it("while another agent is selected, until it recovers", function()
      local app = loaded()
      lacks(screen(app), mark)
      local copied = app:selection_value()
      refresh(app)
      lacks(screen(app), mark)
      fail(app, "allowanceclaude")
      assert.equal("codex", app.focus:current().id)
      assert.equal(copied, app:selection_value())
      marked(app, "Cla", "Cod")
      has(screen(app), "11.2B", "Claude Code" .. mark)
      has(screen(app, 32), ui.padded_icon("codex") .. "Codex", ui.padded_icon("claude") .. "Claude" .. mark)
      lacks(screen(app), "Allowance unavailable")
      app:handle("down")
      has(screen(app), "Allowance unavailable · Showing ")
      lacks(app:selection_value(), ui.glyph("warning"))
      app:handle("up")
      -- The other part of the row ends well, so only one of the two failed.
      finish(app, "historyclaude", report())
      marked(app, "Cla", "Cod")
      refresh(app)
      marked(app, "Cla", "Cod")
      lacks(finish(app, "allowanceclaude", plan), mark)
    end)

    it("when there is no earlier answer, and leaves a slow one alone", function()
      local app = start()
      app:handle("down")
      finish(app, "allowancecodex", api)
      fail(app, "historycodex")
      assert.is_true(jobs.historyclaude:running())
      marked(app, "Cod", "Cla")
    end)

    it("but not one that is only signed out", function()
      local app = start()
      finish(app, "allowancecodex", { billing = "signed_out", windows = {}, quota_note = "Not signed in" })
      lacks(finish(app, "historycodex", report()), mark)
    end)
  end)

  it("treats a store or an account that could not be read as a failure", function()
    local app = loaded()
    app:handle("down")
    refresh(app)
    for _ = 1, 9 do
      if not jobs.historyclaude:running() then break end
      finish(app, "historyclaude", { totals = json.null, unit = "", history_note = "Usage history unavailable" })
      poll(app, 30)
    end
    has(screen(app), "11.2B", "Usage history unavailable · Showing ")
    for _ = 1, 9 do
      if not jobs.allowanceclaude:running() then break end
      finish(app, "allowanceclaude", { windows = {}, billing = "unavailable",
        quota_note = "Rate limited · refresh later" })
      poll(app, 30)
    end
    has(screen(app), "13% left", "Rate limited · refresh later · Showing ")
  end)

  it("says what failed when there is no earlier answer", function()
    local app = start()
    app:handle("down")
    finish(app, "allowanceclaude", plan)
    has(fail(app, "historyclaude"), "Usage history unavailable", "13% left")
    lacks(screen(app), "Showing")
  end)

  it("keeps the agents when it cannot look for them again", function()
    local app = loaded()
    refresh(app)
    has(fail(app, "detect"), "11.2B", "Could not detect agents")
    refresh(app)
    lacks(finish(app, "detect", { agents = { "codex", "claude" }, checked_at = stamp }), "Could not detect agents")
    refresh(app)
    has(finish(app, "detect", { agents = json.array(), checked_at = stamp }), "No supported agents found")
  end)

  it("says when it could not look for agents at all", function()
    local app = launch()
    screen(app)
    poll(app)
    has(fail(app, "detect"), "Usage scan unavailable")
  end)

  it("shows one agent in full", function()
    local app = launch({ detail_agent = "claude" })
    assert.equal("agent-usage-detail", app.status.id)
    assert(not app.focus.columns and not app.focus.rows)
    quiet(screen(app))
    assert.equal(0, #jobs)
    poll(app)
    assert.equal(2, #jobs)
    assert.is_true(jobs.detailclaude:running() and jobs.allowanceclaude:running())
    local pending = finish(app, "allowanceclaude", plan)
    has(pending, "Allowance")
    quiet(pending)
    local frame = finish(app, "detailclaude", report())
    quiet(frame)
    local first, second = frame:match("^([^\n]*)\n([^\n]*)")
    has(first, ui.padded_icon("claude") .. "Today 1.5K", "Month 11.2B", "Local")
    assert.is_nil(second:find("%S"))
    has(frame, "Last 30 days", "7-day pace", "By hour", "+100.0%", "05:00",
      ui.padded_icon("time") .. "Updated", "Fable · 7d")
    has(app:selection_value(), "05:00\t800000", "0% left")
    app:handle("copy")
    poll(app)
    assert.equal(app:selection_value(), host.clipboard)
    lacks(host.clipboard, "╭")
    local _, caret = app:frame(100, 32)
    assert(not caret, "No text cursor in detail reports")
    for _, width in ipairs({ 1, 8, 18, 23, 32, 46, 50, 75, 120 }) do screen(app, width, 17) end
    has(screen(app, 32, 17), "13% left")
    app:handle("last")
    has(screen(app, 32, 17), "By hour")
    assert(app.focus.top > 1 and app.focus.bar)
    app:handle("first")
    screen(app, 100, 32)
    app:handle("click", 9, 98)
    has(screen(app, 100, 32), "1,500 tokens")
  end)

  it("keeps the gauges of one agent when their refresh fails, and stops its reads on close", function()
    local app = launch({ detail_agent = "claude" })
    screen(app)
    poll(app)
    finish(app, "allowanceclaude", plan)
    finish(app, "detailclaude", report())
    refresh(app)
    has(screen(app), "Last 30 days")
    has(fail(app, "allowanceclaude"), "Allowance unavailable · Showing ", "13% left", "Last 30 days")
    app:handle("quit")
    app:shutdown()
    assert.is_true(jobs.detailclaude.killed)
    assert.is_true(app.closed)
  end)
end)
