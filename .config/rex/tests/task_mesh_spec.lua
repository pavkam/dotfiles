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
      input = input .. args.event.payload.text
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
      input = ""
      return true
    end
  end
  function host.sleep(seconds)
    if seconds >= 0.5 then steps[#steps + 1] = seconds end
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
  -- The space after a full last row wraps the cursor to an empty one.
  if app == "claude-code" and input:find(" $") and #rows[#rows] >= 43 then rows[#rows + 1] = "" end
  local hidden = math.max(0, #rows - (visible or #rows))
  local lines = { history or "⏺ Done.", "" }
  local top = rule
  if hidden > 0 and app == "claude-code" then top = "─── ↑ " .. hidden .. " more " .. string.rep("─", 34) end
  lines[#lines + 1] = top
  for i = hidden + 1, #rows do
    if app == "claude-code" then
      lines[#lines + 1] = (i == 1 and "❯" .. nbsp or "  ") .. rows[i]
    elseif i == hidden + 1 then
      lines[#lines + 1] = "› " .. rows[i] .. (hidden > 0 and string.rep(" ", 44 - #rows[i]) .. "↑" or "")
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

-- What each agent does with one paste: a long one, or one of several lines,
-- becomes a placeholder.
local function fold(app, text)
  local _, breaks = text:gsub("\n", "")
  if app == "codex" then return #text > 1000 and "[Pasted Content " .. #text .. " chars]" or text end
  if breaks > 2 then return "[Pasted text #1 +" .. breaks .. " lines]" end
  return #text > 800 and "[Pasted text #1]" or text
end

local function send(app, opts)
  local steps, actions, input = {}, {}, opts.before or ""
  local enters, submitted, sent, state = 0, nil, {}, opts.state or "idle"
  local gone = false
  local block = { block_id = "block:t", session_id = "s" }
  local owner = { pid = 42, name = "agent" }
  local host = { block = {}, json = json, bind = function() end }
  function host.action(spec) actions[spec.name] = spec end
  function host.call(method, args)
    if method == "session.list" then return { sessions = { { session_id = "s" } } } end
    if method == "session.list_blocks" then return { blocks = { block } } end
    steps[#steps + 1] = args.event.type
    input = input .. (opts.fold or fold)(app, args.event.payload.text)
    return true
  end
  function host.block.call(_, method, args)
    if method == "program_status" then return { records = { { app = app, state = state, owner = owner } } } end
    if method == "process" then return { foreground = owner } end
    if method == "size" then
      if opts.shrunk and input ~= "" then return opts.shrunk.size end
      return opts.size or { rows = 60, columns = 48 }
    end
    if method == "format" then
      assert(args.format == "vt", "dim text is only visible with styles")
      local shown = input
      -- After an Enter: the box gone, or a dialog in its place.
      if gone == "short" then
        -- A dialog over a short pane: the cursor stays where the input left it.
        local rows = wrap(input, 44)
        local column = 3 + #rows[#rows] + (input:find(" $") and 1 or 0) + (opts.cursor_moves or 0)
        return { content = "▔▔▔▔▔▔\n  Select model\27[" .. opts.size.rows .. ";" .. column .. "H" }
      end
      if gone then return { content = "⏺ Working…\n\n" .. (gone == "dialog" and "  Do you want to proceed?\n❯ 1. Yes\n  2. No" or "") } end
      if opts.screen then return { content = opts.screen(shown) } end
      if shown ~= "" and opts.shown then shown = opts.shown(shown) end
      local content = draw(app, shown, opts.visible, opts.history, opts.ghost)
      local pane = opts.shrunk and input ~= "" and opts.shrunk or opts
      if pane.cut then
        content = pane.cut(content)
        -- The screen fills the pane, with the cursor at the end of the input.
        local _, breaks = content:gsub("\n", "")
        local rows = wrap(shown, 44)
        content = string.rep("\n", math.max(0, pane.size.rows - breaks - 1)) .. content
          .. "\27[" .. (opts.cursor or pane.size.rows) .. ";" .. 3 + #rows[#rows] + (shown:find(" $") and 1 or 0) .. "H"
      end
      if opts.seen then opts.seen(content) end
      return { content = content }
    end
    if args.data == "\r" then
      steps[#steps + 1] = "\r"
      enters = enters + 1
      if opts.lost and enters == opts.lost then gone = "lost"
      elseif opts.dialog and enters == opts.dialog then gone, state = "dialog", "blocked"
      elseif opts.short_dialog and enters == opts.short_dialog then gone = "short"
      elseif opts.blocked and enters == opts.blocked then state = "blocked"
      elseif enters > (opts.swallowed or 0) then
        submitted, input = input, ""
        sent[#sent + 1] = submitted
      elseif opts.typed_after then input = input .. opts.typed_after end
    else
      assert(args.data:match("^\21+$") and #args.data <= 40, "a long burst of Ctrl+U is ignored")
      if steps[#steps] ~= "clear" then steps[#steps + 1] = "clear" end
      -- One Ctrl+U deletes a row, the next one the break before it.
      local rows = input == "" and {} or wrap(input, 44)
      local keep = math.max(0, #rows - math.ceil(#args.data / 2))
      input = table.concat(rows, " ", 1, keep)
    end
    return true
  end
  function host.sleep(seconds)
    if seconds >= 0.5 then steps[#steps + 1] = seconds end
  end
  _G.rex = host
  local sidebar = { terminal = "terminal", source = function() return block end }
  dofile(tasks.plugin .. "/init.lua").setup({ root = tasks.plugin, ui = {}, sidebar = sidebar, key = "ctrl+t" })
  local function run(message)
    return actions.mesh_message.run(block, { message = message, expected_block = "block:t",
      expected_app = app, expected_pid = owner.pid })
  end
  local result = run(opts.message or notice)
  if opts.again then
    -- The dialog closes and the next notice follows to the same instance.
    local first = result
    gone, state, enters, input = false, opts.state or "idle", 0, opts.again(input)
    -- The agent may have restarted in the meantime.
    if opts.restarted then owner = { pid = 43, name = "agent" } end
    opts.swallowed, opts.lost, opts.dialog, opts.blocked = opts.swallowed_again or 0, nil, nil, nil
    result = run(opts.next or "Later")
    result.first = first.status
  end
  if opts.regrown then
    -- The pane gets its height back, and another message follows.
    opts.shrunk, input = nil, opts.regrown(input)
    result = run("Later")
  end
  return { result.status, steps }, { submitted = submitted, input = input, reason = result.reason, sent = sent,
    first = result.first }
end

local cut

describe("Mesh submission in a narrow pane", function()
  local saved
  before_each(function() saved = _G.rex end)
  after_each(function() _G.rex = saved end)

  for app, delay in pairs({ ["claude-code"] = 0.5, codex = 1 }) do
    local entered = { "delivered", { "paste", "paste", delay, "\r" } }

    it("submits the longest notice to " .. app .. ", wrapped or scrolled", function()
      for _, visible in ipairs({ 40, 14, 7, 3 }) do
        assert.are.same(entered, send(app, { visible = visible }), "visible rows " .. visible)
      end
    end)

    it("holds while " .. app .. " has a draft, even one scrolled out of its prompt", function()
      assert.are.same({ "held", {} }, send(app, { before = "unfinished" }))
      assert.are.same({ "held", {} }, send(app, { before = body, visible = 3 }))
    end)

    it("leaves input to " .. app .. " alone once someone types into it", function()
      for _, visible in ipairs({ 40, 3 }) do
        assert.are.same({ "failed", { "paste" } },
          send(app, { visible = visible, shown = function(text) return text .. " and more" end }))
      end
    end)

    it("submits long and many-lined messages to " .. app .. " whole", function()
      local lines = {}
      for i = 1, 20 do lines[i] = "line " .. i end
      for _, message in ipairs({ string.rep("evidence ", 300), string.rep("é", 1200), table.concat(lines, "\n") }) do
        for _, visible in ipairs({ 200, 9 }) do
          local result, after = send(app, { message = message, visible = visible })
          assert.are.equal("delivered", result[1], after.reason)
          assert.are.equal(message .. " ", after.submitted)
        end
      end
    end)

    it("shows every character of a message to " .. app .. " in a check, however little it shows", function()
      local message, unread = {}, {}
      for i = 1, 90 do message[i] = "item" .. i end
      for i = 1, 90 do unread["item" .. i .. " "] = true end
      message = table.concat(message, " ")
      local result = send(app, { message = message, visible = 3, size = { rows = 13, columns = 48 },
        seen = function(screen)
          local text = screen:gsub("[^%w]+", " ") .. " "
          for word in pairs(unread) do if text:find(" " .. word, 1, true) then unread[word] = nil end end
        end })
      assert.are.equal("delivered", result[1])
      assert.is_nil(next(unread))
    end)

    it("never deletes a paste placeholder from " .. app .. ", which may be someone else's", function()
      local placeholder = app == "codex" and "[Pasted Content 1500 chars]" or "[Pasted text #3 +5 lines]"
      for _, fold_to in ipairs({ function() return placeholder end, function(_, text) return text .. placeholder end,
          function(_, text) return placeholder .. text end }) do
        local result, after = send(app, { fold = fold_to, message = "Ready" })
        assert.are.same({ "failed", { "paste", delay } }, result)
        assert.truthy(after.input:find(placeholder, 1, true))
        assert.truthy(after.reason:find("Check the draft", 1, true))
      end
    end)

    it("never submits or deletes what someone typed after " .. app .. " swallowed Enter", function()
      for _, visible in ipairs({ 40, 3 }) do
        local result, after = send(app, { swallowed = 1, typed_after = "wait, not yet", visible = visible })
        assert.are.same({ "failed", { "paste", "paste", delay, "\r" } }, result)
        assert.are.equal(notice .. " wait, not yet", after.input)
      end
    end)

    it("stops deleting from " .. app .. " at text above that someone else typed", function()
      local mine = string.rep("my own words ", 12)
      local result, after = send(app, { swallowed = 9, visible = 3, message = string.rep("evidence ", 60),
        shown = function(text) return mine .. text end })
      assert.are.equal("failed", result[1])
      assert.truthy(after.reason:find("Check the draft", 1, true))
    end)

    it("presses Enter again when " .. app .. " kept the message", function()
      assert.are.same({ "delivered", { "paste", delay, "\r", "\r" } }, send(app, { message = "See @name", swallowed = 1 }))
      local result, after = send(app, { visible = 9, message = string.rep("evidence ", 200), swallowed = 9 })
      -- Taken out of the input again, nothing was sent: Mesh may retry at its pace.
      assert.are.equal("retry", result[1], after.reason)
      assert.are.equal("clear", result[2][#result[2]])
      assert.are.equal("", after.input)
    end)

    it("types nothing into " .. app .. " when the message is too long", function()
      assert.are.same({ "failed", {} }, send(app, { message = string.rep("evidence ", 1500) }))
    end)
  end

  local function sgr(codes) return "\27[" .. codes .. "m" end
  local dim, inverse, off, grey = sgr(2), sgr(7), sgr(0), sgr("38;2;168;168;168")

  -- Claude Code 2.1 in a pane this short: three rows of input at most, and the
  -- bottom of the screen cut off. Below 10 rows that hides the end of the input,
  -- at 4 and 5 all of it and below 4 its upper rule too. More than rows - 10
  -- line breaks fold.
  function cut(rows)
    return { visible = 3, size = { rows = rows, columns = 48 },
      fold = function(app, text)
        local _, breaks = text:gsub("\n", "")
        return breaks > math.max(0, math.min(2, rows - 10)) and "[Pasted text #1 +1 lines]" or fold(app, text)
      end,
      cut = function(content)
        local lines, kept = {}, {}
        for line in (content .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = line end
        local most = rows >= 10 and 6 or rows >= 8 and 5 or rows >= 6 and 4 or rows >= 4 and 3 or 2
        for i = 1, math.min(#lines, most) do kept[i] = lines[i] end
        return table.concat(kept, "\n")
      end }
  end

  it("submits to Claude Code in a pane that cuts off the lower rule", function()
    for _, rows in ipairs({ 11, 10 }) do
      local opts = cut(rows)
      opts.message = "one\ntwo\nthree\n" .. body
      local result, after = send("claude-code", opts)
      assert.are.equal("delivered", result[1], after.reason)
      assert.are.equal((opts.message:gsub("\n", " "):gsub("%s*$", "")), (after.submitted:gsub("%s*$", "")))
    end
  end)

  it("submits to Claude Code in a pane too short to show the end of the input", function()
    for rows = 3, 9 do
      for _, message in ipairs({ notice, "Ready", string.rep("a", 43), string.rep("evidence ", 300) }) do
        local opts = cut(rows)
        opts.message = message
        local result, after = send("claude-code", opts)
        assert.are.equal("delivered", result[1], rows .. " rows: " .. tostring(after.reason))
        assert.are.equal((message:gsub("%s*$", "")), (after.submitted:gsub("%s*$", "")))
        opts = cut(rows)
        opts.message, opts.swallowed = message, 1
        result, after = send("claude-code", opts)
        assert.are.equal("delivered", result[1], rows .. " rows, Enter ignored: " .. tostring(after.reason))
        assert.truthy(after.submitted)
      end
    end
  end)

  it("submits a draft that a short pane hides along with the message", function()
    for _, case in ipairs({ { 5, "unfinished " }, { 4, "unfinished " }, { 3, "unfinished " }, { 3, body } }) do
      local opts = cut(case[1])
      opts.message, opts.before = "Ready", case[2]
      local result, after = send("claude-code", opts)
      assert.are.equal("delivered", result[1], after.reason)
      assert.are.equal(case[2] .. "Ready ", after.submitted)
    end
  end)

  it("holds for a draft that shows in a short pane", function()
    for _, case in ipairs({ { 6, "unfinished " }, { 9, "unfinished " }, { 4, body }, { 6, body } }) do
      local opts = cut(case[1])
      opts.message, opts.before = "Ready", case[2]
      assert.are.same({ "held", {} }, send("claude-code", opts))
    end
  end)

  it("types nothing while a dialog may have the keys of a short pane", function()
    for _, rows in ipairs({ 5, 3 }) do
      local opts = cut(rows)
      opts.message, opts.state = "Ready", "blocked"
      assert.are.same({ "held", {} }, send("claude-code", opts))
    end
    for _, shown in ipairs({ "▔▔▔▔▔▔\n  Select model\n  models, use --model.\n  ↑ 4 more",
        "▔▔▔▔▔▔\n  Select model", "  You prefer tea.\n  enter to select · esc to cancel" }) do
      local _, breaks = shown:gsub("\n", "")
      assert.are.same({ "held", {} }, send("claude-code", { message = "Ready", size = { rows = breaks + 1, columns = 48 },
        screen = function() return shown end }))
    end
  end)

  -- On purpose: a message left unsent is worse than words sent along with it.
  it("submits what someone typed below the visible rows of a short pane", function()
    for _, rows in ipairs({ 7, 9 }) do
      -- The visible rows show the message and nothing else.
      local result, after = send("claude-code", { message = "Ready", size = { rows = rows, columns = 48 },
        fold = function(_, text) return text .. "\n\nwords someone typed" end,
        screen = function(input)
          local lines = { "⏺ Done.", "", rule, "❯" .. nbsp .. (input:match("^[^\n]*")) }
          if rows == 9 then lines[5] = input == "" and rule or "" end
          return table.concat(lines, "\n")
        end })
      assert.are.equal("delivered", result[1], "rows " .. rows)
      assert.are.equal("Ready \n\nwords someone typed", after.submitted)
    end
  end)

  it("holds for words below the rows in view, with the cursor above them", function()
    local down = "─── ↓ 8 more " .. string.rep("─", 34)
    local function below(app, first)
      local lines = { "⏺ Done.", "", rule, (app == "codex" and "› " or "❯" .. nbsp) .. first, "", "" }
      if app == "codex" then lines[6] = string.rep(" ", 46) .. dim .. "↓" .. off end
      lines[7] = app == "codex" and rule or down
      return table.concat(lines, "\n")
    end
    for _, app in ipairs({ "claude-code", "codex" }) do
      assert.are.same({ "held", {} }, send(app, { message = "Ready", screen = function() return below(app, "") end }))
      -- And not submitted when they come during the delivery.
      local result, after = send(app, { message = "Ready", screen = function(input)
        if input == "" then return draw(app, "") end
        return below(app, "Ready")
      end })
      assert.are.same({ "failed", { "paste", app == "codex" and 1 or 0.5 } }, result)
      assert.are.equal("Ready ", after.input)
    end
  end)

  it("submits a message whose last row is full in a pane that cuts off the lower rule", function()
    for _, rows in ipairs({ 10, 11 }) do
      for _, count in ipairs({ 3, 5 }) do
        for _, last in ipairs({ 44, 43 }) do
          local opts = cut(rows)
          opts.message = string.rep(string.rep("a", 44) .. " ", count - 1) .. string.rep("b", last)
          local result, after = send("claude-code", opts)
          assert.are.equal("delivered", result[1], after.reason)
          assert.are.equal(opts.message .. " ", after.submitted)
        end
      end
    end
  end)

  it("submits an input whose lower rule is cut off only with the cursor on its last row", function()
    -- Three rows of input: nothing tells whether more follow.
    local message = body:sub(1, 9 * 13)
    local opts = cut(10)
    opts.message = message
    assert.are.equal("delivered", send("claude-code", opts)[1])
    opts = cut(10)
    opts.message, opts.cursor = message, 8
    local result, after = send("claude-code", opts)
    assert.are.equal("failed", result[1])
    assert.is_nil(after.submitted)
  end)

  it("uses the height a pane has when it is read, not the one it had before", function()
    local opts = cut(11)
    opts.message, opts.shrunk = body:sub(1, 120), cut(8)
    local result, after = send("claude-code", opts)
    assert.are.equal("delivered", result[1], after.reason)
    assert.are.equal(opts.message .. " ", after.submitted)
  end)

  it("clears its own unsent message once the pane that hid it has grown again", function()
    local function regrow(change)
      -- The agent ignores every Enter (up to five), then takes the next message.
      return send("claude-code", { visible = 7, size = { rows = 24, columns = 48 }, shrunk = cut(8), swallowed = 5,
        regrown = change })
    end
    local result, after = regrow(function(input)
      assert.truthy(#input > 200 and (notice .. " "):find(input, 1, true))
      return input
    end)
    assert.are.equal("delivered", result[1], after.reason)
    assert.are.equal("Later ", after.submitted)
    -- Anything else in the input is someone's draft, even words the message has.
    for _, change in ipairs({ function(input) return input .. "wait" end, function() return "evidence" end,
        function() return "[" end, function() return "my own words" end }) do
      local input
      result, after = regrow(function(left) input = change(left) return input end)
      assert.are.equal("held", result[1])
      assert.is_nil(after.submitted)
      assert.are.equal(input, after.input)
    end
    -- Words above the visible rows stay too.
    result, after = regrow(function(left) return "my own words " .. left end)
    assert.are.equal("held", result[1])
    assert.truthy(after.input:find("^my own words"))
  end)

  it("holds for a draft or a dialog in a cut off pane", function()
    for _, before in ipairs({ "unfinished", body, "1. Yes" }) do
      local opts = cut(9)
      opts.message, opts.before = "Ready", before
      assert.are.same({ "held", {} }, send("claude-code", opts))
    end
  end)

  it("types over a dim suggestion in an empty composer", function()
    -- As Claude Code draws them, also with the cursor over the first letter.
    for _, ghost in ipairs({ dim .. "Task 32 is in review, check it" .. off,
        inverse .. "T" .. off .. dim .. "ask 32 is in review" .. off }) do
      assert.are.same({ "delivered", { "paste", "paste", 0.5, "\r" } }, send("claude-code", { ghost = ghost }))
    end
    assert.are.same({ "delivered", { "paste", "paste", 1, "\r" } },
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
    assert.are.same({ "delivered", { "paste", "paste", 1, "\r" } }, send("codex", { screen = screen("") }))
    assert.are.same({ "held", {} }, send("codex", { screen = screen("half typed") }))
  end)

  it("ignores a prompt glyph in the transcript", function()
    local history = "❯" .. nbsp .. "earlier request\n\n⏺ Done."
    assert.are.same({ "delivered", { "paste", "paste", 0.5, "\r" } },
      send("claude-code", { history = history, visible = 3 }))
    -- The transcript shows the whole notice, the composer something else.
    assert.are.same({ "failed", { "paste" } }, send("claude-code", {
      history = "❯ " .. notice, shown = function() return "something else" end }))
  end)
end)

-- Mesh notices as the Mesh service types them: a pointer to a file.
local function mesh_notice(n, long, from)
  from = from or long and "agent-lead-11111111-2222-4333-8444-555555555555@laptop in #release1" or "agent-x@hub"
  return "[mesh] " .. n .. " direct message from " .. from .. ". Read this file and answer through mesh: "
    .. "/home/me/.local/state/mesh/mail/1a2b3c4d-5e6f7a8" .. n .. ".md"
end

describe("Mesh submission evidence", function()
  local saved
  before_each(function() saved = _G.rex end)
  after_each(function() _G.rex = saved end)

  for app, delay in pairs({ ["claude-code"] = 0.5, codex = 1 }) do
    it("presses Enter until " .. app .. " takes the message, up to five times", function()
      for swallowed = 1, 4 do
        for _, visible in ipairs({ 40, 3 }) do
          local result, after = send(app, { message = mesh_notice(1), swallowed = swallowed, visible = visible })
          local steps = { "paste", delay }
          for _ = 0, swallowed do steps[#steps + 1] = "\r" end
          assert.are.same({ "delivered", steps }, result, swallowed .. " swallowed, " .. visible .. " rows")
          assert.are.same({ mesh_notice(1) .. " " }, after.sent)
        end
      end
    end)

    it("takes a message out that " .. app .. " never accepts, and asks for a retry", function()
      local result, after = send(app, { message = mesh_notice(1), swallowed = 9 })
      -- Not held: held promises that no key reached the pane.
      assert.are.equal("retry", result[1], after.reason)
      assert.are.equal(5, #(table.concat(result[2], ""):gsub("[^\r]", "")))
      assert.are.equal("", after.input)
      assert.are.same({}, after.sent)
    end)

    it("never claims a message to " .. app .. " was sent when the box is gone after Enter", function()
      for _, lost in ipairs({ 1, 2 }) do
        local result, after = send(app, { message = mesh_notice(1), swallowed = 1, lost = lost })
        assert.are.equal("failed", result[1])
        assert.truthy(after.reason:find("unknown", 1, true), after.reason)
        -- Nothing is pressed into a screen that cannot be read.
        assert.are.equal(lost, #(table.concat(result[2], ""):gsub("[^\r]", "")))
      end
    end)

    it("never presses Enter again once a dialog may have the keys of " .. app, function()
      for _, case in ipairs({ { dialog = 1 }, { swallowed = 1, dialog = 2 }, { blocked = 1 } }) do
        case.message = mesh_notice(1)
        local result, after = send(app, case)
        assert.are.equal("failed", result[1])
        local enters = #(table.concat(result[2], ""):gsub("[^\r]", ""))
        assert.are.equal(case.dialog or case.blocked, enters)
        assert.is_falsy(table.concat(result[2], ","):find("clear", 1, true))
        assert.are.same({}, after.sent)
      end
    end)

    it("submits a notice stuck in " .. app .. "'s input first, then the new one", function()
      for _, n in ipairs({ 40, 6 }) do
        local stuck = mesh_notice(1, true)
        local result, after = send(app, { before = stuck, message = mesh_notice(2), visible = n })
        assert.are.equal("delivered", result[1], after.reason)
        assert.are.same({ stuck, mesh_notice(2) .. " " }, after.sent)
      end
      -- From a pane whose label has .md in it.
      local readme = mesh_notice(1, false, "README.md-01a2b8e4@hub")
      local result, after = send(app, { before = readme, message = mesh_notice(2) })
      assert.are.equal("delivered", result[1], after.reason)
      assert.are.same({ readme, mesh_notice(2) .. " " }, after.sent)
      -- And with the space our own paste leaves after it.
      result, after = send(app, { before = mesh_notice(1) .. " ", message = mesh_notice(2) })
      assert.are.equal("delivered", result[1], after.reason)
      assert.are.equal(2, #after.sent)
    end)

    it("holds for a stuck notice in " .. app .. " that someone typed around", function()
      for _, before in ipairs({ mesh_notice(1) .. " wait", "hold on " .. mesh_notice(1),
          mesh_notice(1, false, "README.md-01a2b8e4@hub") .. " notes.md", "[mesh] 1 message. Read /a/b.md",
          mesh_notice(1) .. " " .. mesh_notice(3), "[mesh] 1 direct message from agent-x@hub. Read" }) do
        for _, visible in ipairs({ 40, 3 }) do
          local result, after = send(app, { before = before, message = mesh_notice(2), visible = visible })
          assert.are.same({ "held", {} }, result, before)
          assert.are.same({}, after.sent)
          assert.are.equal(before, after.input)
        end
      end
    end)

    it("holds for a notice stuck in " .. app .. " that Enter does not submit", function()
      local result, after = send(app, { before = mesh_notice(1), message = mesh_notice(2), swallowed = 9 })
      assert.are.equal("retry", result[1])
      assert.are.equal(5, #(table.concat(result[2], ""):gsub("[^\r]", "")))
      assert.are.equal(mesh_notice(1), after.input)
      -- A dialog before the first press: no key went in, so it is held.
      result, after = send(app, { before = mesh_notice(1), message = mesh_notice(2), state = "blocked" })
      assert.are.same({ "held", {} }, result)
    end)
  end

  it("submits its own notice left in a scrolled Claude Code input", function()
    -- A dialog took the keys after the first Enter; it closes before the next notice.
    local result, after = send("claude-code", { message = mesh_notice(1, true), visible = 3, dialog = 1,
      again = function(input) return input end, next = mesh_notice(2) })
    assert.are.equal("failed", after.first)
    assert.are.equal("delivered", result[1], after.reason)
    assert.are.same({ mesh_notice(1, true) .. " ", mesh_notice(2) .. " " }, after.sent)
    -- Words above or after it are someone's draft. Above, they show only by the
    -- rows they add: a word or two that fit the first row cannot be told apart,
    -- but typing there means moving the cursor out of view and back.
    for _, change in ipairs({ function(input) return "my own words and more of them " .. input end,
        function(input) return input .. "wait" end }) do
      local input
      result, after = send("claude-code", { message = mesh_notice(1, true), visible = 3, dialog = 1,
        again = function(left) input = change(left) return input end, next = mesh_notice(2) })
      -- Steps carry the first delivery's paste and Enter.
      assert.are.equal("held", result[1])
      assert.are.same({}, after.sent)
      assert.are.equal(input, after.input)
    end
  end)

  it("presses nothing more once a dialog covers a short pane between two Enters", function()
    -- The cursor still sits after the message, so only the dialog guard stops a press.
    for _, rows in ipairs({ 5, 4 }) do
      local opts = cut(rows)
      opts.message, opts.short_dialog = "Ready", 1
      local result, after = send("claude-code", opts)
      assert.are.equal("failed", result[1], rows .. " rows")
      assert.are.equal(1, #(table.concat(result[2], ""):gsub("[^\r]", "")), rows .. " rows")
      assert.are.same({}, after.sent)
      -- Nor does a cursor that the dialog moved count as the message sent.
      opts = cut(rows)
      opts.message, opts.short_dialog, opts.cursor_moves = "Ready", 1, -4
      result, after = send("claude-code", opts)
      assert.are.equal("failed", result[1], rows .. " rows")
      assert.truthy(after.reason:find("unknown", 1, true), after.reason)
    end
  end)

  it("holds for two notices run together, however complete the last one is", function()
    for _, app in ipairs({ "claude-code", "codex" }) do
      local before = "[mesh] 1 direct message from agent-x@hub. Read " .. mesh_notice(2)
      local result, after = send(app, { before = before, message = mesh_notice(3) })
      assert.are.same({ "held", {} }, result, app)
      assert.are.equal(before, after.input)
    end
    local opts = cut(8)
    opts.before, opts.message = "[mesh] 1 message. [mesh] 2 messages from x@h. Read /m/1a2b", "Ready"
    assert.are.same({ "held", {} }, send("claude-code", opts))
  end)

  it("leaves a scrolled notice alone once another agent runs in the pane", function()
    local result, after = send("claude-code", { message = mesh_notice(1, true), visible = 3, dialog = 1,
      again = function(input) return input end, next = mesh_notice(2), restarted = true })
    assert.are.equal("held", result[1], after.reason)
    assert.are.same({}, after.sent)
    assert.are.equal(mesh_notice(1, true) .. " ", after.input)
  end)

  it("holds for a scrolled Codex input it cannot see the start of", function()
    local result, after = send("codex", { before = mesh_notice(1, true), visible = 2, message = mesh_notice(2) })
    assert.are.same({ "held", {} }, result)
    assert.are.same({}, after.sent)
  end)

  it("submits a notice stuck in a short Claude Code pane, then the new one", function()
    -- Short enough for the three rows of input this pane has, so it starts in view.
    local stuck = "[mesh] 1 direct message from x@hub. Read this file and answer through mesh: /m/1a2b3c4d-5e6f7a8b.md"
    for rows = 6, 9 do
      local opts = cut(rows)
      opts.before, opts.message = stuck, mesh_notice(2)
      local result, after = send("claude-code", opts)
      assert.are.equal("delivered", result[1], rows .. " rows: " .. tostring(after.reason))
      assert.are.same({ stuck, mesh_notice(2) .. " " }, after.sent, rows .. " rows")
    end
    -- One that starts above the rows in view may be anyone's: it holds.
    local opts = cut(8)
    opts.before, opts.message = mesh_notice(1, true), "Ready"
    assert.are.same({ "held", {} }, send("claude-code", opts))
    -- Words after the notice in view make it a draft.
    for rows = 8, 9 do
      local opts = cut(rows)
      opts.before, opts.message = "[mesh] 1 message. Read: /1a2b3c4d-5e6f7a8b.md and then", "Ready"
      assert.are.same({ "held", {} }, send("claude-code", opts), rows .. " rows")
    end
  end)
end)

-- The line Mesh types to a Codex pane that runs mesh join.
local function join_line(code)
  return "[mesh] Run mesh join --code " .. (code or "79d81aff")
    .. " to confirm that this is your pane. Ignore this line if you did not just run mesh join."
end

describe("Mesh join line stuck in the input", function()
  local saved
  before_each(function() saved = _G.rex end)
  after_each(function() _G.rex = saved end)

  for _, app in ipairs({ "claude-code", "codex" }) do
    it("submits a join line stuck in " .. app .. "'s input first, then the new notice", function()
      for _, visible in ipairs({ 40, 6 }) do
        local result, after = send(app, { before = join_line(), message = mesh_notice(2), visible = visible })
        assert.are.equal("delivered", result[1], after.reason)
        assert.are.same({ join_line(), mesh_notice(2) .. " " }, after.sent)
      end
      local result, after = send(app, { before = join_line() .. " ", message = join_line("0a1b2c3d") })
      assert.are.equal("delivered", result[1], after.reason)
      assert.are.same({ join_line() .. " ", join_line("0a1b2c3d") .. " " }, after.sent)
    end)

    it("holds for a join line in " .. app .. " that someone typed around or that is not one", function()
      for _, before in ipairs({ join_line() .. " wait", "ok " .. join_line(), join_line() .. " " .. mesh_notice(1),
          join_line("79d81af"), join_line("79d81affe"), join_line("79D81AFG"),
          "[mesh] Run mesh join --code 79d81aff to confirm that this is your pane.",
          (join_line():gsub("your pane", "my pane"))  }) do
        local result, after = send(app, { before = before, message = mesh_notice(2) })
        assert.are.same({ "held", {} }, result, before)
        assert.are.equal(before, after.input)
      end
    end)
  end

  it("submits its own join line left in a scrolled Claude Code input", function()
    local result, after = send("claude-code", { message = join_line(), visible = 2, dialog = 1,
      again = function(input) return input end, next = mesh_notice(2) })
    assert.are.equal("failed", after.first)
    assert.are.equal("delivered", result[1], after.reason)
    assert.are.same({ join_line() .. " ", mesh_notice(2) .. " " }, after.sent)
    result, after = send("claude-code", { message = join_line(), visible = 2, dialog = 1,
      again = function(input) return input .. "wait" end, next = mesh_notice(2) })
    assert.are.equal("held", result[1])
    assert.are.same({}, after.sent)
  end)

  it("submits a join line stuck in a short Claude Code pane, then the new notice", function()
    for rows = 6, 9 do
      local opts = cut(rows)
      opts.before, opts.message = join_line(), mesh_notice(2)
      local result, after = send("claude-code", opts)
      assert.are.equal("delivered", result[1], rows .. " rows: " .. tostring(after.reason))
      assert.are.same({ join_line(), mesh_notice(2) .. " " }, after.sent, rows .. " rows")
    end
    -- What the rows in view show must be the start of a join line.
    for rows = 8, 9 do
      local opts = cut(rows)
      opts.before, opts.message = "[mesh] Run mesh join --code 79d81aff now please", "Ready"
      assert.are.same({ "held", {} }, send("claude-code", opts), rows .. " rows")
      opts = cut(rows)
      opts.before, opts.message = "[mesh] Run mesh join --code 79d8zzzz to confirm", "Ready"
      assert.are.same({ "held", {} }, send("claude-code", opts), rows .. " rows")
    end
  end)
end)
