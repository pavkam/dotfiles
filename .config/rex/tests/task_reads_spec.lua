-- Background reads of the Tasks board, drawn by the real viewer against a fake
-- Rex host. Nothing here reaches a board or a pane.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")

describe("Lane totals", function()
  local page, host, revision, lanes, lists, drawing

  local function settle()
    local lines
    for _ = 1, 4 do
      page:on_tick(os.time() + 3)
      page:poll_work(os.clock() + 1)
      drawing = true
      lines = page:frame(100, 20)
      drawing = false
    end
    for i, line in ipairs(lines) do lines[i] = line:gsub("\27%[[%d;]*m", "") end
    return table.concat(lines, "\n")
  end

  before_each(function()
    revision, lists, drawing = 1, 0, false
    lanes = { ok = true, stdout = { items = {
      { id = 3, parent = 1, title = "Beds", completed = 1, total = 3 },
      { id = 4, parent = 1, title = "Paths", completed = 1, total = 1 },
    } } }
    local items = {
      -- Two lanes, of which the first page has one.
      { id = 1, kind = "project", title = "Garden", total = 2, completed = 0, effective_status = "open", version = 1 },
      { id = 3, kind = "lane", title = "Beds", parent = 1, project = 1, total = 3, completed = 1,
        effective_status = "open", version = 1 },
    }
    host = { session_id = "test", block_id = "viewer",
      json = { encode = function(value) return value end, decode = function(value) return value end },
      session = { list_blocks = function() return { blocks = {} } end },
      block = { call = function() return {} end },
      call = function() return {} end,
      exec = { start = function(_, options)
        assert.is_false(drawing, "A frame started a command")
        local request = options and options.stdin or {}
        if request.op == "list" then lists = lists + 1 end
        local since, answer = request.since, nil
        return { kill = function() end,
          running = function() return since ~= nil and since == revision end,
          wait = function()
            if request.op == "list" then answer = lanes
            else answer = { ok = true, stdout = { revision = revision, items = items } } end
            return answer
          end }
      end } }
    page = tasks.launch(ui, host, { store = "store", source_block = "fixture", board = "local" })
  end)

  it("counts every task of a project with one read for each revision", function()
    settle()
    assert.are.equal(1, lists)
    local screen = settle()
    assert.matches("2/4", screen)
    assert.are.equal(1, lists)
    revision = 2
    settle()
    assert.are.equal(2, lists)
  end)

  it("keeps the board and waits for the next revision after a failure", function()
    lanes = { ok = false, stderr = "Offline" }
    assert.matches("Garden", settle())
    local screen = settle()
    assert.are.equal(1, lists)
    assert.not_matches("Offline", screen)
    assert.not_matches("2/4", screen)
    revision = 2
    settle()
    assert.are.equal(2, lists)
  end)
end)

-- A board that keeps a request with a known revision open until it changes.
describe("Open History events and attachments", function()
  local page, host, clock, board, requests, waiting, drawing, reader

  local function copy(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for name, field in pairs(value) do result[name] = copy(field) end
    return result
  end

  -- One turn of the run loop, seconds later.
  local function pass(seconds)
    clock = clock + (seconds or 0)
    page:poll_work(clock)
    drawing = true
    local lines = page:frame(90, 22)
    drawing = false
    for i, line in ipairs(lines) do lines[i] = line:gsub("\27%[[%d;]*m", "") end
    return table.concat(lines, "\n")
  end
  local function settle(seconds)
    pass(seconds)
    for _ = 1, 3 do pass() end
    return pass()
  end
  local function count(op, since)
    local found = 0
    for _, request in ipairs(requests) do
      if request.op == op and (request.since ~= nil) == since then found = found + 1 end
    end
    return found
  end

  before_each(function()
    clock, requests, waiting, drawing = os.clock(), {}, 0, false
    board = { revision = 1, broken = nil,
      event = { id = 5, item = 8, kind = "task", action = "updated", agent = "Planner", pane_program = "codex",
        block_id = "block:planner", at = "2026-01-02T12:34:56Z", parent = 3,
        changes = { title = { before = "Old title", after = "New title" } } },
      artifacts = { { id = 2, item = 8, kind = "report", title = "Test report", location = "docs/report.md",
        agent = "Planner", block_id = "block:planner", pane_program = "codex", description = "All passed." } } }
    host = { session_id = "test", block_id = "viewer",
      json = { encode = function(value) return value end, decode = function(value) return value end },
      session = { list_blocks = function() return { blocks = {} } end },
      block = { call = function() return {} end },
      call = function() return {} end,
      exec = { start = function(_, options)
        assert.is_false(drawing, "A frame started a command")
        local request = options and options.stdin or {}
        requests[#requests + 1] = request
        -- Count what the open reader waits for, not the board below it.
        local held = request.since ~= nil
        if held and request.op == "screen" and request.limit > 1 then
          return { kill = function() end, running = function() return true end }
        end
        if held then waiting = waiting + 1 end
        local job = {}
        function job.running() return held and request.since == board.revision and not board.broken end
        function job.kill() if held then waiting, held = waiting - 1, false end end
        function job.wait()
          if held then waiting = waiting - 1 end
          if board.broken then return { ok = false, stderr = board.broken } end
          local reply = { revision = board.revision, activity = board.activity, deleted = board.deleted,
            route = { origin = "hub" } }
          if request.op == "event" then
            for name, field in pairs(board.event) do reply[name] = field end
          elseif request.tab == "artifacts" then reply.items = board.artifacts
          elseif request.op == "screen" then
            reply.items, reply.item = {}, { id = 8, kind = "task", title = "Release", description = "Ship it",
              effective_status = "todo", status = "todo", project = 1, lane = 3, parent = 3, version = 1 }
          end
          return { ok = true, stdout = copy(reply) }
        end
        return job
      end } }
  end)

  local function open_event()
    page = tasks.launch(ui, host, { store = "store", source_block = "fixture", board = "local", event_id = 5 })
    reader = page
    return settle()
  end
  local function open_artifact()
    page = tasks.launch(ui, host, { store = "store", source_block = "fixture", board = "local", record_id = 8,
      record_kind = "task", collection = "artifacts" })
    page:poll_read()
    settle()
    page:on_tick(os.time())
    page:poll_read()
    settle()
    page:handle("open")
    reader = page.pages[1]
    return settle()
  end

  it("shows an event once and then waits for news without showing work", function()
    assert.matches("New title", open_event())
    assert.are.equal(1, count("event", false))
    assert.are.equal(1, waiting)
    assert.is_false(reader:observed("news").fetching)
    board.revision = 2
    board.activity = { summary = "Claimed task", subject_id = 8, subject_title = "Release", agent = "Builder" }
    assert.matches("Claimed task #8", settle())
    -- The event is history: news of its task doesn't read it again.
    assert.are.equal(1, count("event", false))
    settle(2)
    assert.are.equal(1, waiting)
  end)

  it("reads the event again on Ctrl+R while it waits, and keeps it when that fails", function()
    open_event()
    board.broken = "Offline"
    page:handle("refresh")
    local screen = settle()
    assert.are.equal(2, count("event", false))
    assert.matches("Offline", screen)
    assert.matches("New title", screen)
    board.broken = nil
    page:handle("refresh")
    screen = settle()
    assert.not_matches("Offline", screen)
    assert.matches("New title", screen)
  end)

  it("closes an event whose project was deleted", function()
    open_event()
    board.revision, board.deleted = 2, true
    settle()
    assert.is_true(page.closed)
  end)

  it("follows an open attachment, and never shows another one in its place", function()
    assert.matches("All passed", open_artifact())
    assert.are.equal(1, waiting)
    board.revision, board.artifacts[1].description = 2, "Two failed."
    assert.matches("Two failed", settle())
    settle(2)
    board.revision, board.artifacts = 3, { { id = 9, item = 8, kind = "link", title = "Build log",
      location = "build/log", agent = "CI", block_id = "block:ci", description = "" } }
    local screen = settle()
    assert.matches("Artifact no longer attached", screen)
    assert.not_matches("Build log", screen)
  end)

  it("says that the board is back as soon as it answers, without a change", function()
    for _, open in ipairs({ open_event, open_artifact }) do
      open()
      board.broken = "Offline"
      assert.matches("Offline", settle())
      board.broken = nil
      local screen = settle(12)
      assert.not_matches("Offline", screen)
      -- Then it waits again instead of asking all the time.
      settle(12)
      assert.are.equal(1, waiting)
      page:shutdown()
      waiting = 0
    end
  end)

  it("loads by itself when the board was away at first", function()
    board.broken = "Offline"
    assert.matches("Offline", open_event())
    board.broken = nil
    local screen = settle(12)
    assert.matches("New title", screen)
    assert.not_matches("Offline", screen)
    -- After that the event is not read again.
    local before = count("event", false)
    settle(60)
    assert.are.equal(before, count("event", false))
  end)

  it("loads an attachment that was first opened during an outage", function()
    open_artifact()
    page:handle("quit")
    board.artifacts[2] = { id = 7, item = 8, kind = "link", title = "Build log", location = "build/log",
      agent = "CI", block_id = "block:ci", pane_program = "codex", description = "Queued" }
    page:handle("refresh")
    page:poll_read()
    settle()
    page.focus:select_id(7)
    board.broken = "Offline"
    page:handle("open")
    assert.matches("Offline", settle())
    board.artifacts = { board.artifacts[2] }
    board.broken, board.revision, board.artifacts[1].description = nil, 2, "Finished"
    local screen = settle(12)
    assert.matches("Finished", screen)
    assert.not_matches("Offline", screen)
  end)

  it("announces news once, also when the attachment is opened again", function()
    open_artifact()
    board.revision = 2
    board.activity = { summary = "Claimed task", subject_id = 8, subject_title = "Release", agent = "Builder" }
    assert.matches("Claimed task #8", settle())
    board.activity = nil
    local time = os.time
    os.time = function() return time() + 60 end -- luacheck: ignore
    page:on_tick(os.time())
    page:handle("quit")
    page:poll_read()
    page:handle("open")
    local screen = settle()
    os.time = time -- luacheck: ignore
    assert.matches("All passed", screen)
    assert.not_matches("Claimed task", screen)
  end)

  it("keeps an attachment readable while the board cannot be read", function()
    open_artifact()
    board.broken = "Offline"
    local screen = settle()
    assert.matches("Offline", screen)
    assert.matches("All passed", screen)
    board.broken, board.revision, board.artifacts[1].description = nil, 2, "Two failed."
    screen = settle(12)
    assert.matches("Two failed", screen)
    assert.not_matches("Offline", screen)
  end)
end)

describe("The machine of the opener's pane", function()
  local follow, page, options

  -- first is what the toolkit knows when the board opens.
  local function open(first)
    ui.host.follow = function(app, opts)
      app.where, options = first, opts
      return first
    end
    page = tasks.launch(ui, { session_id = "test", block_id = "viewer",
      json = { encode = function(value) return value end, decode = function(value) return value end },
      exec = function() return { ok = true, stdout = { revision = 1, items = {} } } end,
    }, { store = "store", source_block = "fixture", board = "local" })
  end
  local function hint()
    local text = {}
    for _, line in ipairs(page:frame(100, 20)) do text[#text + 1] = line:gsub("\27%[[%d;]*m", "") end
    return table.concat(text, "\n")
  end
  local away = { kind = "ssh", id = "ssh:studio", label = "studio" }
  local here = { kind = "local", id = "local", label = "Local" }

  before_each(function() follow = ui.host.follow end)
  after_each(function() ui.host.follow = follow end)

  it("opens before the machine is known, and offers its board when it is", function()
    open({ kind = "pending", id = "pending", label = "Finding host" })
    assert.is_true(options.pending)
    assert.is_nil(page.edit_notice)
    assert.not_matches("F5 Open", hint())
    options.on_change(page, away, page.where)
    assert.matches("The pane is now on studio", page.edit_notice)
    assert.matches("F5 Open", hint())
    options.on_change(page, here, away)
    assert.is_nil(page.edit_notice)
    assert.not_matches("F5 Open", hint())
  end)

  it("uses a machine that is already known", function()
    open(away)
    assert.matches("The pane is now on studio", page.edit_notice)
  end)

  it("takes an unreadable pane for no move, and leaves other notices alone", function()
    open({ kind = "pending", id = "pending", label = "Finding host" })
    page.edit_notice = "Wait for the last change to be saved"
    options.on_change(page, { kind = "unreachable", id = "unreachable" }, page.where)
    assert.matches("Wait for the last change", page.edit_notice)
    assert.not_matches("F5 Open", hint())
    options.on_change(page, here, page.where)
    assert.matches("Wait for the last change", page.edit_notice)
  end)
end)
