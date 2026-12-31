-- When a decision may be saved: never on an answer the user has not seen.
-- Uses the real form with a fake host. No board is involved.
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")
local decision = dofile(tasks.plugin .. "/decision.lua")

describe("Decision save gate", function()
  local form, item, writes, finish, get, reads

  -- Every reply is a fresh table, as after decoding.
  local function copy(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for k, v in pairs(value) do result[k] = copy(v) end
    return result
  end

  -- Two passes of the run loop: one starts a read or a write, one delivers it.
  local function frame(w, h)
    w, h = w or 88, h or 24
    for _ = 1, 2 do form:poll_work() end
    local lines = form:frame(w, h)
    for i = 1, h do
      lines[i] = (lines[i] or ""):gsub("\27%[[%d;]*m", "")
      assert.is_true(ui.width(lines[i]) <= w, lines[i])
    end
    return table.concat(lines, "\n"), lines
  end

  local function press(raw, input)
    form:handle(form:binding(raw) or "text", input or raw)
    return frame()
  end

  local function start()
    local host, job = {}, nil
    host.exec = { start = function()
      job = { running = function(self) return not self.result end, wait = function(self) return self.result end,
        kill = function(self) self.killed = true end }
      return job
    end }
    local facade = setmetatable({ app = function(opts)
      opts.host = host
      return ui.app(opts)
    end }, { __index = ui })
    function finish(saved, problem, lost)
      assert(not job.killed, "A save must not be cancelled")
      job.result = { ok = true, saved = saved, problem = problem, lost = lost }
      form:poll_work()
    end
    form = decision(facade, {
      id = 12, key = { "tasks", "decision", 12 },
      summary = function(task, header, destination)
        header.left = { "#12  Export  " .. (task.effective_status or "") }
        destination.left = task.coordinator and { { "→ Assign to ", "info" }, { task.coordinator.agent, "info" } }
          or { "↩ Return to queue" }
      end,
      read = function(exec)
        reads = reads + 1
        return get(function(reply, problem) return copy(reply), problem end, exec)
      end,
      save = function(exec, request)
        assert.are.equal(12, request.id)
        assert.are.equal("decide", request.op)
        writes[#writes + 1] = request
        local result = exec({ "save" }, {})
        return result.saved, result.problem, result.lost
      end,
    })
    return frame()
  end

  before_each(function()
    item = { id = 12, version = 5, recipient_version = 2, destination = "general queue",
      description = "Use this for the next export.",
      decision_questions = {
        { type = "single", prompt = "Format?", options = { "PNG", "PDF", "SVG" } },
        { type = "multiple", prompt = "Pages?", options = { "Cover", "Notes", "Index" }, allow_other = true },
        { type = "text", prompt = "Where?" },
      } }
    writes, reads, finish = {}, 0, nil
    get = function(done) return done(item) end
  end)


  local function written(prompt)
    item.decision_questions = { { type = "text", prompt = prompt } }
  end

  local function lead(name)
    item.destination, item.coordinator = "lead", { agent = name, block_id = "block:" .. name }
  end

  it("says that it is saving, with and without motion, and ignores keys until it knows", function()
    for _, motion in ipairs({ true, false }) do
      ui.set_motion(motion)
      written("Where?")
      item.version = 5
      start()
      press("Friday")
      local before = #writes
      assert.matches("Saving…", press("\19"))
      for _, key in ipairs({ "\27", "\19", "x" }) do assert.matches("Saving…", press(key)) end
      assert.matches("Friday", frame())
      assert.is_nil(frame():find("Fridayx", 1, true))
      assert.are.equal(before + 1, #writes)
      finish(nil, "Version changed")
      local screen = frame()
      assert.is_nil(screen:find("Saving", 1, true))
      assert.matches("Not saved · Version changed", screen)
      assert.matches("Friday", screen)
    end
    ui.set_motion(true)
  end)

  it("reads the task after a save without an answer, and says once what became of it", function()
    written("Where?")
    lead("planner")
    start()
    press("Friday")
    press("\19")
    -- The board can't be read either, so nobody knows yet.
    get = function(done) return done(nil, "Task board took too long") end
    finish(nil, "Task board took too long", true)
    local screen = frame()
    assert.matches("Save not confirmed", screen)
    assert.matches("⌃R Check", screen)
    assert.is_nil(screen:find("took too long", 1, true))
    assert.are.equal(1, select(2, screen:gsub("Save not confirmed", "")))
    assert.matches("Friday", screen)
    press("\19")
    assert.are.equal(1, #writes)
    -- It never arrived: the task is as it was, and the draft can be sent again.
    get = function(done) return done(item) end
    screen = press("\18")
    assert.matches("Not saved yet", screen)
    assert.is_nil(screen:find("Save not confirmed", 1, true))
    press("\19")
    assert.are.equal(2, #writes)
    assert.are.equal(writes[1].version, writes[2].version)
  end)

  it("never sends again what may have arrived", function()
    written("Where?")
    start()
    press("Friday")
    press("\19")
    item.destination, item.version, item.effective_status = nil, 6, "in progress"
    finish(nil, "Task board took too long", true)
    local screen = frame()
    assert.matches("Your save may have arrived", screen)
    assert.matches("Export  in progress", screen)
    assert.matches("Friday", screen)
    press("\19")
    assert.are.equal(1, #writes)
    assert.is_nil(form.closed)
  end)

  it("asks for a second look when the task changed after a save without an answer", function()
    written("Where?")
    start()
    press("Friday")
    press("\19")
    item.version = 6
    finish(nil, "Task board took too long", true)
    assert.matches("The task changed", frame())
    press("\19")
    assert.are.equal(6, writes[2].version)
  end)

  it("names the recipient in every pane that can save", function()
    for _, kind in ipairs({ "text", "single", "all" }) do
      for _, size in ipairs({ { 18, 5 }, { 24, 7 }, { 40, 6 }, { 24, 9 }, { 60, 8 }, { 110, 30 } }) do
        if kind == "text" then written("Where?")
        elseif kind == "single" then
          item.decision_questions = { { type = "single", prompt = "Format?", options = { "PNG", "PDF", "SVG" } } }
        else
          item.decision_questions = { { type = "single", prompt = "Format?", options = { "PNG", "PDF", "SVG" } },
            { type = "text", prompt = "Where?" } }
        end
        lead("planner")
        start()
        local screen = frame(size[1], size[2])
        assert.matches("Assign to plan", screen, kind .. " " .. size[1] .. "x" .. size[2])
        assert.matches(kind == "text" and "Where" or "PNG", screen)
      end
    end
  end)

  it("refuses to save where the recipient has no room, and keeps the draft", function()
    written("Where?")
    lead("planner")
    start()
    press("Friday")
    for _, size in ipairs({ { 14, 4 }, { 12, 9 }, { 40, 3 } }) do
      frame(size[1], size[2])
      form:handle("save")
      frame(size[1], size[2])
      assert.are.equal(0, #writes, size[1] .. "x" .. size[2])
    end
    -- A question about a new recipient needs more room than the form.
    item.recipient_version = 3
    lead("builder")
    press("\18")
    frame(24, 7)
    form:handle("save")
    assert.are.equal(0, #form.pages)
    assert.are.equal(0, #writes)
    frame()
    form:handle("save")
    assert.matches("Assign to builder", frame(24, 9))
    form:handle("accelerator", "s")
    frame()
    assert.are.equal(1, #writes)
  end)

  it("knows which failed saves a board may have taken", function()
    local store = dofile(tasks.plugin .. "/store.lua")
    for _, case in ipairs({ { true, nil }, { true, { ok = false, timed_out = true, stderr = "" } },
      { true, { ok = false, stderr = "" } }, { true, { ok = true, stdout = "" } },
      { true, { ok = false, stderr = "Mesh stopped. Check the board before you repeat a change." } },
      { true, { ok = false, stderr = "SSH to hub failed. Check the board before retrying a write." } },
      { true, { ok = false, stderr = "Invalid Tasks reply from hub." } },
      { true, { ok = false, stderr = "The board took too long. Check it before you repeat a change." } },
      { true, { ok = false, stderr = "The reply is too large for mesh. Ask for less with limit." } },
      { true, { ok = false, stderr = "Could not run the board request: Expecting value" } },
      { true, { ok = false, code = -9, stderr = "warning: slow disk" } },
      { true, { ok = false, code = 1, stderr = "Connection lost" } },
      { true, { ok = false, code = 1, stderr = "Traceback (most recent call last): BrokenPipeError" } },
      { false, { ok = false, code = 255, stderr = "ssh: connect to host hub port 22: Connection refused" } },
      { false, { ok = false, code = 1, stderr = "Version changed" } },
      { true, { ok = false, stderr = "Board on hub is unreachable; nothing was changed. Connection reset by peer" } },
      { true, { ok = false, stderr = "", stdout = '{"error":"Check the board before you repeat a change."}' } },
      { false, { ok = false,
        stderr = "Board on hub is unreachable; nothing was changed. ssh: connect to host hub port 22: timed out" } },
      { false, { ok = true, stdout = "" }, { error = "Version changed" } },
      { false, { ok = false, stderr = "Version changed" } },
      { false, { ok = false, stderr = "Could not acquire Tasks lock: /board/.lock" } },
      { false, { ok = false, stderr = "", stdout = '{"error":"Version changed"}' } },
      { false, { ok = false, stderr = "hub is away. Nothing was changed." } } }) do
      local result = case[2]
      local label = result and (result.stderr or "") .. (result.stdout or "")
      assert.are.equal(case[1], store.unconfirmed(result, nil, case[3]), label)
    end
  end)

  it("does not send to a changed recipient without a second look", function()
    written("Where?")
    start()
    press("Friday")
    press("\19")
    item.version, item.recipient_version = 6, 3
    item.destination, item.coordinator = "lead", { agent = "Other lead", block_id = "block:other" }
    finish(nil, "Version changed")
    frame()
    press("\19")
    assert.are.equal(1, #writes)
  end)

  it("names the new recipient, and sends only what was confirmed", function()
    written("Where?")
    item.destination, item.coordinator = "lead", { agent = "First lead", block_id = "block:first" }
    start()
    press("Friday")
    item.version, item.recipient_version = 6, 3
    item.coordinator = { agent = "Other lead", block_id = "block:other" }
    press("\18")
    local screen = press("\19")
    assert.matches("The recipient changed", screen)
    assert.matches("Assign to Other lead", screen)
    -- Cancel keeps the draft and asks again. A harness that arrives does not matter.
    assert.matches("Friday", press("\r"))
    item.coordinator.pane_program = "codex"
    press("\18")
    assert.matches("The recipient changed", press("\19"))
    assert.are.equal(0, #writes)
    form:handle("accelerator", "s")
    frame()
    assert.are.equal(1, #writes)
    assert.are.equal(6, writes[1].version)
    assert.are.equal(3, writes[1].recipient_version)
    -- Confirmed once, a plain new version needs no second question.
    item.version = 7
    finish(nil, "Version changed")
    frame()
    press("\19")
    assert.are.equal(7, writes[2].version)
  end)

  it("asks when the lead left, and again when the queue of a lead replaces the lead", function()
    for _, change in ipairs({ { "general queue" }, { "lead queue", { agent = "Lead", block_id = "block:lead" } } }) do
      written("Where?")
      item.destination, item.coordinator = "lead", { agent = "Lead", block_id = "block:lead" }
      start()
      press("Friday")
      item.destination, item.coordinator = change[1], change[2]
      press("\18")
      assert.matches("The recipient changed", press("\19"))
      assert.are.equal(0, #writes)
    end
  end)

  it("does not ask when nothing was written for the old recipient", function()
    written("Where?")
    start()
    item.destination, item.coordinator = "lead", { agent = "Lead", block_id = "block:lead" }
    press("\18")
    press("Friday")
    press("\19")
    assert.are.equal(1, #writes)
  end)

  it("saves again at once when only the version changed", function()
    written("Where?")
    start()
    press("Friday")
    press("\19")
    item.version = 6
    finish(nil, "Version changed")
    frame()
    press("\19")
    assert.are.equal(6, writes[2] and writes[2].version)
  end)

  it("stays closed when the task was decided while the form asked about new questions", function()
    written("Where?")
    start()
    press("Friday")
    written("When?")
    item.version = 6
    assert.matches("Discard the old answers", press("\18"))
    press("\r")
    get = function(done, exec) exec({ "read" }, {}) return done(item) end
    press("\18")
    item.destination, item.version = nil, 7
    finish()
    frame()
    if #form.pages > 0 then form:handle("accelerator", "d") end
    get = function(done) return done(item) end
    frame()
    press("Monday")
    press("\19")
    assert.are.equal(0, #writes)
  end)
end)
