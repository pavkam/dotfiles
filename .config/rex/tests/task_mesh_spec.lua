-- Mesh must never deliver a previous registration's message to the new occupant.
local tasks = require("tests.support.tasks")
local json = require("tests.support.json")

local function client(app, change)
  local steps, actions = {}, {}
  local block = { block_id = "block:t", session_id = "s" }
  local owner = { pid = 42, name = "agent" }
  local foreground, input = owner, change == "draft" and "unfinished" or ""
  local prompt = app == "codex" and "› " or "❯ "
  local host = { block = {}, json = json, bind = function() end }
  function host.action(spec) actions[spec.name] = spec end
  function host.call(method, args)
    if method == "session.list" then return { sessions = { { session_id = "s" } } } end
    if method == "session.list_blocks" then return { blocks = { block } } end
    if method == "block.event" then
      steps[#steps + 1] = args.event.type
      input = args.event.payload.text
      return true
    end
  end
  function host.exec()
    error("Mesh must not consult the board for a thread")
  end
  function host.block.call(_, method, args)
    if method == "program_status" then
      return { records = { { app = app, state = "idle", owner = owner } } }
    elseif method == "process" then
      return { foreground = foreground }
    elseif method == "format" then
      if change == "before paste" or (change == "before enter" and input ~= "") then
        foreground = { pid = 43, name = "sh" }
      end
      return { content = "────────\n" .. prompt .. input .. "\n────────\n" }
    elseif method == "write" then
      steps[#steps + 1] = args.data
      return true
    end
  end
  function host.sleep(seconds)
    steps[#steps + 1] = seconds
  end
  if change == "shell" then foreground = { pid = 1, name = "sh" } end
  _G.rex = host
  local sidebar = { terminal = "terminal", source = function() return block end }
  dofile(tasks.plugin .. "/init.lua").setup({ root = tasks.plugin, ui = {}, sidebar = sidebar, key = "ctrl+t" })
  return function(expected_app, pid, id)
    local result = actions.mesh_message.run(block, { message = "Ready", expected_block = id or block.block_id,
      expected_app = expected_app or app, expected_pid = pid or 42 })
    return { result.status, steps }
  end
end

describe("Mesh delivery", function()
  local saved
  before_each(function() saved = _G.rex end)
  after_each(function() _G.rex = saved end)

  it("binds the request to the registered block, application and PID", function()
    local deliver = client("codex")
    assert.has_error(function() deliver(nil, nil, "block:elsewhere") end, "Mesh target changed")
    assert.are.same({ "failed", {} }, deliver("claude-code"))
    assert.are.same({ "failed", {} }, deliver("codex", 43))
    assert.are.same({ "failed", {} }, client("codex", "shell")())
  end)

  it("checks the live foreground after reading the draft and before Enter", function()
    for _, app in ipairs({ "claude-code", "codex" }) do
      assert.are.same({ "held", {} }, client(app, "draft")())
      assert.are.same({ "failed", {} }, client(app, "before paste")())
      local delay = app == "codex" and 1 or 0.5
      assert.are.same({ "failed", { "paste", delay } }, client(app, "before enter")())
      assert.are.same({ "delivered", { "paste", delay, "\r" } }, client(app)())
    end
  end)
end)

-- Screens as Claude Code 2.1 and Codex 0.180 draw them in a narrow pane: the
-- composer sits between two rules and scrolls once the text outgrows it.
local rule = string.rep("─", 48)
local nbsp = "\194\160"

local function wrap(text, width)
  local rows, row = {}, ""
  for word in text:gmatch("%S+") do
    if row ~= "" and #row + #word + 1 > width then rows[#rows + 1], row = row, "" end
    row = row == "" and word or row .. " " .. word
    while #row > width do rows[#rows + 1], row = row:sub(1, width), row:sub(width + 1) end
  end
  rows[#rows + 1] = row
  return rows
end

local function draw(app, input, visible, history, ghost)
  local rows = input == "" and { ghost or "" } or wrap(input, 44)
  local hidden = math.max(0, #rows - (visible or #rows))
  local lines = { history or "⏺ Done.", "" }
  local top = rule
  if hidden > 0 and app == "claude-code" then top = "─── ↑ " .. hidden .. " more " .. string.rep("─", 34) end
  lines[#lines + 1] = top
  for i = hidden + 1, #rows do
    if app == "claude-code" then
      lines[#lines + 1] = (i == 1 and "❯" .. nbsp or "  ") .. rows[i]
    elseif i == hidden + 1 then
      lines[#lines + 1] = "› " .. rows[i] .. (hidden > 0 and "    ↑" or "")
    else
      lines[#lines + 1] = "  " .. rows[i]
    end
  end
  lines[#lines + 1] = rule
  lines[#lines + 1] = "  ⏵⏵ bypass permissions on"
  return table.concat(lines, "   \n")
end

-- The longest notice Mesh types: 600 characters.
local header = "[build-lead lead hub block:01a2b6c8-8cdd-7128-8161-ab57f9aa949c] "
local pointer = " Read the full message with mesh inbox --agent agent-mesh-dev."
local body = string.rep("evidence ", 80)
local notice = header .. body:sub(1, 600 - #header - #pointer - 1) .. "…" .. pointer

local function send(app, opts)
  local steps, actions, input = {}, {}, opts.before or ""
  local block = { block_id = "block:t", session_id = "s" }
  local owner = { pid = 42, name = "agent" }
  local host = { block = {}, json = json, bind = function() end }
  function host.action(spec) actions[spec.name] = spec end
  function host.call(method, args)
    if method == "session.list" then return { sessions = { { session_id = "s" } } } end
    if method == "session.list_blocks" then return { blocks = { block } } end
    steps[#steps + 1] = args.event.type
    input = args.event.payload.text
    return true
  end
  function host.block.call(_, method, args)
    if method == "program_status" then return { records = { { app = app, state = "idle", owner = owner } } } end
    if method == "process" then return { foreground = owner } end
    if method == "format" then
      assert(args.format == "vt", "dim text is only visible with styles")
      local shown = input
      if opts.screen then return { content = opts.screen(shown) } end
      if shown ~= "" and opts.shown then shown = opts.shown(shown) end
      return { content = draw(app, shown, opts.visible, opts.history, opts.ghost) }
    end
    steps[#steps + 1] = args.data
    return true
  end
  function host.sleep(seconds) steps[#steps + 1] = seconds end
  _G.rex = host
  local sidebar = { terminal = "terminal", source = function() return block end }
  dofile(tasks.plugin .. "/init.lua").setup({ root = tasks.plugin, ui = {}, sidebar = sidebar, key = "ctrl+t" })
  local result = actions.mesh_message.run(block, { message = opts.message or notice, expected_block = "block:t",
    expected_app = app, expected_pid = 42 })
  return { result.status, steps }
end

describe("Mesh submission in a narrow pane", function()
  local saved
  before_each(function() saved = _G.rex end)
  after_each(function() _G.rex = saved end)

  for app, delay in pairs({ ["claude-code"] = 0.5, codex = 1 }) do
    local entered = { "delivered", { "paste", delay, "\r" } }
    local refused = { "failed", { "paste", delay } }

    it("submits the longest notice to " .. app .. ", wrapped or scrolled", function()
      for _, visible in ipairs({ 40, 14, 7, 3 }) do
        assert.are.same(entered, send(app, { visible = visible }), "visible rows " .. visible)
      end
    end)

    it("holds while " .. app .. " has a draft, even one scrolled out of its prompt", function()
      assert.are.same({ "held", {} }, send(app, { before = "unfinished" }))
      assert.are.same({ "held", {} }, send(app, { before = body, visible = 3 }))
    end)

    it("never submits changed or collapsed input to " .. app, function()
      for _, visible in ipairs({ 40, 3 }) do
        assert.are.same(refused, send(app, { visible = visible, shown = function(text) return text .. " and more" end }))
        assert.are.same(refused, send(app, { visible = visible, shown = function() return "[Pasted text #1]" end }))
      end
    end)
  end

  local function sgr(codes) return "\27[" .. codes .. "m" end
  local dim, inverse, off, grey = sgr(2), sgr(7), sgr(0), sgr("38;2;168;168;168")

  it("types over a dim suggestion in an empty composer", function()
    -- As Claude Code draws them, also with the cursor over the first letter.
    for _, ghost in ipairs({ dim .. "Task 32 is in review, check it" .. off,
        inverse .. "T" .. off .. dim .. "ask 32 is in review" .. off }) do
      assert.are.same({ "delivered", { "paste", 0.5, "\r" } }, send("claude-code", { ghost = ghost }))
    end
    assert.are.same({ "delivered", { "paste", 1, "\r" } },
      send("codex", { ghost = dim .. "Summarize recent commits" .. off }))
  end)

  it("still holds for typed text that carries styles", function()
    for _, typed in ipairs({ grey .. "real words" .. off, inverse .. "h" .. off .. "alf typed",
        "x" .. inverse .. " " .. off, "/rev" .. dim .. "iew" .. off, inverse .. "y" .. off }) do
      for _, app in ipairs({ "claude-code", "codex" }) do
        assert.are.same({ "held", {} }, send(app, { ghost = typed }), app .. " " .. typed:gsub("\27", "ESC"))
      end
    end
  end)

  it("reads the Codex input that has no rules and animated dots around it", function()
    -- As Codex 0.180 draws it in Rex. The dots go once something is typed,
    -- and a long input in a narrow pane starts far above the footer.
    local function screen(typed)
      return function(input)
        local lines = { "  Local  ⌃x b cycle", "    ⠈                    ⢀  ⠈   ⠁" }
        if input == "" then input = typed end
        if input == "" then
          lines[#lines + 1] = sgr(1) .. "›" .. off .. "⠁" .. dim .. "Ask Codex to do anything" .. off .. "   ⠈"
        else
          for i, row in ipairs(wrap(input, 30)) do lines[#lines + 1] = (i == 1 and "› " or "  ") .. row end
        end
        for _, row in ipairs({ "      ⠠             ⠠        ⢀", "  GPT-6.3 Astra persistent", "  mesh",
            "  ← for agents · ? for shortcuts" }) do
          lines[#lines + 1] = row
        end
        return table.concat(lines, "\r\n")
      end
    end
    assert.are.same({ "delivered", { "paste", 1, "\r" } }, send("codex", { screen = screen("") }))
    assert.are.same({ "held", {} }, send("codex", { screen = screen("half typed") }))
  end)

  it("ignores a prompt glyph in the transcript", function()
    local history = "❯" .. nbsp .. "earlier request\n\n⏺ Done."
    assert.are.same({ "delivered", { "paste", 0.5, "\r" } }, send("claude-code", { history = history, visible = 3 }))
    -- The transcript shows the whole notice, the composer something else.
    assert.are.same({ "failed", { "paste", 0.5 } }, send("claude-code", {
      history = "❯ " .. notice, shown = function() return "something else" end }))
  end)
end)
