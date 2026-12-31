-- How long a task may stay in progress, in review or blocked by an agent. The
-- viewer shares the wording, and one card edits a project's or a lane's limits.
return function(ui)
  local limits = { default = 60, maximum = 525600, fields = {
    { key = "progress_minutes", label = "In progress" },
    { key = "review_minutes", label = "In review" },
    { key = "blocked_minutes", label = "Manually blocked", short = "Blocked" },
  } }

  -- 45m, 1h 05m, 25h 30m or 2d 4h, in the form ui.elapsed uses and parse reads.
  function limits.label(minutes)
    local hours, rest = math.floor(minutes / 60), minutes % 60
    if hours == 0 then return ("%dm"):format(minutes) end
    if rest > 0 then return ("%dh %02dm"):format(hours, rest) end
    if hours < 24 then return ("%dh"):format(hours) end
    local days = math.floor(hours / 24)
    return hours % 24 == 0 and ("%dd"):format(days) or ("%dd %dh"):format(days, hours % 24)
  end

  -- Minutes from 90, 90m, 1h 30m, 1.5h or 2d. Empty text gives 0, which clears a limit.
  local units = { m = 1, min = 1, mins = 1, minute = 1, minutes = 1, h = 60, hr = 60, hrs = 60, hour = 60, hours = 60,
    d = 1440, day = 1440, days = 1440 }
  function limits.parse(text)
    local rest = text:lower():gsub("%s+", "")
    if rest == "" then return 0 end
    local total, last = 0, nil
    while rest ~= "" do
      local number, unit, tail = rest:match("^(%d*%.?%d+)(%a*)(.*)$")
      -- A bare number counts minutes, alone or after the hours.
      local size = number and (unit == "" and (last == nil or last == 60) and 1 or units[unit])
      if not size or (last and size >= last) or (unit == "" and tail ~= "") then
        return nil, "Enter a time such as 45m or 1h 30m"
      end
      total, last, rest = total + tonumber(number) * size, size, tail
    end
    if total ~= math.floor(total) then return nil, "Use whole minutes" end
    if total < 1 then return nil, "Use at least 1m, or leave it empty" end
    if total > limits.maximum then return nil, "Use at most " .. limits.label(limits.maximum) end
    return total
  end

  --   opts: item (id, kind, title), focus (a field key), saved(),
  --   read(page, id, done) -> done(record | nil, message),
  --   save(exec, request) -> record | nil, message (the run of a mutation).
  function limits.edit(owner, opts)
    local target, lane = opts.item, opts.item.kind == "lane"
    local dialog, record, inherited, saving, problem
    local forms, shown = {}, 1
    local feedback_lines, note_lines = {}, {}

    local function submit()
      if saving.pending or not record then return end
      local request, changed = { id = target.id, version = record.version }, false
      for i, form in ipairs(forms) do
        local minutes, message = limits.parse(form.input.value)
        if not minutes then
          shown, problem, dialog.focus = i, form.field.label .. " · " .. message, form.input
          return
        end
        if minutes ~= (record[form.field.key] or 0) then request[form.field.key], changed = minutes, true end
      end
      if not changed then return owner:pop() end
      problem = nil
      return saving:run(request)
    end

    for i, field in ipairs(limits.fields) do
      local spec = { label = field.label, on_submit = submit, on_change = function() problem = nil end }
      local form = ui.form_field(spec)
      form.field, form.spec, form.base = field, spec, ""
      forms[i] = form
      if field.key == opts.focus then shown = i end
    end

    local function apply(fresh, project)
      record = fresh
      inherited = project and project.time_limits
      for _, form in ipairs(forms) do
        local key = form.field.key
        local text = record[key] and limits.label(record[key]) or ""
        -- Reloading after a conflict keeps what the user typed.
        if form.input.value == form.base then form.input:set(text) end
        form.base = text
        form.default = inherited and inherited[key] or limits.default
        form.input.placeholder = limits.label(form.default) .. (lane and " from the project" or " by default")
      end
      if dialog.focus == forms[shown].input then forms[shown].input:handle("select_all") end
    end

    local function load()
      if saving.pending then return end
      record, problem = nil, nil
      local function failed(message)
        problem = (message or "Cannot read the time limits") .. " · ⌃R Retry"
        return true
      end
      return opts.read(dialog, target.id, function(fresh, message)
        if not fresh then return failed(message) end
        if not fresh.version or type(fresh.time_limits) ~= "table" then
          return failed("Update Rex on the board host to set time limits")
        end
        if not lane then apply(fresh) return true end
        return opts.read(dialog, fresh.project or fresh.parent, function(project, reason)
          if not project then return failed(reason) end
          apply(fresh, project)
          return true
        end)
      end)
    end

    local reset = ui.button{ label = "&Reset", width = 9, on_press = function()
      for _, form in ipairs(forms) do form.input:replace_value("") end
      problem, dialog.focus = nil, forms[shown].input
    end }
    local cancel = ui.button{ label = "&Cancel", width = 10, on_press = function() owner:pop() end }
    local save = ui.button{ label = "&Save", width = 8, on_press = submit }
    local name = "Time limits · " .. (lane and "Lane" or "Project") .. " #" .. target.id .. " " .. target.title
    local title = ui.label{ text = name, style = "title", bold = true }
    local note = ui.rows(function() return note_lines end)
    local feedback = ui.rows(function() return feedback_lines end)
    local above, below = ui.label{ text = "" }, ui.label{ text = "" }
    local buttons = ui.row{ height = 1, gap = 1, reset, ui.label{ text = "" }, cancel, save }

    -- Tab reaches every field, also while a short pane shows one at a time.
    local function move(step, wrap)
      local order = {}
      for i, form in ipairs(forms) do order[i] = form.input end
      if wrap then
        if not reset.hidden then order[#order + 1] = reset end
        order[#order + 1], order[#order + 2] = cancel, save
      end
      for i, node in ipairs(order) do
        if node == dialog.focus then
          local at = i + step
          if wrap then at = (at - 1) % #order + 1 end
          if order[at] then
            dialog.focus = order[at]
            if forms[at] then shown = at order[at]:handle("select_all") end
          end
          return true
        end
      end
      return false
    end

    dialog = ui.app{
      host = owner.host, focus = forms[shown].input, close_hint = false, bracketed_paste = true,
      card_title = name,
      keys = { F2 = "save", ["\19"] = "save", ["[115;5u"] = "save" },
      body = ui.column{ title, forms[1], forms[2], forms[3], above, note, feedback, below, buttons },
      on_refresh = load,
      on_key = function(page, key, y, x)
        -- A write cannot be taken back, so wait for its reply.
        if saving.pending then return key ~= "idle" end
        if key == "click" then
          -- A label belongs to its field.
          for _, box in ipairs(page.boxes) do
            for _, form in ipairs(forms) do
              if box.node == form[1] and y == box.y and x >= box.x and x < box.x + box.w then
                page.focus = form.input
                return true
              end
            end
          end
        end
        if key == "save" then submit() return true end
        if key == "tab" or key == "backtab" then return move(key == "tab" and 1 or -1, true) end
        if key == "up" or key == "down" then return move(key == "down" and 1 or -1) end
        return false
      end,
      on_layout = function(page, w, h)
        for i, form in ipairs(forms) do
          if form.input == page.focus then shown = i end
          local minutes = limits.parse(form.input.value)
          local text = not record and (page.loading and "Loading…" or "")
            or not minutes and "Check the time"
            or minutes == 0 and (lane and "Inherited " or "Default ") .. limits.label(form.default)
            or limits.label(minutes)
          form.spec.detail = { { text, record and not minutes and "warning" or minutes == 0 and "muted" or "info" } }
        end
        title.hidden, buttons.hidden = page.bordered or h < 5, h < 3
        reset.hidden = w < reset.width + cancel.width + save.width + 3
        local room = h - (title.hidden and 0 or 1) - (buttons.hidden and 0 or 1)
        feedback.height = math.max(0, math.min(#feedback_lines, room - math.min(2, room)))
        feedback.hidden = feedback.height == 0
        room = room - feedback.height
        local all = room >= 2 * #forms
        for i, form in ipairs(forms) do
          form.hidden, form.height = not all and i ~= shown, math.min(2, math.max(1, room))
        end
        room = room - (all and 2 * #forms or 2)
        below.hidden = room < 1
        if not below.hidden then room = room - 1 end
        note.height = #note_lines
        note.hidden = #note_lines == 0 or room < #note_lines
        above.hidden = note.hidden or room < #note_lines + 1
      end,
    }
    saving = dialog:mutation{
      scope = "tasks", run = opts.save,
      on_success = function()
        owner:pop()
        opts.saved()
      end,
      on_error = function(message) problem = message .. " · ⌃R Reload" end,
    }
    owner:card(dialog, function(page, cw, h)
      cw = math.min(cw, 64)
      local border = h >= 7 and cw >= 34
      page.bordered = border
      local width = math.max(1, cw - (border and 4 or 0))
      feedback_lines, note_lines = {}, {}
      for i, line in ipairs(problem and ui.wrap_words(ui.text(problem), math.max(1, width - 2)) or {}) do
        feedback_lines[i] = { { (i == 1 and "⚠ " or "  ") .. line, "warning" } }
      end
      local room, fixed = h - (border and 2 or 0), #feedback_lines + (border and 1 or 2)
      local rows = 2 * #forms + fixed
      -- One field at a time needs no more than its label, value and a blank row.
      if room < rows then return cw, math.min(room, 3 + fixed), border, #feedback_lines end
      -- The longest help that fits with a blank row on either side.
      local empty = lane and "Leave a field empty to use the project's limit." or "Leave a field empty to use the default."
      for _, help in ipairs({ "The board alerts the owner at the limit, then the lead 10m later. "
          .. "After another 10m without a change, the task reopens. " .. empty, empty }) do
        local lines = ui.wrap_words(help, width)
        if rows + #lines + 2 <= room then
          for i, line in ipairs(lines) do note_lines[i] = { { line, "muted" } } end
          break
        end
      end
      return cw, math.min(room, rows + (#note_lines > 0 and #note_lines + 2 or 1)), border, #feedback_lines
    end)
    load()
    return dialog
  end

  return limits
end
