-- The call form of a method and the page of its call, pushed on the Mesh pane. The pane runs mesh commands, so a call is
-- the user's own (human). The fields and the poll are decided in calls.lua.
local ui, _, calls, command = ...
local G = ui.glyphs -- every symbol comes from the toolkit's table, never as a character in a string
local forms = {}

-- What a command printed, or why it could not be run.
local function printed(result, err)
  if not result then return nil, err or "Mesh did not answer" end
  local out = result.stdout or ""
  if not out:find("%S") then return nil, tostring(result.stderr or ""):match("[^\r\n]+") or "Mesh did not answer" end
  return out
end

local save_keys = { F5 = "save", ["\19"] = "save", ["[115;5u"] = "save" }

-- The page of one call: it sends the call, polls for its answer and shows it. `context` names the computer, the interface and
-- the method, and holds the parameters and the method's time limit.
local function call_page(owner, context)
  local call = calls.call{ timeout = context.timeout, decode = rex.json.decode }
  local reader = ui.rich_text{ word_wrap = true }
  local header, state = ui.status{}, ui.status{}
  local page, starter, canceller
  local body_text = calls.body(context.params, rex.json.encode)
  local target = context.interface .. "." .. context.method
  local marks = { starting = "time", waiting = "time", cancelling = "warning", ok = "success",
    error = "error", timeout = "warning" }

  local function show()
    local text, style = call:status(calls.now())
    header.left = { { tostring(G.interface) .. " " .. context.host .. " " .. target, "title" } }
    state.left = { { G[marks[call.state] or "time"] + text, style } }
    if call.trouble and not call.done then state.left[2] = { " " .. (G.sep + call.trouble), "warning" } end
    reader:set_content(ui.detail_document(calls.document(call, context, body_text)), true)
  end

  local function poll()
    local id = call.id
    page:observe("poll", { key = { "mesh", "call", id }, every = 1, idle_every = 1, hidden_every = 2, stale = 0, keep = 0,
      fetch = function(exec)
        local out, err = printed(exec(command("call", "--result", id), { timeout = 20, stdin = "" }))
        if not out then return nil, err end
        return { text = out }
      end }, function(found, result)
      if found then call:polled(found.text, calls.now()) elseif result.error then call.trouble = result.error end
      if call.done then page:unobserve("poll") end
      show()
    end)
  end

  local function cancel()
    canceller:run{ id = call.id }
    show()
  end

  local function running() return not call.done end

  -- The user wants the call stopped. Without its ID that waits for the answer of the command that sends it.
  local function stop()
    if running() and call.state ~= "idle" and call.state ~= "cancelling" then
      if call:cancel(calls.now()) then cancel() end
      show()
    end
  end

  local function begin()
    page:unobserve("poll")
    call:begin(calls.now())
    starter:run{ host = context.host, target = target, body = body_text }
    show()
  end

  page = ui.app{
    host = owner.host, body = ui.column{ header, state, reader }, focus = reader, close_hint = false,
    footer_order = ui.action_order{ "F5", open = false, refresh = false },
    keys = { ["\24"] = "cancel_call", F5 = "run_again", ["\19"] = "run_again", ["[115;5u"] = "run_again" },
    shortcuts = ui.reader_shortcuts{ title = "Call " .. target,
      { "F5", "Run the call again with the same values", alias = "Ctrl+S", short = "Run again" },
      { "Ctrl+X", "Cancel the call that runs", short = "Cancel call" } },
    actions = {
      { label = "Run the call again", key = "F5", section = "Call", action = "run_again", short = "Run again",
        enabled = function() return call.done == true end, reason = "The call still runs" },
      { label = "Cancel the call", key = "Ctrl+X", section = "Call", action = "cancel_call", short = "Cancel call",
        enabled = running, reason = "The call is over" },
    },
    hints = function()
      if running() then return { { "Esc", call.state == "cancelling" and "Leave" or "Cancel call", "warning", action = "quit" } } end
      return { { "F5", "Run again", "success", action = "run_again", priority = 1 }, { "Esc", "Back", "muted", action = "quit" } }
    end,
    copy_label = "Copy the answer",
    selection_value = function()
      local text = calls.copy_text(call)
      if text then return text end
      return nil, "Nothing to copy until the call is answered"
    end,
    on_tick = function()
      if call.done then return false end
      call:tick(calls.now())
      if call.done then page:unobserve("poll") end
      show()
      return true
    end,
    on_key = function(self, key)
      if key == "quit" or key == "close" then
        -- A call that runs is stopped first. Once it is stopped or over, Esc leaves.
        if call.done or call.state == "cancelling" then self.closed = true else stop() end
        return true
      end
      if key == "cancel_call" then stop() return true end
      if key == "run_again" then
        if call.done then begin() end
        return true
      end
      return false
    end,
  }

  canceller = page:mutation{
    scope = "mesh-call-cancel",
    run = function(exec, input)
      local out, err = printed(exec(command("call", "--cancel", input.id), { timeout = 30, stdin = "" }))
      if not out then return nil, err end
      return { text = out }
    end,
    on_success = function(found)
      local ok, data = pcall(rex.json.decode, found.text)
      if ok and type(data) == "table" and type(data.error) == "string" then call:cancel_failed(data.error) end
      show()
    end,
    on_error = function(err)
      call:cancel_failed(err)
      show()
    end,
  }

  starter = page:mutation{
    scope = "mesh-call",
    run = function(exec, input)
      local out, err = printed(exec(command("call", input.host, input.target, "--async", "--json", "-"),
        { stdin = input.body, timeout = 60 }))
      if not out then return nil, err end
      return { text = out }
    end,
    on_success = function(found)
      call:sent(found.text, calls.now())
      if not call.done then
        if call.cancel_asked and call.id then cancel() end
        poll()
      end
      show()
    end,
    on_error = function(err)
      call:failed("mesh", err)
      show()
    end,
  }

  owner:push(page)
  begin()
  return page
end

-- The block of one field: its label, its input and what is said below it.
local function block(field, touch, advance)
  local item = { field = field, items = calls.choices(field), lines = {} }
  local initial, input = calls.initial(field), field.input
  local labels = {}
  for i, choice in ipairs(item.items) do labels[i] = choice.label end
  if input == "bool" then
    item.input = ui.selector{ items = labels, index = calls.index(field, initial), on_change = touch }
    item.rows = 1
  elseif input == "choice" then
    item.input = ui.list{ items = labels, wheel_select = true }
    item.input:select(calls.index(field, initial))
    item.rows = math.min(#item.items, 4)
  elseif input == "text" then
    item.input = ui.editor{ value = initial, word_wrap = true, on_change = touch, background = "input" }
    item.rows = 4
  else
    item.input = ui.field{ value = initial, prefix = G.prompt + "", background = "input", on_change = touch, on_submit = advance }
    item.rows = 1
  end
  item.input.height = item.rows
  item.head = ui.label{ spans = function()
    local spans = { { field.name, "accent" } }
    if field.required then spans[#spans + 1] = { " *", "danger" } end
    spans[#spans + 1] = { "  " .. calls.kind(field), "muted" }
    return spans
  end }
  item.notes = ui.rows(function() return item.lines end)
  item.column = ui.column{ item.head, item.input, item.notes }
  return item
end

-- What a field holds, as the text that calls.value reads.
local function raw(item)
  local input = item.field.input
  if input == "bool" or input == "choice" then
    local chosen = item.items[item.input.index]
    return chosen and chosen.value or ""
  end
  return item.input.value or ""
end

-- The lines under a field: what is wrong with it, what it is for and what it accepts.
local function notes(item, width)
  local lines = {}
  if item.problem then lines[1] = { { tostring(G.alert) .. " " .. item.problem, "warning" } } end
  for _, text in ipairs({ item.field.description, calls.limits(item.field) }) do
    if text ~= "" then
      for _, line in ipairs(ui.wrap_words(text, math.max(1, width - 2))) do lines[#lines + 1] = { { "  " .. line, "muted" } } end
    end
  end
  return lines
end

-- Which fields show, and whether their notes do, in `rows` rows. Everything shows when it fits. Otherwise every field
-- keeps its label and input, and the one with the keyboard its notes too, and a window of fields holds that one.
local function plan(blocks, rows, current, first)
  local whole, heights, shown = 0, {}, {}
  for _, one in ipairs(blocks) do whole = whole + 1 + one.rows + #one.lines end
  local gap = whole + #blocks <= rows and 1 or 0
  local full = whole <= rows
  local sum = 0
  for i, one in ipairs(blocks) do
    heights[i] = 1 + one.rows + ((full or i == current) and #one.lines or 0) + gap
    sum = sum + heights[i]
  end
  if sum <= rows then
    for i in ipairs(blocks) do shown[i] = true end
    return shown, full or false, gap, 1
  end
  first = math.min(first, current)
  local function used(a, b) local total = 0 for i = a, b do total = total + heights[i] end return total end
  while first < current and used(first, current) > rows do first = first + 1 end
  local last, total = first, 0
  while last <= #blocks and total + heights[last] <= rows do total, last = total + heights[last], last + 1 end
  for i = first, math.max(first, last - 1) do shown[i] = true end
  return shown, false, 0, first
end

-- Opens the form of a method of an interface of a computer. `item` is a method row of the Interfaces tab.
function forms.open(owner, item)
  local method, fields = item.method, calls.fields(item.method)
  local blocks, page, problem, facts, said = {}, nil, nil, {}, ""
  local first, current = 1, 1
  local advance
  local function touch() for _, one in ipairs(blocks) do one.problem = nil end problem = nil end
  for i, field in ipairs(fields) do blocks[i] = block(field, touch, function() advance() end) end

  local title, info = ui.status{}, ui.label{ spans = function() return facts end }
  local purpose = ui.label{ style = "muted", text = function() return said end }
  local warning = ui.label{ spans = function() return problem and { { tostring(G.alert) .. " " .. problem, "warning" } } or {} end }
  local cancel = ui.button{ label = "&Cancel", width = 10, on_press = function() page.closed = true end }
  local run = ui.button{ label = "&Run", width = 8, primary = true, on_press = function() page:handle("save") end }
  local buttons = ui.row{ height = 1, gap = 1, ui.label{ text = "" }, cancel, run }
  local list = ui.column{ weight = 1 }
  for _, one in ipairs(blocks) do list[#list + 1] = one.column end
  list[#list + 1] = ui.spacer{ weight = 1 }

  local function submit()
    local values = {}
    for _, one in ipairs(blocks) do values[one.field.name] = raw(one) end
    local params, problems, name = calls.check(fields, values)
    touch()
    if not name then
      return call_page(page, { host = item.host, interface = item.interface.name, method = method.name, params = params,
        timeout = calls.wait(method) })
    end
    for i, one in ipairs(blocks) do
      one.problem = problems[one.field.name]
      if one.field.name == name then current, page.focus = i, one.input end
    end
    problem = "Check the fields marked"
  end

  -- Tab reaches every field and then the buttons.
  local function move(step, wrap)
    local order = {}
    for _, one in ipairs(blocks) do order[#order + 1] = one.input end
    order[#order + 1], order[#order + 2] = cancel, run
    for i, node in ipairs(order) do
      if node == page.focus then
        local at = wrap and (i + step - 1) % #order + 1 or i + step
        if order[at] then page.focus = order[at] end
        return true
      end
    end
    return false
  end
  function advance() move(1, true) end

  local function index_of(node)
    for i, one in ipairs(blocks) do if one.input == node then return i end end
  end

  page = ui.app{
    host = owner.host, focus = blocks[1] and blocks[1].input or run, close_hint = false, bracketed_paste = true,
    body = ui.column{ title, info, purpose, list, warning, buttons },
    keys = save_keys,
    shortcuts = ui.edit_shortcuts{ title = "Call " .. item.interface.name .. "." .. method.name,
      { "Ctrl+S", "Run the call", alias = "F5", short = "Run" },
      { "Tab / Shift+Tab", "Next or previous field", short = "Next field" },
      { "Up / Down", "Move between the fields", short = "Between fields" },
      { "Esc", "Leave the form" } },
    actions = {
      { label = "Run the call", key = "Ctrl+S", section = "Call", action = "save", short = "Run" },
      { label = "Next field", key = "Tab", section = "Call", action = "tab", short = "Next" },
      { label = "Previous field", key = "Shift+Tab", section = "Call", action = "backtab", short = "Previous" },
      { label = "Leave the form", key = "Esc", section = "Call", action = "quit", short = "Leave" },
    },
    hints = {
      { "Ctrl+S", "Run", "success", action = "save", priority = 0 },
      { "Tab", "Next field", short = "Next", action = "tab", priority = 1 },
      { "Esc", "Cancel", "muted", action = "quit" },
    },
    counter = function() return #blocks > 0 and ("%d/%d"):format(current, #blocks) or "" end,
    on_key = function(self, key, y, x)
      if key == "save" then submit() return true end
      if key == "tab" or key == "backtab" then return move(key == "tab" and 1 or -1, true) end
      local at = index_of(self.focus)
      if at and (key == "up" or key == "down") then
        local one = blocks[at]
        local chooser = one.field.input == "choice" and one.input
        -- A list keeps the arrows until it is at its end.
        if chooser and not ((key == "up" and chooser.index == 1) or (key == "down" and chooser.index == #one.items)) then return false end
        return move(key == "down" and 1 or -1)
      end
      if not at and key == "up" and #blocks > 0 then
        self.focus = blocks[#blocks].input
        return true
      end
      if key == "click" then
        for _, box in ipairs(self.boxes) do
          for i, one in ipairs(blocks) do
            if box.node == one.head and y == box.y and x >= box.x and x < box.x + box.w then
              self.focus, current = one.input, i
              return true
            end
          end
        end
      end
      return false
    end,
    on_layout = function(self, w, h)
      local at = index_of(self.focus)
      if at then current = at end
      title.left = { { tostring(G.interface) .. " " .. item.host .. " " .. item.interface.name .. "." .. method.name, "title" } }
      facts = { { "Time limit " .. calls.limit(method), "muted" } }
      if item.online == false then facts[#facts + 1] = { " " .. (G.sep + "Offline, so the call fails at once"), "warning" } end
      said = method.description
      title.hidden, info.hidden = h < 6, h < 7
      purpose.hidden = h < 9 or said == ""
      warning.hidden = problem == nil or h < 5
      buttons.hidden = h < 4
      local rows = h - (title.hidden and 0 or 1) - (info.hidden and 0 or 1) - (purpose.hidden and 0 or 1)
        - (warning.hidden and 0 or 1) - (buttons.hidden and 0 or 1)
      for _, one in ipairs(blocks) do one.lines = notes(one, w) end
      local shown, with_notes, gap
      shown, with_notes, gap, first = plan(blocks, rows, current, first)
      for i, one in ipairs(blocks) do
        local lines = (with_notes or i == current) and one.lines or {}
        if gap == 1 then lines[#lines + 1] = {} end
        one.lines = lines
        one.column.hidden, one.notes.hidden = not shown[i], #lines == 0
        one.notes.height = #lines
        one.column.height = 1 + one.rows + #lines
      end
    end,
  }
  owner:push(page)
  return page
end

return forms
