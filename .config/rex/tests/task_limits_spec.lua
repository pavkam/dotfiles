-- The time limits card with the shared toolkit: wording, inheritance, keyboard,
-- mouse, small panes and failed saves. No user board is involved.
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")
local limits = dofile(tasks.plugin .. "/limits.lua")(ui)

describe("Time limits", function()
  local owner, card, records, reads, writes, saved, answer

  local function frame(w, h)
    w, h = w or 88, h or 24
    for _ = 1, 2 do owner:poll_work() end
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
  local function start(id, focus)
    local job
    owner = ui.app{ body = ui.column{ ui.label{ text = "Board" } }, host = { exec = { start = function()
      job = { running = function(self) return not self.result end, wait = function(self) return self.result end,
        kill = function() error("A save must not be cancelled") end }
      return job
    end } } }
    function answer(result, problem)
      job.result = { ok = true, saved = result, problem = problem }
      owner:poll_work()
    end
    card = limits.edit(owner, { item = { id = id, kind = records[id].kind, title = records[id].title }, focus = focus,
      read = function(_, wanted, done)
        reads[#reads + 1] = wanted
        return done(records[wanted], not records[wanted] and "Missing record" or nil)
      end,
      save = function(exec, request)
        writes[#writes + 1] = request
        local result = exec({ "save" }, {})
        return result.saved, result.problem
      end,
      saved = function() saved = saved + 1 end })
    return frame()
  end

  before_each(function()
    records = {
      [1] = { id = 1, kind = "project", title = "Rex", version = 7, review_minutes = 90,
        time_limits = { progress_minutes = 60, review_minutes = 90, blocked_minutes = 60 } },
      [3] = { id = 3, kind = "lane", title = "Design", project = 1, parent = 1, version = 9, progress_minutes = 45,
        time_limits = { progress_minutes = 45, review_minutes = 90, blocked_minutes = 60 } },
    }
    reads, writes, saved, answer = {}, {}, 0, nil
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

  it("explains a failed read or an older board host and saves nothing", function()
    records[1] = { id = 1, kind = "project", title = "Rex", version = 7 }
    assert.matches("Update Rex on the board host", start(1))
    press("2h")
    press("\19")
    assert.are.same({}, writes)
    records[1] = nil
    assert.matches("Missing record · ⌃R Retry", start(3))
    press("\19")
    assert.are.same({}, writes)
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
