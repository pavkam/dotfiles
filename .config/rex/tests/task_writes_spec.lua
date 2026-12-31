-- Block and cancel from the board, and who a handover names, drawn by the real
-- Tasks viewer against a fake Rex host. Nothing here reaches a board or a pane.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")

describe("Board writes", function()
  local page, host, item, items, event, writes, jobs, waiting, slow, revision, requests, drawing

  local function frame(w, h)
    w, h = w or 100, h or 26
    drawing = true
    local lines = page:frame(w, h)
    drawing = false
    for i = 1, h do lines[i] = (lines[i] or ""):gsub("\27%[[%d;]*m", "") end
    return table.concat(lines, "\n")
  end

  local function settle()
    for _ = 1, 4 do
      -- A changed tab waits a moment before it reads.
      page:poll_work(os.clock() + 1)
      frame()
    end
    return frame()
  end

  local function open(args)
    args.store, args.source_block, args.board = "store", "fixture", "local"
    page = tasks.launch(ui, host, args)
    return settle()
  end

  local function press(raw)
    page:handle(assert(page:binding(raw)))
    return settle()
  end

  local function finish(result)
    jobs[#jobs].result = result
    return settle()
  end

  before_each(function()
    writes, jobs, items, waiting, slow, revision, requests, drawing = {}, {}, nil, true, false, 1, {}, false
    item = { id = 8, kind = "task", title = "Release", description = "Ship it", effective_status = "todo",
      status = "todo", project = 1, lane = 3, parent = 3, version = 18, agent = "Planner", block_id = "block:planner",
      pane_name = "", owner_agent = "", owner_block = "" }
    event = { id = 5, item = 8, subject_id = 8, kind = "task", action = "state", summary = "Handed over",
      at = "2026-01-02T12:34:56Z", agent = "Lead", block_id = "block:lead", pane_name = "", pane_program = "claude",
      parent = 3, changes = {
        owner_agent = { before = "First", after = "Second" },
        owner_block = { before = "block:first", after = "block:second" },
      } }
    host = { session_id = "test", block_id = "viewer",
      json = { encode = function(value) return value end, decode = function(value) return value end },
      session = { list_blocks = function() return { blocks = {} } end },
      block = { call = function() return {} end },
      call = function() return {} end,
      exec = { start = function(argv, options)
        assert.is_false(drawing, "A frame started a command")
        local request = options and options.stdin
        local op = type(request) == "table" and request.op
        local job = { argv = argv }
        if op then requests[#requests + 1] = request end
        -- A request with a revision waits until the board changes.
        function job.running()
          return op == "block" and not job.result or (op == "revision" or op == "screen" and request.since) and waiting
            or op == "screen" and slow
        end
        function job.kill() assert(op ~= "block", "A write must not be cancelled") end
        function job.wait()
          if op == "block" then return job.result end
          if argv[1] == "rex" then return { ok = false, stderr = "no open block has ID" } end
          return { ok = true, stdout = op == "screen"
            and { revision = revision, item = not items and item or nil, items = items } or event }
        end
        if op == "block" then writes[#writes + 1], jobs[#jobs + 1] = request, job end
        return job
      end } }
  end)

  it("keeps the board usable during a write, and sends one at a time", function()
    assert.matches("Release", open{ record_id = 8, record_kind = "task" })
    press("\2")
    assert.are.equal(1, #writes)
    assert.are.equal(18, writes[1].version)
    -- The pane still answers: a second write has to wait, and another tab opens.
    assert.matches("Wait for the last change", press("\2"))
    page:handle("tab")
    assert.not_matches("Ship it", settle())
    page:handle("backtab")
    assert.matches("Ship it", settle())
    assert.are.equal(1, #writes)
    item.version, item.status, item.effective_status = 19, "blocked", "blocked"
    finish({ ok = true, stdout = { id = 8 } })
    assert.is_false(ui.saving(page))
  end)

  it("shows why a write failed and never repeats it", function()
    open{ record_id = 8, record_kind = "task" }
    press("\2")
    assert.matches("Version changed", finish({ ok = false, stderr = "Version changed" }))
    settle()
    assert.are.equal(1, #writes)
  end)

  it("keeps the reason of a failed write when the waiting board answers", function()
    open{ record_id = 8, record_kind = "task" }
    page:on_tick(os.time() + 3)
    settle()
    press("\2")
    assert.matches("Block #8: Version changed", finish({ ok = false, stderr = "Version changed" }))
    waiting, revision, item.version, item.title = false, 2, 19, "Release it"
    page:on_tick(os.time() + 6)
    local screen = settle()
    assert.matches("Release it", screen)
    assert.matches("Block #8: Version changed", screen)
  end)

  it("keeps a fold that was made while a write runs", function()
    items = {
      { id = 1, kind = "project", title = "Garden", total = 1, completed = 0, effective_status = "todo", version = 1 },
      { id = 3, kind = "lane", title = "Beds", parent = 1, project = 1, total = 1, completed = 0,
        effective_status = "todo", version = 1 },
      { id = 8, kind = "task", title = "Release", parent = 3, lane = 3, project = 1, version = 18,
        effective_status = "todo", status = "todo", agent = "Planner", block_id = "block:planner" },
    }
    open{}
    page.focus:select_id(8)
    press("\2")
    assert.are.equal(1, #writes)
    page.focus:select_id(1)
    -- The write ends before the board has answered with the new fold.
    slow = true
    page:handle("left")
    jobs[#jobs].result = { ok = true, stdout = { id = 8 } }
    settle()
    assert.is_false(ui.saving(page))
    slow = false
    settle()
    local last
    for _, request in ipairs(requests) do
      if request.op == "screen" then last = request end
    end
    assert.are.equal("1", last.folded)
    assert.matches("▸", settle())
  end)

  it("shows both sides of a handover with the harness that was recorded for each", function()
    event.changes.owner_program = { before = "claude", after = "codex" }
    local screen = open{ event_id = 5 }
    local both = ui.identity("First", "claude") .. " → " .. ui.identity("Second", "codex")
    assert.truthy(screen:find(both, 1, true), screen)
    -- Copied text has the names only.
    page:handle("select_all")
    assert.truthy(page.focus:selected_text():find("First → Second", 1, true))
  end)

  it("names a side without a recorded harness, and asks nobody", function()
    -- The program did not change, so the event does not say which one it was.
    item.owner_agent, item.owner_program = "Second", "codex"
    local screen = open{ event_id = 5 }
    assert.truthy(screen:find("First → Second", 1, true), screen)
    event.changes.owner_agent = { before = "First", after = "" }
    event.changes.owner_program = { before = "claude", after = "" }
    assert.truthy(open{ event_id = 5 }:find(ui.identity("First", "claude") .. " (removed)", 1, true))
  end)
end)
