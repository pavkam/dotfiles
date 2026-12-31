-- ui.agent and its live spans, against a fake Rex host that answers when told to.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")

local function plain(text) return (text:gsub("\27%[[%d;]*m", "")) end

describe("Agent", function()
  local host, page, jobs, replies, held, clock, drawing

  -- Every command of one pane or computer, as "HOST BLOCK METHOD".
  local function subject(argv)
    if argv[1]:find("/mesh$") then return "mesh " .. argv[2] end
    local where, block, session = "here", "-", nil
    for i, word in ipairs(argv) do
      if word == "-S" then where = argv[i + 1]
      elseif word == "-s" then session = argv[i + 1]
      elseif word == "-b" then block = argv[i + 1]
      elseif word == "inspect" then block = argv[i + 3] end
    end
    -- Rex finds a pane of another session only when -s names it too.
    if block ~= "-" then assert.equal(block, session) end
    local method = argv[#argv] == "--json" and (block == "-" and "hosts" or "inspect") or argv[#argv]
    return table.concat({ where, block, method }, " ")
  end

  local function runs(program, record)
    record = record or { app = "node", effective_app = program, owner = { pid = 7, name = "node" } }
    return { program_status = { records = { record } },
      process = { foreground = { pid = 7, name = "node" } } }
  end

  -- A pane without a report, with this program in front.
  local function idle(name)
    return { program_status = { records = {} }, process = { foreground = { pid = 7, name = name } } }
  end

  local function pane(where, block, answer)
    for method, reply in pairs(answer) do replies[table.concat({ where, block, method }, " ")] = reply end
  end

  local function show(body, w, h)
    page = ui.app{ host = host, body = body, focus = body }
    return function()
      drawing = true
      local lines = page:frame(w or 60, h or 8)
      drawing = false
      return plain(table.concat(lines, "\n")), lines
    end
  end

  local function pass()
    clock = clock + 1
    return page:poll_work(clock)
  end

  -- One row per identity, each drawn by a renderer as lists and tables do.
  local function rows(identities, opts)
    return ui.records{ items = identities, id_of = function(item) return item.id or item.name end,
      render = function(item) return { { ui.agent(item, opts) } } end }
  end

  before_each(function()
    -- Whole seconds keep the sums exact. A fraction can round a retry into the next pass.
    jobs, replies, held, clock, drawing = {}, {}, false, math.ceil(os.clock()), false
    host = { json = { decode = function(value) return value end }, exec = {} }
    function host.exec.start(argv)
      assert.is_false(drawing, "A frame started " .. table.concat(argv, " "))
      local job = { name = subject(argv), argv = argv }
      function job.running() return held end
      function job.kill() job.killed = true end
      function job.wait()
        local reply = replies[job.name]
        if type(reply) == "table" then return { ok = true, stdout = reply } end
        return { ok = false, stderr = reply or "Error: no open block has ID" }
      end
      jobs[#jobs + 1] = job
      return job
    end
  end)

  local function settle(draw)
    for _ = 1, 8 do pass() draw() end
    return draw()
  end

  it("shows a stored harness at once and asks nobody", function()
    pane("here", "block:1", runs("codex"))
    local draw = show(rows{ { name = "planner", program = "claude-code", block = "block:1" } })
    assert.truthy(draw():find(ui.identity("planner", "claude"), 1, true))
    settle(draw)
    assert.equal(0, #jobs)
  end)

  -- Rex answers for panes of the viewer's own session without a command.
  local function own_session(answers)
    local calls = {}
    host.block = { call = function(service, name, args)
      assert.is_false(drawing, "A frame asked Rex for " .. name)
      assert.equal("com.superlogical.terminal", service)
      calls[#calls + 1] = args.block_id .. " " .. name
      local answer = answers[args.block_id]
      if not answer then error("block not found") end
      return answer[name]
    end }
    return calls
  end

  it("asks its own session without a command, after the name was painted", function()
    local calls = own_session{ ["block:1"] = runs("codex") }
    local draw = show(rows{ { id = "a", name = "planner", block = "block:1" },
      { id = "b", name = "planner", block = "block:1" } })
    assert.falsy(draw():find(ui.identity("planner", "codex"), 1, true))
    assert.are.same({}, calls)
    pass()
    assert.truthy(draw():find(ui.identity("planner", "codex"), 1, true))
    assert.are.same({ "block:1 program_status", "block:1 process" }, calls)
    assert.equal(0, #jobs)
  end)

  it("notices within seconds that an agent of its own session has left", function()
    local answers = { ["block:1"] = runs("codex") }
    own_session(answers)
    local draw = show(rows{ { name = "planner", block = "block:1" } })
    assert.truthy(settle(draw):find(ui.identity("planner", "codex"), 1, true))
    answers["block:1"] = idle("zsh")
    for _ = 1, 12 do pass() draw() end
    assert.falsy(draw():find(ui.identity("planner", "codex"), 1, true))
    assert.matches("planner", draw())
    answers["block:1"] = runs("claude")
    for _ = 1, 12 do pass() draw() end
    assert.truthy(draw():find(ui.identity("planner", "claude"), 1, true))
    assert.equal(0, #jobs)
  end)

  it("asks with a command when its session does not know the pane or answers in part", function()
    local partial = runs("claude")
    partial.process = {}
    own_session{ ["block:2"] = partial }
    pane("here", "block:1", runs("codex"))
    pane("here", "block:2", runs("codex"))
    local screen = settle(show(rows{ { name = "elsewhere", block = "block:1" },
      { name = "partly", block = "block:2" } }))
    assert.truthy(screen:find(ui.identity("elsewhere", "codex"), 1, true))
    assert.truthy(screen:find(ui.identity("partly", "codex"), 1, true))
    assert.equal(4, #jobs)
  end)

  it("never asks its own session about a pane of another computer", function()
    local calls = own_session{ ["block:1"] = runs("claude") }
    replies["here - hosts"] = { hosts = { { host = { label = "Studio" } } } }
    pane("Studio", "block:1", runs("codex"))
    local screen = settle(show(rows{ { name = "planner", block = "block:1@studio", here = "hub" } }))
    assert.truthy(screen:find(ui.identity("planner", "codex"), 1, true))
    assert.are.same({}, calls)
  end)

  it("asks for a long list a few panes at a time", function()
    local answers, items = {}, {}
    for i = 1, 40 do
      answers["block:" .. i] = runs("codex")
      items[i] = { name = "planner " .. i, block = "block:" .. i }
    end
    local calls = own_session(answers)
    local draw = show(rows(items), 60, 50)
    draw()
    local before = 0
    for _ = 1, 8 do
      pass() draw()
      assert.is_true(#calls - before <= 12, #calls - before .. " calls in one pass")
      before = #calls
    end
    assert.equal(80, #calls)
    assert.equal(0, #jobs)
  end)

  it("names the agent first and asks each pane once, however many rows show it", function()
    pane("here", "block:1", runs("codex"))
    held = true
    local draw = show(rows{ { id = "a", name = "planner", block = "block:1" },
      { id = "b", name = "planner", block = "block:1" },
      { id = "c", name = "planner", block = "block:1@studio", here = "studio" } })
    local screen = draw()
    assert.equal(3, select(2, screen:gsub("planner", "")))
    for _ = 1, 4 do pass() draw() end
    assert.equal(1, #jobs)
    held = false
    screen = settle(draw)
    assert.equal(3, select(2, screen:gsub(ui.identity("planner", "codex"):gsub("%p", "%%%0"), "")))
    assert.equal(2, #jobs)
  end)

  it("keeps the bare name without a reliable answer", function()
    pane("here", "block:left", runs(nil, { effective_app = "codex", owner = { pid = 3, name = "codex" } }))
    pane("here", "block:other", runs(nil, { effective_app = "codex", owner = { pid = 7, name = "vim" } }))
    pane("here", "block:down", { program_status = "Connection refused" })
    pane("here", "block:odd", { program_status = { records = "none" }, process = {} })
    local names = { { name = "codex" }, { name = "claude", block = "block:gone" },
      { name = "left", block = "block:left" }, { name = "other", block = "block:other" },
      { name = "down", block = "block:down" }, { name = "odd", block = "block:odd" },
      { name = "unknown", block = "block:left", host = false }, { name = "option", block = "--help" } }
    local draw = show(rows(names), 60, 14)
    local before = draw()
    local after = settle(draw)
    for _, item in ipairs(names) do
      for _, screen in ipairs({ before, after }) do
        assert.truthy(("\n" .. screen):find("\n[ ❯]+" .. item.name), item.name .. " in\n" .. screen)
      end
    end
    for _, job in ipairs(jobs) do assert.falsy(job.name:find("--help", 1, true)) end
  end)

  it("recovers within seconds from a first lookup that failed or came too early", function()
    pane("here", "block:down", { program_status = "Connection refused" })
    pane("here", "block:early", idle("node"))
    pane("Hub", "block:far", runs("codex"))
    replies["here - hosts"] = "Connection refused"
    local draw = show(rows{ { name = "down", block = "block:down" }, { name = "early", block = "block:early" },
      { name = "far", block = "block:far@hub" } })
    for _ = 1, 3 do pass() draw() end
    pane("here", "block:down", runs("codex"))
    pane("here", "block:early", runs("claude-code"))
    replies["here - hosts"] = { hosts = { { host = { label = "Hub" } } } }
    local screen
    for _ = 1, 10 do pass() screen = draw() end
    assert.truthy(screen:find(ui.identity("down", "codex"), 1, true), screen)
    assert.truthy(screen:find(ui.identity("early", "claude"), 1, true), screen)
    assert.truthy(screen:find(ui.identity("far", "codex"), 1, true), screen)
  end)

  it("asks ever less often without an answer, and leaves a closed pane alone", function()
    pane("here", "block:shell", idle("zsh"))
    local draw = show(rows{ { name = "shell", block = "block:shell" }, { name = "gone", block = "block:gone" } })
    local asked = {}
    draw()
    for _ = 1, 290 do pass() draw() end
    for _, job in ipairs(jobs) do asked[job.name] = (asked[job.name] or 0) + 1 end
    assert.equal(1, asked["here block:gone program_status"])
    local tries = asked["here block:shell program_status"]
    assert.is_true(tries >= 4 and tries <= 8, "Asked " .. tries .. " times")
  end)

  it("does not keep listing computers when there are none", function()
    replies["here - hosts"] = { hosts = {} }
    replies["mesh status"] = { running = true }
    replies["mesh machines"] = {}
    local draw = show(rows{ { name = "far", block = "block:far@hub" } })
    draw()
    for _ = 1, 100 do pass() draw() end
    assert.equal(3, #jobs)
  end)

  it("drops the harness of an agent that left its pane, and shows the next one", function()
    pane("here", "block:1", runs("codex"))
    local draw = show(rows{ { name = "planner", block = "block:1" } })
    assert.truthy(settle(draw):find(ui.identity("planner", "codex"), 1, true))
    pane("here", "block:1", idle("zsh"))
    ui.refetch(page)
    assert.falsy(settle(draw):find(ui.identity("planner", "codex"), 1, true))
    pane("here", "block:1", runs("claude-code"))
    for _ = 1, 40 do pass() draw() end
    assert.truthy(draw():find(ui.identity("planner", "claude"), 1, true))
  end)

  it("treats a stored program that is no harness as unknown", function()
    pane("here", "block:1", runs("claude-code"))
    local draw = show(rows{ { name = "planner", program = "agent", block = "block:1" } })
    assert.falsy(draw():find(ui.glyph("agent"), 1, true))
    assert.truthy(settle(draw):find(ui.identity("planner", "claude"), 1, true))
  end)

  it("finds the agent above the command it runs", function()
    local answer = runs(nil, { effective_app = "codex", owner = { pid = 4, name = "codex" } })
    answer.process = { foreground = { pid = 9, name = "git" },
      ancestors = { { pid = 8, name = "sh" }, { pid = 4, name = "codex" } } }
    pane("here", "block:1", answer)
    local screen = settle(show(rows{ { name = "planner", block = "block:1" } }))
    assert.truthy(screen:find(ui.identity("planner", "codex"), 1, true))
  end)

  it("asks the computer that holds the pane, by the label Rex knows", function()
    local hosts = {}
    for i, label in ipairs({ "Lab Box", "Twin", "twin", "-S" }) do hosts[i] = { host = { label = label } } end
    replies["here - hosts"] = { hosts = hosts }
    pane("here", "block:1", runs("claude-code"))
    pane("Lab Box", "block:1", runs("codex"))
    local draw = show(rows{ { name = "there", block = "block:1@lab-box" }, { name = "twin", block = "block:1@twin" },
      { name = "nowhere", block = "block:1@s" }, { name = "here", block = "block:1" } })
    local screen = settle(draw)
    assert.truthy(screen:find(ui.identity("there", "codex"), 1, true))
    assert.truthy(screen:find(ui.identity("here", "claude"), 1, true))
    local asked = {}
    for _, job in ipairs(jobs) do asked[job.name] = (asked[job.name] or 0) + 1 end
    assert.is_true(asked["mesh status"] >= 1)
    asked["mesh status"] = nil
    assert.same({ ["here - hosts"] = 1, ["Lab Box block:1 program_status"] = 1, ["Lab Box block:1 process"] = 1,
      ["here block:1 program_status"] = 1, ["here block:1 process"] = 1 }, asked)
  end)

  it("finds a computer that Mesh names differently, without starting Mesh", function()
    replies["here - hosts"] = { hosts = { { host = { label = "Work" } } } }
    replies["mesh status"] = { running = false }
    replies["mesh machines"] = { { host = "mac-7", rex_host = "Work" }, { host = "mac-8", rex_host = "-S" },
      { host = "mac-9" } }
    pane("Work", "block:1", runs("codex"))
    local draw = show(rows{ { name = "there", block = "block:1@mac-7" }, { name = "bad", block = "block:1@mac-8" },
      { name = "none", block = "block:1@mac-9" } })
    settle(draw)
    for _, job in ipairs(jobs) do assert.are_not.equal("mesh machines", job.name) end
    replies["mesh status"] = { running = true }
    local screen
    for _ = 1, 20 do pass() screen = draw() end
    assert.truthy(screen:find(ui.identity("there", "codex"), 1, true), screen)
    for _, job in ipairs(jobs) do assert.falsy(job.name:find("^%-S")) end
    local listed = 0
    for _, job in ipairs(jobs) do if job.name == "mesh machines" then listed = listed + 1 end end
    assert.equal(1, listed)
  end)

  it("stops asking when the page closes and drops a late answer", function()
    held = true
    pane("here", "block:1", runs("codex"))
    local draw = show(rows{ { name = "planner", block = "block:1" } })
    draw() pass() draw()
    page:shutdown()
    held = false
    pass()
    assert.is_true(jobs[1].killed)
    assert.equal(1, #jobs)
  end)

  it("fits any width and never leaves an icon without its name", function()
    for _, name in ipairs({ "x", "planner", "agent-reviewer-with-a-long-name", "読み手" }) do
      for width = 0, 40 do
        for _, suffix in ipairs({ false, "  ⌂ studio" }) do
          local span = ui.agent({ name = name, program = "codex" }, { width = width, suffix = suffix or nil })
          assert.is_true(ui.width(span[1]) <= width, span[1])
          local rest = span[1]:sub((span.copy_skip or 0) + 1)
          if width >= 2 then assert.truthy(rest:find("%S")) end
          assert.falsy(rest:find("^  "))
        end
      end
    end
    assert.equal("reviewer", ui.agent({ name = "agent-reviewer" }, { width = 8 })[1])
    assert.equal("", ui.agent({ name = "", program = "codex" }, { suffix = " x" })[1])
  end)

  it("follows the icon setting and copies only the name", function()
    for _, icons in ipairs({ true, false }) do
      local span = ui.agent{ name = "planner", program = "claude", icons = icons }
      assert.equal(ui.identity("planner", "claude", icons), span[1])
      assert.equal("planner", span[1]:sub(span.copy_skip + 1))
    end
    assert.is_nil(ui.agent{ name = "A lead" }.copy_skip)
  end)

  it("adds the harness to a document in place", function()
    pane("here", "block:1", runs("claude-code"))
    held = true
    local body = ui.rich_text{ word_wrap = true }
    local agent = { name = "A lead", block = "block:1" }
    local function field()
      local label = ui.agent_pane{ block = "block:1" }
      return { icon = "▣", label = label and "Pane" or "Block", value = label or "block:1", live = field }
    end
    replies["here block:1 inspect"] = { block = { label = "Build queue" } }
    body:set_content(ui.detail_document{ byline = { { "By ", "muted" }, ui.agent(agent), { " today", "muted" } },
      fields = { field() } })
    local draw = show(body)
    local screen = draw()
    assert.truthy(screen:find("By A lead today", 1, true))
    assert.truthy(screen:find("Block  block:1", 1, true))
    -- A selection holds the text still. It changes once that ends.
    draw() pass()
    body.anchor, body.cursor = 3, 9
    assert.equal("A lead", body:selected_text())
    held = false
    settle(draw)
    assert.equal("A lead", body:selected_text())
    body.anchor = nil
    screen = draw()
    assert.truthy(screen:find("By " .. ui.identity("A lead", "claude") .. " today", 1, true), screen)
    assert.truthy(screen:find("Pane  Build queue", 1, true), screen)
    assert.truthy(body:plain_text():find("By A lead today", 1, true))
  end)

  -- Every way to hold the span, built once before the first frame.
  local function prebuilt(span)
    return {
      label = ui.label{ spans = { span } },
      text = ui.label{ text = span },
      cached = ui.label{ cache = true, spans = { "By ", span } },
      cells = ui.cells{ gap = 1, { text = "By", width = 2 }, { spans = { span } } },
      cell = ui.cells{ { text = span } },
      status = ui.status{ left = { { "By ", "muted" } }, right = { span } },
      record = ui.records{ items = { 1 }, render = function() return { { span } } end },
      scrolled = ui.text_view{ text = "", render = function()
        return ui.column{ height = 1, ui.label{ cache = true, spans = { span } } }
      end },
    }
  end

  it("updates a span that was built before the first frame", function()
    pane("here", "block:1", runs("codex"))
    held = true
    for name, body in pairs(prebuilt(ui.agent{ name = "planner", block = "block:1" })) do
      jobs, held = {}, true
      local draw = show(body, 40, 4)
      assert.truthy(draw():find("planner", 1, true), name)
      pass() draw()
      assert.equal(1, #jobs, name .. " asks while it shows")
      held = false
      assert.truthy(settle(draw):find(ui.identity("planner", "codex"), 1, true), name)
      page:shutdown()
      host = { json = host.json, exec = host.exec } -- without the answers of this page
    end
  end)

  it("keeps the bare name of a prebuilt span when its lookup fails late", function()
    pane("here", "block:1", { program_status = "Connection refused" })
    held = true
    local span = ui.agent{ name = "planner", block = "block:1" }
    local draw = show(ui.label{ cache = true, spans = { span, "|" } }, 30, 2)
    for _ = 1, 3 do draw() pass() end
    held = false
    assert.truthy(settle(draw):find("^planner|"))
    -- It recovers without being built again.
    pane("here", "block:1", runs("claude-code"))
    for _ = 1, 40 do pass() draw() end
    assert.truthy(draw():find(ui.identity("planner", "claude") .. "|", 1, true))
  end)

  it("stops asking for a prebuilt span that leaves the screen", function()
    pane("here", "block:1", runs("codex"))
    held = true
    local span, visible = ui.agent{ name = "planner", block = "block:1" }, true
    local row = ui.label{ spans = { span } }
    local empty = ui.label{ text = "empty" }
    local draw = show(ui.component{ build = function() return visible and row or empty end }, 30, 2)
    draw() pass() draw()
    assert.is_not_nil(next(page.drawn_queries))
    visible = false
    draw() pass()
    assert.is_nil(next(page.drawn_queries))
    assert.is_true(jobs[1].killed)
    visible, held = true, false
    assert.truthy(settle(draw):find(ui.identity("planner", "codex"), 1, true))
    page:shutdown()
    local asked = #jobs
    for _ = 1, 5 do pass() end
    assert.equal(asked, #jobs)
  end)

  it("reads a live span once per frame, for measuring and painting alike", function()
    local reads = 0
    local function live() reads = reads + 1 return { "now " .. reads, "info", live = live } end
    local span = { "then", "muted", live = live }
    local draw = show(ui.status{ left = { "By ", span }, right = { span } }, 60, 2)
    assert.truthy(draw():find("By now 1", 1, true))
    assert.equal(1, reads)
    draw()
    assert.equal(2, reads)
    -- A kept span holds only what its owner gave it, never the page.
    assert.same({ "then", "muted", live = live }, span)
    -- A width on the span that a view holds stays its column.
    assert.equal(12, ui.measure{ { "then", live = live, width = 12 } })
  end)

  it("shows the harness of Mesh agents and message parties", function()
    local model = assert(loadfile(root .. "/plugins/mesh/model.lua"))(ui)
    local lead, operator, gone = "lead@studio", "operator@studio", "gone@studio"
    pane("here", "block:1", runs("codex"))
    local function agent(address, from)
      return { address = address, role = "dev", description = "Search", workspace = "", channels = {}, from = from }
    end
    local post = { id = "p", from = lead, to = { { address = gone, status = "read" } }, sent = os.time(),
      message = "Hi" }
    local node = { host = "studio", path = { "studio" }, error = "", messages = 1,
      agents = { agent(lead, "rex:block:1"), agent(operator, "openclaw:operator") } }
    local data = { host = "studio", error = "", posts = { post }, channels = {}, nodes = { node } }
    local draw = show(ui.records{ items = model.nodes(data)[1].children, id_of = function(item) return item.id end,
      render = function(item, w) return model.leaf(item, data, w, w) end }, 60, 10)
    local screen = settle(draw)
    assert.truthy(screen:find(ui.identity("lead", "codex"), 1, true), screen)
    assert.truthy(screen:find("  operator  OpenClaw", 1, true), screen)
    draw = show(ui.records{ items = { post },
      render = function(item, w) return model.post_rows(item, data, w) end }, 60, 6)
    screen = settle(draw)
    assert.truthy(screen:find(ui.identity("lead", "codex") .. " → gone", 1, true), screen)
  end)
end)

describe("The program stored with a pane", function()
  local terminal = "com.superlogical.terminal"
  local shell, node, codex = { pid = 12, name = "zsh" }, { pid = 14, name = "node" }, { pid = 16, name = "codex" }

  -- A missing reply is a call that fails.
  local function program(records, process)
    local answers = { program_status = records and { records = records }, process = process }
    return ui.pane_program({ block = { call = function(_, method)
      return answers[method] or error("No answer")
    end } }, { block_id = "block:1", creator_name = terminal, label = "claude-lead" })
  end
  local function report(owner, app) return { app = "node", effective_app = app or "claude-code", owner = owner } end

  it("is the agent in front, not the one that left a report", function()
    assert.equal("codex", program({ report(node) }, { foreground = codex, ancestors = { shell } }))
    assert.equal("shell", program({ report(node) }, { foreground = shell }))
    -- A new process under the old number.
    assert.equal("codex", program({ report(node) }, { foreground = { pid = 14, name = "codex" } }))
    assert.is_nil(program({ report(node) }, { foreground = { pid = 18, name = "vim" }, ancestors = { shell } }))
  end)

  it("is an agent whose report still has its owner", function()
    assert.equal("claude", program({ report(node) }, { foreground = node, ancestors = { shell } }))
    local tool = { pid = 20, name = "bash" }
    assert.equal("claude", program({ report(node) }, { foreground = tool, ancestors = { node, shell } }))
    assert.equal("codex", program({}, { foreground = codex }))
  end)

  it("takes a report without an owner for the program in front, but not for a shell", function()
    assert.equal("claude", program({ report() }, { foreground = node }))
    assert.equal("codex", program({ report() }, { foreground = codex }))
  end)

  it("stays open for a shell with a report that does not say whose it is", function()
    local wrapper = { pid = 9, name = "node" }
    assert.is_nil(program({ report() }, { foreground = shell }))
    assert.is_nil(program({ report() }, { foreground = shell, ancestors = { wrapper } }))
    assert.equal("codex", program({ report() }, { foreground = shell, ancestors = { codex } }))
    assert.equal("shell", program({ { app = "zsh" } }, { foreground = shell }))
    assert.equal("shell", program({}, { foreground = shell, ancestors = { wrapper } }))
  end)

  it("stays open when Rex does not tell, whatever the name of the pane", function()
    assert.is_nil(program({ report(node) }, nil))
    assert.is_nil(program({ report() }, {}))
    assert.is_nil(program(nil, { foreground = shell }))
    assert.is_nil(program(nil, { foreground = node }))
    assert.equal("codex", program(nil, { foreground = codex }))
  end)
end)
