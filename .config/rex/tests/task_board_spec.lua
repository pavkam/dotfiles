-- The board's own reads: tabs, folds, more rows, news, failures and recovery.
-- Drawn by the real viewer against a fake Rex host with its own clock. Nothing
-- here reaches a board or a pane.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")

describe("A task board", function()
  local page, host, clock, board, jobs, drawing

  local function copy(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for name, field in pairs(value) do result[name] = copy(field) end
    return result
  end

  -- What the store would answer to this request now.
  local function answer(request)
    if board.broken then return { ok = false, stderr = board.broken, timed_out = board.slow } end
    local reply = { revision = board.revision, stamp = "s" .. board.revision, route = { origin = "hub" },
      deleted = board.deleted }
    if request.since and request.since ~= board.revision then reply.activity = board.activity end
    if request.op == "list" then return { ok = true, stdout = { items = {} } } end
    if request.since == board.revision then return { ok = true, stdout = reply } end
    local rows, first = {}, 1
    for _, row in ipairs(board[request.tab] or {}) do
      local folded = request.folded and (request.folded == tostring(row.parent) or row.lane
        and request.folded:find("1", 1, true))
      if not folded and not (request.hide_finished and row.effective_status == "done") then rows[#rows + 1] = row end
    end
    for i, row in ipairs(rows) do if row.id == request.cursor then first = i + 1 end end
    reply.items = {}
    for i = first, math.min(#rows, first + (request.limit or 100) - 1) do reply.items[#reply.items + 1] = rows[i] end
    local last = reply.items[#reply.items]
    if last and last ~= rows[#rows] then reply.next_cursor = last.id end
    for _, row in ipairs(board.tree) do if row.id == request.id then reply.item = row end end
    return { ok = true, stdout = copy(reply) }
  end

  local function draw(w, h)
    drawing = true
    local lines = page:frame(w or 100, h or 24)
    drawing = false
    for i, line in ipairs(lines) do lines[i] = line:gsub("\27%[[%d;]*m", "") end
    return table.concat(lines, "\n")
  end
  local function pass(seconds)
    clock = clock + (seconds or 0)
    page:poll_work(clock)
    page:expire_notice(clock)
    local screen = draw()
    if page.on_paint then page:on_paint() end
    return screen
  end
  local function settle(seconds)
    pass(seconds)
    for _ = 1, 5 do pass(0.05) end
    return draw()
  end
  local function press(key)
    page:handle(key)
    return draw()
  end
  local function running(since)
    local found = {}
    for _, job in ipairs(jobs) do
      local open = not job.killed and not job.done and job.running()
      if open and job.request.op == "screen" and (job.request.since ~= nil) == since then
        found[#found + 1] = job
      end
    end
    return found
  end
  local function asked()
    local found = {}
    for _, job in ipairs(jobs) do
      if job.request.op == "screen" and not job.request.since then found[#found + 1] = job end
    end
    return found
  end

  local function task(id, title, status)
    return { id = id, kind = "task", title = title, parent = 3, lane = 3, project = 1, version = 1, priority = 0,
      effective_status = status or "todo", status = status or "todo", agent = "Planner", block_id = "block:planner",
      owner_agent = "", owner_block = "", item = id, action = "created", changes = {}, at = "2026-01-02T12:34:56Z" }
  end

  local notice_clock = ui.notice_clock
  after_each(function() ui.notice_clock = notice_clock end)
  before_each(function()
    ui.notice_clock = function() return clock end
    clock, jobs, drawing = os.clock(), {}, false
    board = { revision = 1, tree = {
      { id = 1, kind = "project", title = "Garden", total = 1, completed = 0, effective_status = "open", version = 1 },
      { id = 3, kind = "lane", title = "Beds", parent = 1, project = 1, total = 3, completed = 1,
        effective_status = "open", version = 1 },
      task(8, "Dig"), task(9, "Plant"), task(10, "Rake", "done") },
      history = { task(20, "An event") }, ready = { task(8, "Dig") } }
    host = { session_id = "test", block_id = "viewer",
      json = { encode = function(value) return value end, decode = function(value) return value end },
      session = { list_blocks = function() return { blocks = {} } end },
      block = { call = function() return {} end },
      call = function() return {} end,
      exec = { start = function(argv, options)
        assert.is_false(drawing, "A frame started a command")
        local request = options and options.stdin or { op = "command" }
        local job = { request = request, argv = argv }
        jobs[#jobs + 1] = job
        function job.running()
          if job.killed or job.done then return false end
          if request.op == "command" then return job.target == nil end
          if request.since and not board.broken and not job.ended then return request.since == board.revision end
          job.ended = request.since ~= nil -- A wait that failed stays failed.
          return board.busy == true
        end
        function job.kill() job.killed = true end
        function job.wait()
          job.done = true
          if request.op == "command" then return job.target end
          return answer(request)
        end
        return job
      end } }
  end)

  local function open(args)
    args = args or {}
    args.store, args.source_block, args.board = "store", "fixture", args.board or "local"
    page = tasks.launch(ui, host, args)
    return settle()
  end

  it("shows a Mesh assignment at both widths and copies the selected task", function()
    board.tree[3].assignee = "dev-00112233-0000-0000-0000-000000000000@lab"
    board.tree[4].assignee = "human@hub"
    local screen = open()
    assert.matches("Assigned to dev@lab", screen)
    assert.not_matches("00112233", screen)
    local y = 0
    for line in screen:gmatch("[^\n]*\n?") do
      y = y + 1
      if line:find("dev@lab") then break end
    end
    page:handle("click", y, 16)
    assert.are.equal("task #8 Dig", page:selection_value())
    press("down")
    assert.are.equal("task #9 Plant", page:selection_value())
    assert.matches("human@hub", draw(36, 12))
    assert.are.equal("task #9 Plant", page:selection_value())
  end)

  it("reads once, then waits for news without showing work", function()
    local screen = open()
    assert.matches("Dig", screen)
    assert.are.equal(1, #asked())
    local waits = running(true)
    assert.are.equal(1, #waits)
    assert.are.equal("s1", waits[1].request.stamp)
    assert.are.equal(50, waits[1].request.timeout)
    assert.is_false(page:working(clock + 5))
    settle(20)
    assert.are.equal(1, #asked())
    assert.are.equal(1, #running(true))
  end)

  it("shows work while it reads, and keeps the rows", function()
    open()
    board.busy = true
    press("refresh")
    local screen = settle(1)
    assert.is_true(page:working(clock))
    assert.matches("Dig", screen)
    board.busy = nil
    settle()
    assert.is_false(page:working(clock))
  end)

  it("takes news as the first rows, marks what changed and announces it once", function()
    open()
    page.focus:select_id(9)
    board.revision, board.tree[3].title = 2, "Dig deeper"
    board.activity = { summary = "Edited task", subject_id = 8, subject_title = "Dig deeper", agent = "Builder" }
    local screen = settle()
    assert.matches("Dig deeper", screen)
    assert.matches("Edited task #8", screen)
    -- The reply that brought the news has the rows, so nothing is read twice.
    assert.are.equal(1, #asked())
    assert.are.same({ 8 }, page.focus:changed_rows())
    assert.are.equal(9, page.focus:current().id)
    local time = os.time
    local later = stub(os, "time", function() return time() + 60 end)
    page:on_tick(os.time())
    press("refresh")
    screen = settle()
    later:revert()
    assert.not_matches("Edited task #8", screen)
  end)

  it("shows a known tab at once, reads it when it stays, and drops the read it left", function()
    open()
    press("tab")
    assert.are.equal(1, #asked())
    assert.matches("task #20", settle(1))
    assert.are.equal("history", asked()[2].request.tab)
    press("backtab")
    assert.matches("Dig", draw())
    -- Two quick steps read only the last tab.
    local before = #asked()
    press("tab")
    press("tab")
    settle(1)
    assert.are.equal(before + 1, #asked())
    assert.are.equal("ready", asked()[#asked()].request.tab)
    -- Only the tab on screen waits for news.
    local waits = running(true)
    assert.are.equal(1, #waits)
    assert.are.equal("ready", waits[1].request.tab)
  end)

  it("ignores the late reply of a tab that was left", function()
    open()
    board.busy = true
    press("tab")
    settle(1)
    local late = running(false)
    assert.are.equal(1, #late)
    press("backtab")
    assert.is_true(late[1].killed)
    board.busy = nil
    local screen = settle(1)
    assert.matches("Dig", screen)
    assert.not_matches("task #20", screen)
  end)

  it("folds when the rows are here, and keeps the old fold after a failure", function()
    open()
    page.focus:select_id(3)
    press("left")
    assert.matches("Dig", draw())
    local screen = settle()
    assert.not_matches("Dig", screen)
    assert.matches("▸", screen)
    press("right")
    assert.matches("Dig", settle())
    board.broken = "Offline"
    page.focus:select_id(1)
    press("left")
    screen = settle()
    assert.matches("Offline", screen)
    assert.matches("Dig", screen)
    assert.not_matches("▸", screen)
    board.broken = nil
    screen = settle(12)
    assert.matches("Dig", screen)
    assert.not_matches("Offline", screen)
  end)

  it("keeps rows through a failed refresh and recovers by itself", function()
    open()
    -- Only this read fails. The open wait knows nothing of it, and must not
    -- leave the failure on screen until the next change.
    local start = host.exec.start
    host.exec.start = function(argv, options)
      local job = start(argv, options)
      if not job.request.since then
        job.wait = function() job.done = true return { ok = false, stderr = "Offline" } end
      end
      return job
    end
    press("refresh")
    local screen = settle()
    assert.matches("Offline", screen)
    assert.matches("R to retry", screen)
    assert.matches("Dig", screen)
    host.exec.start = start
    screen = settle(12)
    assert.not_matches("Offline", screen)
    assert.matches("Dig", screen)
    settle(2)
    assert.are.equal(1, #running(true))
  end)

  it("recovers by itself after several refreshes failed for the same reason", function()
    open()
    board.broken = "Offline"
    for _ = 1, 3 do
      press("refresh")
      assert.matches("Offline", settle())
    end
    board.broken = nil
    local screen
    for _ = 1, 4 do screen = settle(12) end
    assert.not_matches("Offline", screen)
    assert.are.equal(1, #running(true))
  end)

  it("recovers when only the wait for news failed", function()
    open()
    board.broken = "Offline"
    assert.matches("Offline", settle())
    board.broken = nil
    local screen = settle(12)
    assert.not_matches("Offline", screen)
    settle(2)
    assert.are.equal(1, #running(true))
  end)

  it("asks again after a slow first read, but not after a refusal", function()
    board.broken, board.slow = "", true
    assert.matches("Task board took too long", open())
    board.broken, board.slow = nil, nil
    assert.matches("Dig", settle(3))
    jobs = {}
    host.exec.start = (function(start) return function(...) return start(...) end end)(host.exec.start)
    board.broken = "Unknown board"
    open{ board = "elsewhere" }
    local before = #jobs
    local screen = settle(30)
    assert.matches("Unknown board", screen)
    assert.matches("Board unavailable", screen)
    assert.are.equal(before, #jobs)
    board.broken = nil
    press("refresh")
    assert.matches("Dig", settle())
  end)

  it("keeps trying a connection that failed, also after a refresh by hand, but not a rejected key", function()
    local refused = "SSH to hub failed. Check the board before retrying a write. ssh: Connection refused"
    board.broken = refused
    assert.matches("connection refused", open())
    for _ = 1, 3 do
      press("refresh")
      assert.matches("connection refused", settle())
    end
    local before = #asked()
    settle(301)
    assert.is_true(#asked() > before)
    -- Each failure doubles the pause, so a computer that is off is not asked every second.
    before = #asked()
    for _ = 1, 20 do pass(1) end
    assert.is_true(#asked() - before <= 2, #asked() - before .. " requests in 20 seconds")
    board.broken = nil
    assert.matches("Dig", settle(301))

    page:shutdown()
    board.broken = "builder@hub: Permission denied (publickey). Connection closed by hub"
    open{ board = "elsewhere" }
    before = #jobs
    settle(120)
    assert.are.equal(before, #jobs)
  end)

  it("reads the next rows after the paint, and starts over when the board changed", function()
    for id = 11, 60 do board.tree[#board.tree + 1] = task(id, "Row " .. id) end
    open()
    assert.are.equal(25, #page.focus.items)
    page.focus:select_id(page.focus.items[25].id)
    draw()
    page:on_paint()
    local screen = settle()
    assert.are.equal(50, #page.focus.items)
    assert.are.equal(25, asked()[2].request.limit)
    assert.matches("Row", screen)
    for i, item in ipairs(page.focus.items) do assert.are.equal(board.tree[i].id, item.id) end
    -- A change between two batches must not mix two states of the board.
    board.revision, board.tree[3].title = 2, "Dig deeper"
    page.focus:select_id(page.focus.items[50].id)
    draw()
    page:on_paint()
    settle()
    assert.are.equal("Dig deeper", page.focus.items[3].title)
  end)

  it("filters finished work, and never shows rows from before a deletion", function()
    assert.matches("Rake", open())
    press("tab")
    assert.matches("task #20", settle(1))
    press("backtab")
    settle(1)
    press("toggle_finished")
    local screen = settle(1)
    assert.is_true(asked()[#asked()].request.hide_finished)
    assert.not_matches("Rake", screen)
    press("toggle_finished")
    settle(1)
    board.revision, board.tree, board.history = 2, {}, {}
    settle()
    board.busy = true
    press("tab")
    assert.not_matches("task #20", settle(1))
    board.busy = nil
    assert.not_matches("task #20", settle(1))
  end)

  it("finds the board of an ssh pane once for all tabs", function()
    local before = _G.rex
    rawset(_G, "rex", host)
    finally(function() rawset(_G, "rex", before) end)
    open{ ssh = { id = "ssh-pid:22", fg_pid = 22, kind = "ssh", label = "box" } }
    assert.are.equal(1, #jobs)
    press("tab")
    assert.not_matches("task #20", settle(1))
    assert.are.equal(1, #jobs)
    jobs[1].target = { ok = false, stderr = "SSH offline" }
    assert.matches("SSH offline", settle())
    settle(60)
    assert.are.equal(1, #jobs)
    press("refresh")
    settle()
    assert.are.equal(2, #jobs)
    -- A connection that failed is tried again without a key.
    jobs[2].target = { ok = false, stderr = "ssh: connect to host box port 22: Connection refused" }
    assert.matches("connection refused", settle())
    settle(45)
    assert.are.equal(3, #jobs)
    jobs[3].target = { ok = true, stdout = { host = "box", path = "/garden", id = "ssh:box" } }
    assert.matches("task #20", settle(1))
    assert.are.equal("/garden", asked()[1].request.repository.path)
    assert.are.equal("history", asked()[1].request.tab)
  end)

  it("says that it is loading during a slow first read, under the title it was opened with", function()
    board.busy = true
    for _, args in ipairs({ {}, { record_id = 8, record_kind = "task", record_title = "Dig" },
      { collection = "decisions", project = 1 } }) do
      local screen = open(args)
      assert.matches("Loading…", screen)
      if args.record_title then
        assert.matches("Dig", screen)
        assert.matches("#8", screen)
      end
      for _, size in ipairs({ { 20, 6 }, { 46, 14 } }) do assert.matches("Loading", draw(size[1], size[2])) end
      page:shutdown()
    end
    board.busy = nil
    assert.not_matches("Loading", open())
    press("tab")
    assert.not_matches("Loading", settle(1))
  end)

  it("keeps what each tab showed when the board goes away, and recovers on both", function()
    open{ record_id = 8, record_kind = "task" }
    local screen = settle(1)
    assert.matches("Dig", screen)
    local details = page.body
    board.broken = "Offline"
    press("refresh")
    assert.matches("Dig", settle())
    press("tab")
    assert.matches("Board unavailable", settle(1))
    press("backtab")
    screen = settle(1)
    assert.matches("Dig", screen)
    assert.matches("Offline", screen)
    assert.not_matches("Board unavailable", screen)
    assert.are.equal(details, page.body)
    board.broken = nil
    assert.not_matches("Offline", settle(12))
    assert.matches("Dig", draw())
  end)

  it("keeps the rows of a reloaded viewer while the board cannot be read", function()
    open()
    local cached = page:reload_state()
    board.broken = "Offline"
    ui.reload_state = cached
    local ok, screen = pcall(open)
    ui.reload_state = nil
    assert.is_true(ok, screen)
    assert.matches("Dig", screen)
    assert.matches("Offline", screen)
    board.broken = nil
    assert.not_matches("Offline", settle(12))
  end)

  it("asks every 30 seconds while its pane is hidden, and at once when it shows again", function()
    local hidden, pane_hidden = true, ui.pane_hidden
    ui.pane_hidden = function() return hidden end
    finally(function() ui.pane_hidden = pane_hidden end)
    open()
    board.revision, board.tree[3].title = 2, "Dig deeper"
    assert.matches("Dig deeper", settle())
    -- The news has ended the wait. The next one starts with the slow rhythm.
    assert.are.equal(0, #running(true))
    settle(20)
    assert.are.equal(0, #running(true))
    settle(12)
    assert.are.equal(1, #running(true))
    board.revision, board.tree[3].title = 3, "Dig even deeper"
    settle()
    assert.are.equal(0, #running(true))
    hidden = false
    settle(2)
    assert.are.equal(1, #running(true))
  end)

  it("shows the board it finds in the pane's own folder, and looks for it once", function()
    local start = host.exec.start
    host.exec.start = function(argv, options)
      local job = start(argv, options)
      local wait = job.wait
      job.wait = function()
        local result = wait()
        if job.request.locate then result.stdout.located = { repository = "/garden", reason = "folder" } end
        return result
      end
      return job
    end
    assert.matches("Dig", open{ directory = "/garden", locate = true })
    assert.are.equal(1, #asked())
    press("refresh")
    assert.matches("Dig", settle())
    assert.is_nil(asked()[2].request.locate)
  end)

  it("keeps the recipient of a decision readable, before the count and the project", function()
    local ask = task(8, "Release", "needs decision")
    ask.project_title, ask.destination = "Website relaunch in spring", "lead"
    ask.decision_questions = { { type = "text", prompt = "When?" }, { type = "text", prompt = "Where?" } }
    ask.coordinator = { agent = "planner-lead", block_id = "block:lead", pane_program = "claude" }
    board.decisions = { ask }
    open{ collection = "decisions", project = 1 }
    for _, width in ipairs({ 20, 24, 32, 46, 60, 100 }) do
      assert.matches("planner%-lead", draw(width, 16), "At " .. width)
    end
    assert.matches("2 questions", draw(100, 16))
    assert.is_nil(draw(46, 16):find("questions", 1, true))
    assert.matches("Website", draw(46, 16))
  end)

  it("stops reading and waiting when it closes", function()
    open()
    board.busy = true
    press("refresh")
    pass(0.05)
    page:shutdown()
    for _, job in ipairs(jobs) do assert.is_true(job.done or job.killed or false) end
  end)

  it("reads the details and comments of a record the same way", function()
    board.comments = { { id = 30, kind = "comment", description = "Looks good", parent = 8, project = 1, lane = 3,
      agent = "Planner", block_id = "block:planner", effective_status = "", status = "", version = 1 } }
    board.work = board.comments
    board.tree[3].description = "Two spades deep"
    assert.matches("Two spades deep", open{ record_id = 8, record_kind = "task" })
    board.revision, board.tree[3].description = 2, "Three spades deep"
    assert.matches("Three spades deep", settle())
    board.broken = "Offline"
    press("refresh")
    local screen = settle()
    assert.matches("Three spades deep", screen)
    assert.matches("Offline", screen)
    board.broken = nil
    assert.not_matches("Offline", settle(12))
    press("tab")
    assert.matches("Looks good", settle(1))
    assert.are.equal(1, #running(true))
  end)
end)
