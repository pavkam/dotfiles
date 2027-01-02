-- The time limits card with the shared toolkit: wording, inheritance, keyboard,
-- mouse, small panes and failed saves. No user board is involved.
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")
local limits = dofile(tasks.plugin .. "/limits.lua")(ui)

describe("Time limits", function()
  local owner, card, records, reads, writes, saved, answer, host, jobs, held, board

  local function frame(w, h)
    w, h = w or 88, h or 24
    for _ = 1, 4 do owner:poll_work() end
    local lines = owner:frame(w, h)
    for i = 1, h do
      lines[i] = (lines[i] or ""):gsub("\27%[[%d;]*m", "")
      assert.is_true(ui.width(lines[i]) <= w, lines[i])
    end
    return table.concat(lines, "\n"), lines
  end
  local function press(raw, input)
    owner:handle(card:binding(raw) or "text", input or raw)
    return frame()
  end
  local function click(label, w, h)
    local _, lines = frame(w, h)
    for y, line in ipairs(lines) do
      local pos = line:find(label, 1, true)
      if pos then
        local x = ui.width(line:sub(1, pos - 1)) + 1
        owner:handle("click", y, x)
        owner:handle("release", y, x)
        return frame(w, h)
      end
    end
    error("Cannot find " .. label .. "\n" .. table.concat(lines, "\n"))
  end
  -- A read answers at once, unless held. Each reply is a copy, as from a board.
  local function reply(job, problem)
    local record = records[job.id]
    local copy = record and {}
    for name, value in pairs(record or {}) do copy[name] = value end
    if copy and copy.time_limits then
      copy.time_limits = {}
      for name, value in pairs(record.time_limits) do copy.time_limits[name] = value end
    end
    if problem then copy = nil end
    job.result = { ok = true, record = copy, problem = problem or not copy and "Missing record" or nil }
  end
  local function open(id, focus)
    card = limits.edit(owner, { item = { id = id, kind = records[id].kind, title = records[id].title }, focus = focus,
      key = { "tasks", "limits", board, records[id].kind, id },
      read = function(exec, wanted)
        reads[#reads + 1] = wanted
        local result = exec({ "read", wanted }, {})
        return result.record, result.problem
      end,
      save = function(exec, request)
        writes[#writes + 1] = request
        local result = exec({ "save" }, {})
        return result.saved, result.problem
      end,
      saved = function() saved = saved + 1 end })
  end
  local function start(id, focus)
    host = { exec = host.exec }
    owner = ui.app{ body = ui.column{ ui.label{ text = "Board" } }, host = host }
    open(id, focus)
    return frame()
  end
  -- Answer the read that is open. A lane needs its project after it.
  local function deliver(problem)
    for _ = 1, 2 do
      local job = jobs[#jobs]
      if not job.id or job.result or job.killed then break end
      reply(job, problem)
      for _ = 1, 4 do owner:poll_work() end
    end
    return frame()
  end

  before_each(function()
    records = {
      [1] = { id = 1, kind = "project", title = "Rex", version = 7, review_minutes = 90,
        time_limits = { progress_minutes = 60, review_minutes = 90, blocked_minutes = 60 } },
      [3] = { id = 3, kind = "lane", title = "Design", project = 1, parent = 1, version = 9, progress_minutes = 45,
        time_limits = { progress_minutes = 45, review_minutes = 90, blocked_minutes = 60 } },
    }
    reads, writes, saved, jobs, held, board = {}, {}, 0, {}, false, "local"
    host = { exec = { start = function(argv)
      local job = { id = argv[2] }
      function job:running() return not self.result end
      function job:wait() return self.result end
      function job:kill()
        assert(self.id, "A save must not be cancelled")
        self.killed = true
      end
      jobs[#jobs + 1] = job
      if job.id and not held then reply(job) end
      return job
    end } }
    function answer(result, problem)
      jobs[#jobs].result = { ok = true, saved = result, problem = problem }
      owner:poll_work()
    end
  end)

  it("reads the durations it prints", function()
    for minutes, text in pairs({ [1] = "1m", [59] = "59m", [60] = "1h", [65] = "1h 05m", [1440] = "1d",
      [1530] = "25h 30m", [3120] = "2d 4h" }) do
      assert.are.equal(text, limits.label(minutes))
      assert.are.equal(minutes, limits.parse(text))
    end
    for text, minutes in pairs({ [""] = 0, ["  "] = 0, ["90"] = 90, ["1h30"] = 90, ["1.5h"] = 90, ["2 hours"] = 120,
      ["1H 5M"] = 65, ["525600"] = 525600 }) do
      assert.are.equal(minutes, limits.parse(text))
    end
    for _, text in ipairs({ "0", "0h", "-5", "soon", "5m 1h", "1h 1h", "1m30", "0.5", "1.5m", "525601", "9999999999d", "1h 5x" }) do
      local value, problem = limits.parse(text)
      assert.is_nil(value, text)
      assert.is_string(problem)
    end
  end)

  it("tells a lane's own limits from inherited ones and saves only what changed", function()
    local screen = start(3)
    assert.are.same({ 3, 1 }, reads)
    assert.matches("Time limits · Lane #3 Design", screen)
    assert.matches("In progress +45m", screen)
    assert.matches("In review +Inherited 1h 30m", screen)
    assert.matches("1h 30m from the project", screen)
    assert.matches("Manually blocked +Inherited 1h", screen)
    assert.matches("The board alerts the owner at the limit", screen)
    -- The value starts selected, so typing replaces it.
    assert.matches("In progress +2h", press("2h"))
    press("\9")
    press("30")
    press("\19")
    assert.are.same({ { id = 3, version = 9, progress_minutes = 120, review_minutes = 30 } }, writes)
    assert.are.equal(1, #owner.pages)
    answer({ id = 3 })
    assert.are.equal(1, saved)
    assert.are.equal(0, #owner.pages)
  end)

  it("clears an override with an empty field or Reset", function()
    start(3)
    assert.matches("In progress +Inherited 1h", press("\21"))
    press("\r")
    assert.are.same({ { id = 3, version = 9, progress_minutes = 0 } }, writes)
    writes = {}
    local screen = start(1)
    assert.matches("In progress +Default 1h", screen)
    assert.matches("In review +1h 30m", screen)
    click("Reset")
    click("Save")
    assert.are.same({ { id = 1, version = 7, review_minutes = 0 } }, writes)
  end)

  it("closes without a write when nothing changed or on Escape", function()
    start(3)
    press("\19")
    assert.are.equal(0, #owner.pages)
    start(3)
    press("5h")
    owner:handle("quit")
    assert.are.equal(0, #owner.pages)
    start(3)
    click("Cancel")
    assert.are.equal(0, #owner.pages)
    assert.are.same({}, writes)
    assert.are.equal(0, saved)
  end)

  it("keeps the card on a wrong value and points at its field", function()
    start(3)
    press("[B")
    press("soon")
    press("[A")
    local screen = press("F2")
    assert.matches("In review · Enter a time such as 45m or 1h 30m", screen)
    assert.matches("Check the time", screen)
    assert.are.same({}, writes)
    -- The field that needs a correction has the focus.
    assert.not_matches("⚠", press("\21"))
    press("20m")
    press("F2")
    assert.are.same({ { id = 3, version = 9, review_minutes = 20 } }, writes)
  end)

  it("keeps the draft after a conflict and never repeats a save by itself", function()
    start(3)
    press("2h")
    press("\19")
    press("\19")
    press("7")
    owner:handle("quit")
    assert.are.equal(1, #writes)
    assert.are.equal(1, #owner.pages)
    answer(nil, "Version changed")
    local screen = frame()
    assert.matches("Version changed · ⌃R Reload", screen)
    assert.matches("› 2h", screen)
    assert.are.equal(1, #writes)
    records[3] = { id = 3, kind = "lane", title = "Design", project = 1, version = 12, progress_minutes = 45,
      review_minutes = 15, time_limits = { progress_minutes = 45, review_minutes = 15, blocked_minutes = 60 } }
    screen = press("\18")
    assert.matches("› 2h", screen)
    assert.matches("In review +15m", screen)
    press("\19")
    assert.are.same({ id = 3, version = 12, progress_minutes = 120 }, writes[2])
  end)

  it("explains a failed read or a reply without limits and saves nothing", function()
    records[1] = { id = 1, kind = "project", title = "Rex", version = 7 }
    assert.matches("Cannot read the time limits", start(1))
    press("2h")
    press("\19")
    assert.are.same({}, writes)
    records[1] = nil
    assert.matches("Missing record · ⌃R Retry", start(3))
    press("\19")
    assert.are.same({}, writes)
  end)

  it("opens before it asks the board, and saves nothing until the answer is there", function()
    held = true
    owner = ui.app{ body = ui.column{ ui.label{ text = "Board" } }, host = host }
    open(3)
    local text = table.concat(owner:frame(88, 24), "\n")
    assert.are.same({}, reads)
    assert.matches("Loading…", text)
    frame()
    assert.are.same({ 3 }, reads)
    assert.matches("› 2h", press("2h"))
    press("\19")
    assert.are.same({}, writes)
    assert.are.equal(1, #owner.pages)
    text = deliver()
    assert.are.same({ 3, 1 }, reads)
    -- What was typed before the answer stays, and the other fields follow it.
    assert.matches("› 2h", text)
    assert.matches("In review +Inherited 1h 30m", text)
    press("\19")
    assert.are.same({ { id = 3, version = 9, progress_minutes = 120 } }, writes)
  end)

  it("keeps a field that was emptied before the answer", function()
    held = true
    start(3)
    press("5")
    press("\127")
    assert.matches("In progress +Inherited 1h", deliver())
    press("\19")
    assert.are.same({ { id = 3, version = 9, progress_minutes = 0 } }, writes)
    start(3)
    click("Reset")
    deliver()
    press("\19")
    assert.are.same({ id = 3, version = 9, progress_minutes = 0 }, writes[2])
  end)

  it("leaves the caret and the selection where they are when it reads again", function()
    start(3)
    local input = card.focus
    assert.are.same({ 0, 3 }, { input.anchor, input.cursor })
    input.anchor, input.cursor = 1, 2
    held = true
    press("\18")
    assert.matches("Loading…", (frame()))
    assert.matches("In progress +45m", deliver())
    assert.are.same({ 1, 2 }, { input.anchor, input.cursor })
    input.anchor, input.cursor = nil, 3
    press("x")
    input.cursor = 1
    press("\18")
    records[3].progress_minutes, records[3].version = 50, 10
    deliver()
    assert.are.same({ "45mx", 1 }, { input.value, input.cursor })
    assert.is_nil(input.anchor)
  end)

  it("follows a changed limit in a field that nobody edited", function()
    start(3)
    records[3].progress_minutes, records[3].version = 50, 10
    assert.matches("In progress +50m", press("\18"))
    assert.matches("In progress +2h", press("2h"))
    press("\19")
    assert.are.same({ { id = 3, version = 10, progress_minutes = 120 } }, writes)
  end)

  it("shows a failed read until one succeeds, also with the answer it had", function()
    held = true
    start(3)
    assert.matches("Board is away · ⌃R Retry", deliver("Board is away"))
    assert.matches("Board is away · ⌃R Retry", press("2h"))
    press("\19")
    assert.are.same({}, writes)
    press("\18")
    assert.not_matches("⚠", deliver())
    -- An answer that can't be renewed is no reason to save.
    press("\18")
    press("\19")
    assert.matches("Board is away · ⌃R Retry", deliver("Board is away"))
    press("\19")
    assert.are.same({}, writes)
    press("\18")
    local text = deliver()
    assert.not_matches("⚠", text)
    assert.matches("› 2h", text)
    press("\19")
    assert.are.same({ { id = 3, version = 9, progress_minutes = 120 } }, writes)
  end)

  it("keeps the reason of a refused save while the user types", function()
    start(3)
    press("2h")
    press("\19")
    answer(nil, "Version changed")
    assert.matches("Version changed · ⌃R Reload", press("5"))
    assert.not_matches("⚠", press("\18"))
  end)

  it("takes no answer from another card, item or board", function()
    held = true
    start(3)
    local late = jobs[#jobs]
    owner:handle("quit")
    assert.is_true(late.killed)
    reply(late)
    open(1)
    local text = frame()
    assert.matches("Time limits · Project #1 Rex", text)
    assert.matches("Loading…", text)
    text = deliver()
    assert.matches("In review +1h 30m", text)
    owner:handle("quit")
    -- The same number on another board, and the same card once more.
    for _, name in ipairs({ "other", "other" }) do
      board = name
      records[1].review_minutes, records[1].version = 20, 2
      open(1)
      text = frame()
      assert.matches("Loading…", text)
      assert.not_matches("30m", (text:gsub("10m", "")))
      assert.matches("In review +20m", deliver())
      owner:handle("quit")
    end
    assert.are.same({ 3, 1, 1, 1 }, reads)
  end)

  it("works with the mouse and in small panes", function()
    start(3, "blocked_minutes")
    press("10m")
    click("In review")
    for _, size in ipairs({ { 88, 24 }, { 40, 20 }, { 40, 10 }, { 32, 8 }, { 24, 6 }, { 20, 4 }, { 12, 3 } }) do
      frame(size[1], size[2])
    end
    -- Without a frame the title still names the record, and the help shrinks to fit.
    local text, lines = frame(32, 14)
    assert.matches("Time limits · Lane #3 Design", text)
    assert.matches("Leave a field empty", text)
    local last
    for i, line in ipairs(lines) do if line:find("%S") then last = line end end
    assert.matches("Reset.*Cancel.*Save", last)
    for _, size in ipairs({ { 40, 14 }, { 40, 24 }, { 32, 20 }, { 32, 10 }, { 88, 13 } }) do
      text = frame(size[1], size[2])
      for _, field in ipairs({ "In progress", "In review", "Manually blocked", "Save" }) do assert.matches(field, text) end
    end
    -- A short pane shows one field at a time, and Tab reaches all three.
    local short = frame(40, 8)
    assert.matches("In review", short)
    assert.not_matches("In progress", short)
    owner:handle("backtab")
    assert.matches("In progress +45m", (frame(40, 8)))
    owner:handle("tab")
    owner:handle("tab")
    assert.matches("Manually blocked +10m", (frame(40, 8)))
    click("Save", 40, 8)
    assert.are.same({ { id = 3, version = 9, blocked_minutes = 10 } }, writes)
  end)
end)
