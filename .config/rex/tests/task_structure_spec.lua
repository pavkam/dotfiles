-- Merge, compact and lane leads from the Tasks viewer, drawn by the real viewer
-- against a fake Rex host. Nothing here reaches a board or a Mesh agent.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")

describe("Merge, compact and lane leads", function()
  local page, host, items, writes, requests, answers, roster, drawing, revision, refused, old_rex, applied

  local function frame(w, h)
    w, h = w or 110, h or 30
    drawing = true
    local lines = page:frame(w, h)
    drawing = false
    for i = 1, h do lines[i] = (lines[i] or ""):gsub("\27%[[%d;]*m", "") end
    return table.concat(lines, "\n")
  end
  local function settle()
    for _ = 1, 6 do
      page:poll_work(os.clock() + 1)
      frame()
    end
    return frame()
  end
  -- The card over the board, without the board behind it.
  local function card(screen)
    local rows, inside = {}, false
    for line in (screen or frame()):gmatch("[^\n]+") do
      if line:find("╭", 1, true) then inside = true end
      if inside then rows[#rows + 1] = line end
      if line:find("╰", 1, true) then break end
    end
    return table.concat(rows, "\n")
  end
  -- The card's words on one line, as they read.
  local function words(screen)
    local text = card(screen)
    for _, border in ipairs({ "│", "╭", "╰", "─", "╮", "╯" }) do text = text:gsub(border, " ") end
    return (text:gsub("%s+", " "))
  end
  local function top() return page.pages[#page.pages] or page end
  local function press(key)
    top():handle(key)
    return settle()
  end
  local function entry(label)
    for _, action in ipairs(ui.palette_items(page)) do
      if action.label == label then return action end
    end
  end
  local function run(label)
    local action = assert(entry(label), label)
    action.run(page)
    return settle()
  end
  -- The confirmation's default answer is Cancel; Tab moves to the verb.
  local function accept()
    top():handle("tab")
    top():handle("open")
    return settle()
  end
  -- Moves to the row and opens it.
  local function choose(text)
    for _ = 1, 20 do
      local marked
      for line in card():gmatch("[^\n]+") do
        if line:find("❯", 1, true) then marked = line end
      end
      if marked and marked:find(text, 1, true) then break end
      top():handle("down")
      settle()
    end
    return press("open")
  end

  local function open(select, args)
    page = tasks.launch(ui, host, args or { store = "store", source_block = "fixture", board = "local" })
    settle()
    if select then page.focus:select_id(select) end
    settle()
  end

  local function copy(row)
    local out = {}
    for name, value in pairs(row) do out[name] = value end
    return out
  end

  after_each(function() _G.rex = old_rex end)

  before_each(function()
    old_rex = _G.rex
    writes, requests, drawing, revision, refused, applied = {}, {}, false, 1, nil, nil
    roster = { { address = "archon@aelita", agent = "archon", role = "engineering", description = "Coding and repairs" },
      { address = "human@aelita", agent = "human", role = "subscriber", description = "" } }
    items = {
      { id = 1, kind = "project", title = "Garden", total = 2, completed = 0, effective_status = "todo", version = 5 },
      { id = 3, kind = "lane", title = "Beds", parent = 1, project = 1, total = 1, completed = 0,
        effective_status = "todo", version = 6, agent = "Planner", block_id = "block:planner", pane_name = "",
        owner_agent = "", owner_block = "", lead = "archon-01a2d20f-1276-748c-920f-51d9f3eddf9e@aelita" },
      { id = 8, kind = "task", title = "Dig", parent = 3, lane = 3, project = 1, version = 7,
        effective_status = "todo", status = "todo" },
      { id = 4, kind = "lane", title = "Paths", parent = 1, project = 1, total = 1, completed = 0,
        effective_status = "todo", version = 8 },
      { id = 9, kind = "task", title = "Lay stones", parent = 4, lane = 4, project = 1, version = 9,
        effective_status = "todo", status = "todo" },
      { id = 2, kind = "project", title = "Yard", total = 1, completed = 0, effective_status = "todo", version = 11 },
      { id = 20, kind = "project", title = "Shed", total = 1, completed = 1, effective_status = "done", version = 12 },
    }
    answers = {
      merge_projects = { merged = { project = 2, from = 1, lanes = 2, tasks = 2 }, item = { id = 2 } },
      merge_lanes = { merged = { lane = 4, from = 3, tasks = 1 }, item = { id = 4 } },
      compact = { compacted = { project = 1, lanes = 2, tasks = 2,
        removed = { comments = 7, events = 31, artifacts = 0, links = 2, other = 3 } }, dry_run = true },
      give = { id = 3 },
    }
    host = { session_id = "test", block_id = "viewer",
      json = { encode = function(value) return value end, decode = function(value) return value end },
      session = { list_blocks = function() return { blocks = {} } end },
      block = { call = function() return {} end },
      call = function() return {} end,
      exec = { start = function(argv, options)
        assert.is_false(drawing, "A frame started a command")
        local request = options and options.stdin
        local op = type(request) == "table" and request.op
        local job, written = { argv = argv }, answers[op] ~= nil
        if op then requests[#requests + 1] = request end
        function job.running() return false end
        function job.kill() assert(not written or request.dry_run, "A write must not be cancelled") end
        function job.wait()
          if op == "list" then
            local rows = {}
            for _, row in ipairs(items) do
              if row.kind == request.kind and (request.parent == nil or row.parent == request.parent) then
                rows[#rows + 1] = copy(row)
              end
            end
            return { ok = true, stdout = { items = rows, count = #rows } }
          elseif written then
            if not request.dry_run then
              writes[#writes + 1] = request
              if applied and not refused then applied(request) end
            end
            if refused then return { ok = false, stderr = refused } end
            return { ok = true, stdout = answers[op] }
          elseif op == "screen" and request.id then
            for _, row in ipairs(items) do
              if row.id == request.id then return { ok = true, stdout = { revision = revision, item = copy(row) } } end
            end
          elseif op == "screen" then
            return { ok = true, stdout = { revision = revision, items = items } }
          elseif op == "revision" then
            return { ok = true, stdout = { revision = revision } }
          elseif argv[#argv] == "list" and not op then
            return { ok = true, stdout = roster }
          end
          return { ok = false, stderr = "no open block has ID" }
        end
        return job
      end } }
    -- A confirmation card has no host of its own and runs its check on the global one.
    _G.rex = host
  end)

  it("offers merge and compact for a project, merge and a lead for a lane, and nothing for a task", function()
    open(1)
    assert.are.equal("Project", entry("Merge project into…").section)
    assert.are.equal("Project", entry("Compact project…").section)
    assert.is_nil(entry("Merge lane into…"))
    assert.is_nil(entry("Set lane lead…"))
    page.focus:select_id(3)
    settle()
    assert.are.equal("Lane", entry("Merge lane into…").section)
    assert.are.equal("Lane", entry("Set lane lead…").section)
    assert.is_nil(entry("Merge project into…"))
    page.focus:select_id(8)
    settle()
    for _, label in ipairs({ "Merge project into…", "Compact project…", "Merge lane into…", "Set lane lead…" }) do
      assert.is_nil(entry(label))
    end
  end)

  it("shows a lane's lead with the agent glyph wherever the lane is shown", function()
    open(3)
    local screen = frame()
    assert.truthy(screen:find("Lead " .. ui.identity("archon@aelita"), 1, true), screen)
    assert.not_matches("01a2d20f", screen)
    for _, width in ipairs({ 30, 44, 80 }) do
      assert.matches("archon", (frame(width, 30):gsub("\n", " ")))
    end
    open(nil, { store = "store", source_block = "fixture", board = "local", record_id = 3, record_kind = "lane" })
    local details = frame()
    assert.truthy(details:find("Lead " .. ui.identity("archon@aelita"), 1, true), details)
    items[2].lead = nil
    open(nil, { store = "store", source_block = "fixture", board = "local", record_id = 3, record_kind = "lane" })
    assert.not_matches("Lead", frame())
  end)

  it("merges a project: lists the other open ones, asks about lanes, confirms, then writes", function()
    open(1)
    local screen = run("Merge project into…")
    assert.matches("Yard", card(screen))
    assert.not_matches("Shed", card(screen))
    assert.not_matches("Garden", card(screen))
    choose("Yard")
    screen = frame()
    assert.matches("Join lanes with the same title", screen)
    choose("Join lanes with the same title")
    screen = frame()
    assert.matches("Merge project #1 “Garden” into #2 “Yard”", words(screen))
    assert.matches("disappears", words(screen))
    assert.matches("joined into one lane", words(screen))
    -- Cancel is the default answer.
    press("open")
    assert.are.same({}, writes)
    assert.are.equal(0, #page.pages)
    run("Merge project into…")
    choose("Yard")
    choose("Keep every lane")
    assert.matches("Nothing is joined", words())
    local after = accept()
    assert.are.equal(1, #writes)
    assert.are.same({ "merge_projects", 2, 1, 11 }, { writes[1].op, writes[1].id, writes[1].from, writes[1].version })
    assert.is_nil(writes[1].join_lanes)
    assert.matches("Merged project #1 into #2", after)
    assert.matches("2 lanes, 2 tasks", after)
    assert.are.equal(0, #page.pages)
  end)

  it("selects the project that took the lanes once the source is gone", function()
    open(1)
    applied = function()
      revision = revision + 1
      table.remove(items, 1)
      for _, row in ipairs(items) do
        if row.kind == "lane" then row.parent, row.project = 2, 2 end
        if row.kind == "task" then row.project = 2 end
      end
    end
    run("Merge project into…")
    choose("Yard")
    choose("Keep every lane")
    local screen = accept()
    assert.matches("Merged project #1 into #2", screen)
    assert.not_matches("Garden", screen)
    assert.are.equal(2, page.focus:current().id)
  end)

  it("sends join_lanes when the lanes are to be joined", function()
    open(1)
    run("Merge project into…")
    choose("Yard")
    choose("Join lanes with the same title")
    accept()
    assert.is_true(writes[1].join_lanes)
  end)

  it("says so when there is no other open project", function()
    items[6].effective_status = "done"
    open(1)
    assert.matches("No other open project", run("Merge project into…"))
  end)

  it("shows a refusal of the board as a notice and changes nothing on screen", function()
    open(1)
    refused = "Project #1 has an active team. Run project finish or release the claims first."
    run("Merge project into…")
    choose("Yard")
    choose("Keep every lane")
    local screen = accept()
    assert.matches("Merge project #1: Project #1 has an active team", screen)
    assert.matches("Garden", screen)
  end)

  it("merges a lane into another lane of the same project", function()
    open(3)
    local screen = run("Merge lane into…")
    assert.matches("Paths", card(screen))
    assert.not_matches("Beds", card(screen))
    choose("Paths")
    assert.matches("Merge lane #3 “Beds” into #4 “Paths”", words())
    press("open")
    assert.are.same({}, writes)
    run("Merge lane into…")
    choose("Paths")
    screen = accept()
    assert.are.equal(1, #writes)
    assert.are.same({ "merge_lanes", 4, 3, 8 }, { writes[1].op, writes[1].id, writes[1].from, writes[1].version })
    assert.matches("Merged lane #3 into #4", screen)
    assert.matches("1 task", screen)
    -- The lanes came from this project only.
    for _, request in ipairs(requests) do
      if request.op == "list" then assert.are.equal(1, request.parent) end
    end
  end)

  it("counts what compact removes before it asks, and defaults to Cancel", function()
    open(1)
    local screen = run("Compact project…")
    assert.matches("Compact project #1 “Garden”", screen)
    assert.matches("Keeps 2 tasks in 2 lanes and their results", words(screen))
    assert.matches("Removes 7 comments, 31 history events, 0 artifacts and 5 other records", words(screen))
    assert.matches("cannot be undone", words(screen))
    local dry
    for _, request in ipairs(requests) do if request.op == "compact" then dry = request end end
    assert.is_true(dry.dry_run)
    assert.are.equal(5, dry.version)
    press("open")
    assert.are.same({}, writes)
    run("Compact project…")
    local done = accept()
    assert.are.equal(1, #writes)
    assert.is_nil(writes[1].dry_run)
    assert.are.equal("compact", writes[1].op)
    assert.matches("Compacted project #1", done)
    assert.matches("removed 7 comments and 31 events", done)
  end)

  it("shows why a compact is refused, before anything can be confirmed", function()
    open(1)
    refused = "Project #1 has an active team. Run project finish or release the claims first."
    local screen = run("Compact project…")
    assert.matches("active team", words(screen))
    accept()
    assert.are.same({}, writes)
  end)

  it("sets a lane lead from the Mesh roster, and clears it", function()
    open(4)
    local screen = run("Set lane lead…")
    assert.matches("archon@aelita", screen)
    assert.matches("human@aelita", screen)
    assert.not_matches("No lead", screen)
    choose("archon@aelita")
    assert.are.equal(1, #writes)
    assert.are.same({ "give", 4, 8, "archon@aelita" }, { writes[1].op, writes[1].id, writes[1].version, writes[1].assignee })
    assert.matches("Lane lead", frame())
    page.focus:select_id(3)
    settle()
    screen = run("Set lane lead…")
    assert.matches("No lead", screen)
    choose("No lead")
    assert.are.equal(2, #writes)
    assert.are.equal("", writes[2].assignee)
    assert.matches("Lane lead cleared", frame())
  end)

  it("offers nothing on a read-only board", function()
    revision = 1
    local screen = host.exec.start
    host.exec.start = function(argv, options)
      local job = screen(argv, options)
      local wait = job.wait
      function job.wait()
        local result = wait()
        if type(result.stdout) == "table" and result.stdout.revision then
          result.stdout.route = { read_only = true, master = "aelita" }
        end
        return result
      end
      return job
    end
    open(1)
    assert.is_nil(entry("Merge project into…"))
    assert.is_nil(entry("Compact project…"))
  end)
end)
