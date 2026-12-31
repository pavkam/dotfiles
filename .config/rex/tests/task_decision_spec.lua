-- Exercise the decision controller with the shared toolkit, including hit
-- testing, keyboard bindings and delayed reads. No user board is involved.
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")
local decision = dofile(tasks.plugin .. "/decision.lua")

describe("Decisions", function()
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

  local function click(label, w, h)
    local _, lines = frame(w, h)
    for y, line in ipairs(lines) do
      local pos = line:find(label, 1, true)
      if pos then
        local x = ui.width(line:sub(1, pos - 1)) + 1
        form:handle("click", y, x)
        form:handle("release", y, x)
        return frame(w, h)
      end
    end
    error("Cannot find " .. label .. "\n" .. table.concat(lines, "\n"))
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
      summary = function(_, header, destination)
        header.left, destination.left = { "#12  Export" }, { "↩ Return to queue" }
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

  it("starts with no defaults, validates all pages and submits once with Ctrl+S", function()
    local screen = start()
    assert.is_true(form:can_reload())
    assert.matches("○ PNG", screen)
    assert.matches("Question 3", screen)
    assert.matches("⌃S Save", screen)
    assert.matches("Choose an option first", press("\19"))
    assert.matches("● PNG", press(" "))
    assert.is_false(form:can_reload())
    press("[B")
    screen = press("\r")
    assert.matches("○ PNG", screen)
    assert.matches("● PDF", screen)
    assert.matches("Pages%?", press("F2"))
    press(" ")
    press("[B")
    press("\r")
    press("[B")
    press("[B")
    press(" ")
    assert.matches("Write an answer for Other", press("\19"))
    press("Appendix")
    assert.matches("Where%?", press("\9"))
    press("Shared folder")
    assert.is_false(form:can_reload())
    press("\r")
    press("Under drafts")
    assert.matches("Appendix", press("[Z"))
    assert.matches("● PDF", press("[Z"))
    press("\19")
    assert.is_false(form:can_reload())
    press("F2")
    press("\18")
    assert.are.same({ { op = "decide", id = 12, version = 5, recipient_version = 2, answers = {
      { choices = { "PDF" } }, { choices = { "Cover", "Notes" }, other = "Appendix" },
      { text = "Shared folder\nUnder drafts" },
    } } }, writes)
    finish(item)
    assert.is_true(form.closed)
  end)

  it("uses the same radio and checkbox selections for mouse and keyboard", function()
    start()
    click("SVG")
    assert.matches("● PDF", click("PDF"))
    assert.are.equal("PDF", form:selection_value())
    click("Question 2")
    click("Cover")
    click("Notes")
    assert.matches("%[✓%] Notes", frame())
    click("Other")
    press("Summary")
    form:handle("quit")
    assert.is_nil(form.closed)
    press("[A")
    press(" ")
    click("Question 3")
    press("Archive")
    click("Save")
    assert.are.same({ { choices = { "PDF" } }, { choices = { "Cover", "Notes", "Index" }, other = "Summary" },
      { text = "Archive" } }, writes[1].answers)
    finish(nil, "Version changed")
    assert.matches("Version changed", frame())
    item.version = 8
    assert.matches("Archive", press("\18"))
    click("Question 2")
    assert.matches("Summary", frame())
    press("F2")
    assert.are.equal(8, writes[2].version)
    assert.are.same(writes[1].answers, writes[2].answers)
  end)

  it("keeps a write-in distinct from a single named choice", function()
    local spec = item.decision_questions[1]
    spec.allow_other, item.decision_questions = true, { spec }
    start()
    click("PDF")
    click("Other")
    press("EPS")
    local screen = frame()
    assert.matches("○ PDF", screen)
    assert.matches("● Other", screen)
    click("PNG")
    assert.is_nil(frame():find("EPS", 1, true))
    press("F2")
    assert.are.same({ { choices = { "PNG" } } }, writes[1].answers)
  end)

  it("allows only a write-in and keeps the named choices unchecked", function()
    item.decision_questions = { item.decision_questions[2] }
    start()
    click("Other")
    press("Back cover")
    assert.matches("Back cover", frame(20, 9))
    assert.matches("Back cover", frame(32, 12))
    press("\19")
    assert.are.same({ { other = "Back cover" } }, writes[1].answers)
  end)

  it("resumes editing Other with Enter or typing, leaving Space to toggle", function()
    start()
    press(" ")
    press("\9")
    click("Other")
    press("First")
    form:handle("quit")
    assert.matches("Edit", frame())
    press("\r")
    press(" draft")
    form:handle("quit")
    press("!")
    assert.matches("First draft!", frame())
    form:handle("quit")
    press(" ")
    assert.matches("%[ %] Other", frame())
    press(" ")
    assert.matches("First draft!", frame())
    click("Other (write in)")
    assert.matches("%[ %] Other", frame())
  end)

  it("shows the full wrapped question and lets a continuation line select an option", function()
    local spec = item.decision_questions[1]
    spec.prompt = "Which format should new exports use?"
    spec.options[1] = "PNG with a transparent background for all pages"
    start()
    assert.matches("exports use%?", frame(32, 14))
    click("background", 32, 18)
    assert.matches("● PNG", frame(32, 18))
    assert.are.equal(spec.options[1], form:selection_value())
  end)

  local function choice_box(w, h)
    local _, lines = frame(w, h)
    for _, box in ipairs(form.boxes) do
      if box.node.items and box.node.on_row_click then return box, lines end
    end
    error("Cannot find the choices")
  end

  it("numbers the choices and fits the list to the longest one", function()
    start()
    for _, w in ipairs({ 40, 88, 160 }) do
      local box, lines = choice_box(w, 24)
      -- Gutter, number, mark, label and one cell of padding.
      assert.are.equal(2 + 3 + 2 + 3 + 1, box.w)
      assert.matches("❯ 1%. ○ PNG", lines[box.y])
      assert.matches("  2%. ○ PDF", lines[box.y + 1])
      -- The counter stays near the list instead of the far edge.
      local counter
      for _, line in ipairs(lines) do counter = counter or line:match("^(.*Choose one.*1/3)") end
      assert.is_true(counter and ui.width(counter) <= 30)
    end
    click("Question 2")
    local box, lines = choice_box(88, 24)
    assert.are.equal(2 + 3 + 4 + #"Other (write in)" + 1, box.w)
    assert.matches("4%. %[ %] Other %(write in%)", lines[box.y + 3])
    assert.are.equal(20, choice_box(20, 12).w)
  end)

  it("ignores clicks beside the choices and scrolls them from there", function()
    start()
    local box = choice_box()
    form:handle("click", box.y + 1, box.x + box.w + 5)
    form:handle("release", box.y + 1, box.x + box.w + 5)
    assert.is_nil(frame():find("●[^\n]*P"))
    form:handle("wheel_down", box.y, box.x + box.w + 5)
    assert.are.equal("SVG", form:selection_value())
    form:handle("click", box.y + 1, box.x + box.w - 1)
    form:handle("release", box.y + 1, box.x + box.w - 1)
    assert.matches("● PDF", frame())
    assert.are.equal(0, #writes)
  end)

  it("chooses by number without saving, and types digits into write-ins", function()
    start()
    assert.matches("2%. ● PDF", press("2"))
    local screen = press("1")
    assert.matches("1%. ● PNG", screen)
    assert.matches("2%. ○ PDF", screen)
    for _, digit in ipairs({ "0", "4", "9" }) do assert.matches("1%. ● PNG", press(digit)) end
    assert.are.equal(0, #writes)
    click("Question 2")
    press("1")
    assert.matches("3%. %[✓%] Index", press("3"))
    assert.matches("1%. %[ %] Cover", press("1"))
    press("4")
    assert.matches("Page 12", press("Page 12"))
    assert.matches("Page 123", press("3"))
    click("Question 3")
    press("2")
    press("\19")
    assert.are.same({ { choices = { "PNG" } }, { choices = { "Index" }, other = "Page 123" }, { text = "2" } },
      writes[1].answers)
  end)

  it("reaches two-digit choices and takes back the first digit's pick", function()
    local clock, now = os.clock, 100
    finally(function() os.clock = clock end)
    os.clock = function() return now end
    local labels = {}
    for i = 1, 12 do labels[i] = "Choice " .. string.char(64 + i) end
    item.decision_questions = { { type = "multiple", prompt = "Which?", options = labels } }
    start()
    assert.matches(" 1%. %[ %] Choice A", frame(60, 30))
    assert.matches("12%. %[ %] Choice L", frame(60, 30))
    press("1")
    assert.matches(" 1%. %[✓%] Choice A", frame(60, 30))
    press("2")
    local screen = frame(60, 30)
    assert.matches("12%. %[✓%] Choice L", screen)
    assert.matches(" 1%. %[ %] Choice A", screen)
    -- After a second, or when no such number exists, each digit stands alone.
    press("1")
    now = now + 2
    press("2")
    press("1")
    press("5")
    screen = frame(60, 30)
    for _, label in ipairs({ " 2%. %[✓%] Choice B", " 5%. %[✓%] Choice E", "12%. %[✓%] Choice L" }) do
      assert.matches(label, screen)
    end
    -- A number scrolls its choice into view on a short pane.
    now = now + 2
    press("1")
    press("1")
    assert.matches("11%. %[✓%] Choice K", frame(32, 9))
    press("\19")
    assert.are.same({ { choices = { labels[2], labels[5], labels[11], labels[12] } } }, writes[1].answers)
  end)

  it("keeps the old draft until a changed question is accepted", function()
    item.decision_questions = { item.decision_questions[3] }
    start()
    press("Old answer")
    item.decision_questions = { { type = "text", prompt = "What time?" } }
    item.version = 7
    assert.matches("Discard the old answers", press("\18"))
    press("\r")
    assert.matches("Old answer", frame())
    press("\19")
    assert.are.equal(0, #writes)
    press("\18")
    form:handle("accelerator", "d")
    local screen = frame()
    assert.matches("What time%?", screen)
    assert.is_nil(screen:find("Old answer", 1, true))
    press("Morning")
    press("\19")
    assert.are.same({ { text = "Morning" } }, writes[1].answers)
    assert.are.equal(7, writes[1].version)
  end)

  it("shows read-only and resolved tasks without an active save", function()
    item.read_only = true
    assert.matches("read%-only", start())
    press("\19")
    item.read_only, item.destination = nil, nil
    assert.matches("no longer needs a decision", press("\18"))
    press("F2")
    assert.are.equal(0, #writes)
  end)

  it("treats missing questions, unknown types and incomplete replies as retryable", function()
    local specs = item.decision_questions
    for _, broken in ipairs({ {}, { { type = "text" } }, { { type = "other", prompt = "Where?" } },
        { { type = "single", prompt = "Pick one" } }, { { type = "multiple", options = { false } } } }) do
      item.decision_questions = broken
      assert.matches("Incomplete decision details", start())
      press("F2")
      assert.are.equal(0, #writes)
    end
    item.decision_questions, item.recipient_version = specs, nil
    assert.matches("Incomplete decision details", start())
    item.recipient_version = 0
    assert.matches("○ PNG", press("\18"))
  end)

  it("keeps Ctrl+S primary and F2 secondary in Actions and the small footer", function()
    start()
    for _, size in ipairs({ { 20, 9 }, { 24, 12 }, { 32, 14 }, { 76, 20 }, { 142, 34 } }) do
      local screen = frame(size[1], size[2])
      assert.matches("Format%?", screen)
      assert.matches("⌃S Save", screen)
      assert.matches("○ PNG", screen)
      -- The smallest pane gives this row to the recipient.
      assert.matches(size[2] > 9 and "1/3" or "Return to queue", screen)
    end
    local saved
    for _, action in ipairs(ui.palette_items(form)) do
      if action.action == "save" then saved = action end
    end
    assert.are.equal("Ctrl+S", saved.key)
    assert.are.equal("F2", saved.alias)
  end)

  it("shows a compact error and signals more content in a one-row prompt", function()
    item.decision_questions[1].prompt = "Which format should we default to?"
    start()
    assert.matches("…", frame(20, 9))
    form:handle("save")
    assert.matches("Pick an option", frame(20, 9))
    form:handle("page_down")
    assert.matches("default", frame(20, 9))
    assert.matches("Space Select", frame(32, 12))
  end)

  it("requires a reload after a failed read and preserves a written draft", function()
    item.decision_questions = { item.decision_questions[3] }
    start()
    press("Draft")
    get = function(done) return done(nil, "Network unavailable") end
    assert.matches("Network unavailable", press("\18"))
    press("\19")
    assert.are.equal(0, #writes)
    get = function(done) return done(item) end
    assert.matches("Draft", press("\18"))
    press("\19")
    assert.are.same({ { text = "Draft" } }, writes[1].answers)
  end)

  it("keeps the question, the recipient and the draft while every refresh fails", function()
    local spec = item.decision_questions[1]
    spec.allow_other, item.decision_questions = true, { spec }
    start()
    click("Other")
    press("EPS")
    get = function(done) return done(nil, "Network unavailable") end
    for _ = 1, 3 do
      press("\18")
      for _, size in ipairs({ { 88, 24 }, { 32, 14 }, { 20, 11 } }) do
        local screen = frame(size[1], size[2])
        assert.matches("Format%?", screen)
        assert.matches("Network", screen)
        assert.matches("EPS", screen)
      end
      local screen = frame()
      assert.matches("#12  Export", screen)
      assert.matches("Return to queue", screen)
      assert.matches("⌃R Retry", screen)
      assert.matches("Reload the question first", press("\19"))
    end
    assert.are.equal(4, reads)
    assert.are.equal(0, #writes)
    -- The task moved on meanwhile. The draft goes out with the new version.
    get, item.version = function(done) return done(item) end, 9
    assert.is_nil(press("\18"):find("Network", 1, true))
    press("\19")
    assert.are.equal(9, writes[1].version)
    assert.are.same({ { other = "EPS" } }, writes[1].answers)
  end)

  it("waits for a running refresh before it saves", function()
    item.decision_questions = { item.decision_questions[3] }
    start()
    press("Draft")
    get = function(done, exec)
      exec({ "read" }, {})
      return done(item)
    end
    press("\18")
    assert.matches("Checking for changes", press("\19"))
    assert.are.equal(0, #writes)
    finish()
    assert.is_nil(frame():find("Checking", 1, true))
    press("\19")
    assert.are.equal(1, #writes)
  end)

  it("reads the task again after a failed save, and never repeats the save", function()
    item.decision_questions = { item.decision_questions[3] }
    start()
    press("Friday")
    press("\19")
    -- The board took the answer, but its reply got lost.
    item.destination, item.version = nil, 6
    finish(nil, "Task board took too long")
    local screen = frame()
    assert.matches("Task board took too long", screen)
    assert.matches("no longer needs a decision", screen)
    assert.matches("Where%?", screen)
    assert.matches("Friday", screen)
    assert.are.equal(2, reads)
    press("\19")
    press("F2")
    assert.are.equal(1, #writes)
    assert.is_nil(form.closed)
  end)
end)
