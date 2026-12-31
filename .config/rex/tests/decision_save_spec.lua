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
    function finish(saved, problem)
      assert(not job.killed, "A save must not be cancelled")
      job.result = { ok = true, saved = saved, problem = problem }
      form:poll_work()
    end
    form = decision(facade, {
      id = 12, key = { "tasks", "decision", 12 },
      summary = function(task, header, destination)
        header.left = { "#12  Export" }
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
        return result.saved, result.problem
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
