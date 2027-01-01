local ui = ...
local G = ui.glyphs

-- A chronological tail. Only newly arrived rows animate, never a resize
-- or a switch to another data source. The heading stays pinned. heading(self, w)
-- returns the options of ui.heading or a node, and render(event, w) the spans
-- or the node of one row.
local activity = { focusable = false }
function ui.activity_feed(opts)
  return ui.component(opts, activity)
end

function activity:update(scope, events)
  local last = self.events and self.events[#self.events]
  if self.scope ~= scope or not ui.motion_enabled() then
    self.burst = nil
  elseif #events > 0 and (not last or events[#events].id > last.id) then
    -- Stage a batch one row at a time. The initial snapshot, a resize and
    -- switching projects must never replay historical events.
    local rows = {}
    for _, e in ipairs(self.events) do rows[#rows + 1] = e end
    self.burst = { rows = rows, first = #rows + 1, start = os.clock() }
    for _, e in ipairs(events) do
      if not last or e.id > last.id then rows[#rows + 1] = e end
    end
  end
  self.scope, self.events = scope, events
  return self.height
end

local function event_row(self, event, w)
  return ui.content(event and self.render(event, w) or {}, { height = 1 })
end

function activity:build(w, h)
  local lines = ui.column{}
  local heading = self:heading(w)
  if type(heading) == "table" and not heading.draw and not heading.axis then heading = ui.heading(heading) end
  lines[1] = ui.content(heading or {}, { height = 1 })
  if math.min(self.heading_height or 1, h - 1) > 1 then lines[2] = ui.spacer{ height = 1 } end
  self.first_event = #lines + 1
  for i = self.first_event, h do lines[i] = event_row(self, self.events[#self.events - h + i], w) end
  return lines
end

function activity:overlay(lines, now, box)
  local burst = self.burst
  if not burst then return false end
  local step = ui.motion.base
  local elapsed = now - burst.start
  if not ui.motion_enabled() or elapsed >= (#burst.rows - burst.first) * step + ui.motion.glow then
    self.burst = nil
    return false
  end
  local bottom = math.min(#burst.rows, burst.first + math.floor(elapsed / step))
  for y = self.first_event, #lines do
    local i = bottom - #lines + y
    lines[y] = ui.compose(event_row(self, burst.rows[i], box.w), box.w, 1)[1]
    if i >= burst.first then ui.glow(lines, y, elapsed - (i - burst.first) * step) end
  end
  return now + 0.05
end

-- The keys that move the reason of a failure.
local scrolls = { up = true, down = true, page_up = true, page_down = true, first = true, last = true,
  wheel_up = true, wheel_down = true }

-- A dialog owns the job until it has finished cleanup. Unlike a replaceable
-- preview, a write cannot just be killed when the user presses Escape.
function ui.operation(opts)
  opts = opts or {}
  local meter = ui.progress{ value = 0, animate = true }
  local work = ui.column{ hidden = true }
  local gap = ui.label{ text = "" }
  local interval = 0.08
  local copy_hint = "Ctrl+C Copy"
  local hint = ui.label{ text = copy_hint, style = "muted", height = 1, hidden = true }
  -- The hint ends the row of the summary, or has the next one to itself.
  local function hint_fits(w) return w >= ui.width(work.summary) + 2 + ui.width(copy_hint) end
  local spinner = ui.spinner("braille", interval)
  local feed = ui.activity_feed{
    heading = function(_, w)
      local text = work.summary or (work.cancelled and "Stopping safely…" or work.message or "Preparing…")
      local count = work.total and not work.summary and ("  %d of %d"):format(work.done, work.total) or ""
      local mark = work.summary and "" or spinner:frame() .. " "
      local style = "accent"
      if work.errors and hint_fits(w) then count, style = "  " .. copy_hint, "muted" end
      return ui.row{ height = 1, ui.label{ text = { mark, "accent" }, width = ui.width(mark) },
        ui.label{ text = { text, "title" } }, ui.label{ text = { count, style }, width = math.min(w, #count) } }
    end,
    render = function(e, w)
      return { { e.failed and G.cross + "" or G.check + "", e.failed and "danger" or "success" },
        { ui.fit_tail(e.text, w - 2), "text" } }
    end,
  }
  work[1], work[2], work[3] = gap, feed, meter
  function work:step(message, done, total)
    self.message, self.done, self.total = message, done, total
    meter.value = total > 0 and done / total or 0
  end
  function work:log(text, failed)
    if self.results then
      self.results[self.done] = { failed = failed, at = os.clock() }
      return
    end
    local events = {}
    for i = math.max(1, #feed.events - 2), #feed.events do events[#events + 1] = feed.events[i] end
    events[#events + 1] = { id = self.done, text = text, failed = failed }
    feed:update(self, events)
  end
  -- The rows that show everything at a width of w, by default the last one.
  -- With less room the reason of a failure scrolls.
  function work:rows(w)
    if self.hidden then return 0 end
    if not self.errors then return 3 + #feed.events end
    w = math.max(1, w or self.errors.last_width or self.page.width or 1)
    if self.measured ~= w then
      self.measured, self.reason_rows = w, 0
      for _, line in ipairs(self.errors.text) do
        self.reason_rows = self.reason_rows + #ui.wrap_words(line, w)
      end
    end
    return 3 + self.reason_rows
  end
  function work:arrange(w, h)
    local rows = self:rows(w)
    gap.hidden = h < rows
    feed.height = self.errors and 1 or math.min(#feed.events + 1, math.max(1, h - (gap.hidden and 1 or 2)))
    -- The reason of a failure needs the row more than a finished bar.
    hint.hidden = not self.errors or hint_fits(w) or h < 5
    meter.hidden = h < 2 or self.errors ~= nil and (not hint.hidden or h < rows - 1)
  end
  function work:cancel()
    if not self.thread then return end
    self.cancelled = true
    self.cancel_button.label = G.square + "Stopping"
    self.cancel_button.disabled = true
  end
  function work:start(owner, page, cancel, verb, input, run)
    if not self.hidden then return end
    self.hidden, self.cancel_button, self.page = false, cancel, page
    self.cancelled, self.async, self.message, self.total, meter.value = nil, nil, nil, nil, 0
    self.results = opts.track_items and {} or nil
    self.done = 0
    page:notify(nil)
    self.owner, self.verb, self.input = owner, verb, input
    self.original = { press = cancel.on_press, label = cancel.label, width = cancel.width, focus = page.focus }
    cancel.label, cancel.width = G.square + "&Cancel", 12
    cancel.on_press = function() self:cancel() end
    verb.disabled = true
    if input then input.disabled = true end
    page.focus, page.operation = cancel, self
    feed:update(self, {})
    self.thread = coroutine.create(function() return run(self) end)
    self:poll(os.clock())
  end
  -- Compatible with the exec argument of dot.backend. Yield only between
  -- subprocesses, so transaction logic and rollback stay in one place.
  function work.exec(argv, options)
    local exec = (work.page.host or rex).exec
    if type(exec) ~= "table" or not exec.start then return exec(argv, options) end
    local job, err = exec.start(argv, options)
    if not job then return nil, err end
    work.job, work.async = job, true
    coroutine.yield()
    return job:wait()
  end
  -- The work is over: free its page and read again what it may have changed,
  -- also after a failure or a cancellation, which can leave part of it done.
  -- Returns the summary and its errors, or nil and the reason why nothing was done.
  local function settle(ok, summary, errors)
    work.page.operation, work.thread, work.job = nil, nil, nil
    if not ok then summary, errors = "Operation failed", { tostring(summary) } end
    -- Something to read before the viewer goes.
    work.failed = errors ~= nil and #errors > 0
    for _, prefix in ipairs(ui.resolve_invalidates(opts.invalidates, summary, errors)) do
      ui.queries(work.owner.host):invalidate(prefix)
    end
    return summary, errors
  end
  -- What happened, line by line and as it is: only the screen escapes a name.
  local function report(summary, errors)
    local lines = { summary or "Nothing was done" }
    for _, line in ipairs(type(errors) == "table" and errors or { errors }) do lines[#lines + 1] = tostring(line) end
    return lines
  end
  -- The viewer goes away, and nothing draws or polls any more. The step that
  -- runs is waited for, however long it takes: no limit here is right for every
  -- file. After it only cleaning up and putting back still run, as after Cancel.
  function work:finish()
    if not self.thread then return end
    self:cancel()
    self.finishing = true
    local ok, summary, errors
    repeat ok, summary, errors = coroutine.resume(self.thread) until coroutine.status(self.thread) == "dead"
    summary, errors = settle(ok, summary, errors)
    if not self.failed then return end
    -- Nobody sees the dialog any more, and it may say where a file was left.
    ui.sys.report(report(summary, errors))
  end
  -- covered: another page is on top, so finish but leave closing for later.
  function work:poll(now, covered)
    if self.until_time then
      if covered then return false end
      if now >= self.until_time then self.owner:pop() end
      return true
    end
    if self.job and self.job:running() then
      if not ui.motion_enabled() or now < (self.redraw_at or 0) then return false end
      self.redraw_at = now + interval
      return true
    end
    self.job = nil
    local ok, summary, errors = coroutine.resume(self.thread)
    if coroutine.status(self.thread) ~= "dead" then return true end
    local page, cancel, old = self.page, self.cancel_button, self.original
    summary, errors = settle(ok, summary, errors)
    -- A question has nothing to correct, so its dialog shows the reason.
    if not summary and opts.once then summary, errors = "Nothing was done", { errors or "Check the value" } end
    cancel.disabled, cancel.on_press, cancel.label, cancel.width = false, old.press, old.label, old.width
    if not summary then
      self.hidden, self.verb.disabled, page.focus = true, false, old.focus
      if self.input then self.input.disabled = false end
      if opts.on_invalid then opts.on_invalid(errors or "Check the value")
      else page:notify(errors or "Check the value", "warning") end
      return true
    end
    self.summary, meter.animate = summary, false
    cancel.label, cancel.width, page.focus = "&Close", 9, cancel
    if errors and #errors > 0 then
      self.reason, self.measured = table.concat(report(summary, errors), "\n"), nil
      local shown = {}
      for _, text in ipairs(errors) do
        for line in (tostring(text) .. "\n"):gmatch("(.-)\r?\n") do shown[#shown + 1] = ui.display(line) end
      end
      self.errors = ui.text_view{ text = shown, word_wrap = true, scrollbar = true }
      self[4], self[5] = hint, self.errors
      -- Close has the focus and no text to select, so the page binds the key.
      local keys = { ["\3"] = "copy", ["[99;5u"] = "copy", ["[99;9u"] = "copy" }
      for key, action in pairs(page.keys or {}) do keys[key] = action end
      page.keys = keys
      feed.burst = nil
      self.errors.focusable = false
    else
      self.owner:notify(summary, self.cancelled and "info" or "success")
      if self.async or covered then
        self.until_time, page.operation = now + ui.motion.slow + 0.15, self
      else self.owner:pop() end
    end
    return true
  end
  function work:handle(key)
    if self.hidden then return end
    if key == "quit" or key == "close" then
      if self.summary then self.owner:pop() else self:cancel() end
      return true
    end
    if self.errors then
      if key == "copy" then
        self.page:copy_value(self.reason)
        return true
      end
      if scrolls[key] then return self.errors:handle(key) end
    end
    if key ~= "click" and key ~= "accelerator" and key ~= "open" and key ~= "idle" then return true end
  end
  return work
end

-- A name with a note at the right end of w cells. The note gives way first.
-- Returns both and the width of the column for the note, to align it right.
function ui.name_and_note(name, note, w)
  local kept = math.min(ui.width(name), math.max(8, math.floor(w / 2)))
  local room = w - kept - 2
  if not note or room < 4 then return ui.fit_tail(name, w), "", 0 end
  note = ui.fit_head(note, room)
  name = ui.fit_tail(name, w - ui.width(note) - 2)
  return name, note, w - ui.width(name)
end

-- The look at the present state that a question makes before its action can be
-- used. done(result) or done(nil, reason) follows, also after an error.
function ui.check_first(page, check, done)
  page:effect("check", function(exec)
    local result, reason = check(exec)
    if not result then return done(nil, ui.readable_error(reason or "Could not check this")) end
    done(result)
  end, { on_error = function(err) done(nil, ui.readable_error(tostring(err))) end })
end

-- The same items stay in view from selection through completion. The source
-- list follows the running item while the field's matches give way to progress.
-- opts.check(exec) looks at the items first. The action stays disabled until it
-- returns true, or shows the reason it returns after nil.
function ui.item_prompt(owner, opts)
  local work = ui.operation{ track_items = true, invalidates = opts.invalidates }
  local count = #opts.items
  local page, form, primary
  local cancel = ui.button{ label = "&Cancel", width = 10, style = "muted", on_press = function() owner:pop() end }
  local function submit()
    if primary.disabled then return end
    form:clear_matches()
    work:start(owner, page, cancel, primary, not opts.read_only and form.input or nil, function(progress)
      return opts.run(progress, form.input.value)
    end)
  end
  local verb = ui.caption(opts.verb)
  primary = ui.button{ label = opts.verb, width = ui.width(verb) + 4, disabled = count == 0 or opts.check ~= nil,
    primary = function() return page.focus == form.input or page.focus == primary end, on_press = submit }
  form = ui.form_field{ label = opts.label, detail = opts.detail, value = opts.value,
    placeholder = opts.placeholder, complete = opts.complete, on_submit = submit }
  form.input.disabled = opts.read_only
  if opts.value and not opts.read_only then form.input:handle("select_all") end

  local detail = count .. (count == 1 and " item" or " items")
  local function caption() return opts.check and "Checking…" or detail end
  local heading = ui.status{ left = { { opts.title, "title" } }, right = { { caption(), "muted" } } }
  local from = ui.status{ left = { { opts.source_label, "muted" } }, right = opts.source_detail }
  local source = ui.label{ text = opts.source, tail = true, style = "title" }
  local items = ui.list{
    items = opts.items, focusable = opts.inspect ~= nil, on_open = opts.inspect, wheel_select = true,
    draw_item = function(item, w, selected, focus)
      local result = work.results and work.results[item.id]
      local active = not work.hidden and not work.summary and work.total and item.id == work.done + 1
      local mark, style = item.icon or "", item.icon_style or "muted"
      if result then
        mark, style = tostring(result.failed and G.cross or G.check), result.failed and "danger" or "success"
      elseif active then mark, style = tostring(G.chevron_right), "accent" end
      local prefix = mark ~= "" and mark .. " " or ""
      local note, note_style
      if item.note then note, note_style = item.note() end
      local name, room
      name, note, room = ui.name_and_note(item.label, note, w - ui.width(prefix))
      local color = active and "title" or (not result and item.style) or "text"
      return ui.label{ spans = { { prefix, style }, { name, color },
          { note, note_style or "muted", width = room, align = "right" } },
        background = selected and focus and "selection" or nil,
        glow = result and ui.motion_enabled() and os.clock() - result.at or nil }
    end,
  }
  local space = ui.label{ text = "" }
  local overflow = ui.label{ style = "muted", text = function()
    local above = items.top - 1
    local below = count - above - items.visible
    if above == 0 then return "… " .. below .. " more" end
    if below == 0 then return G.arrow_up + (above .. " above") end
    return G.arrow_up + (above .. "   … " .. below .. " more")
  end }
  local left = ui.column{ from, source, space, items, overflow }
  function left:arrange(_, h)
    space.hidden = h < 4 or (h == 4 and count > 1)
    overflow.hidden = h < 4 or count <= h - (space.hidden and 2 or 3)
    if not work.hidden then items:select(math.min(count, work.done + 1)) end
    items.disabled = not work.hidden
  end
  local right = ui.column{ form, work }
  function right:arrange(w, h)
    form.height = form:height_for(page)
    work.height = math.min(work:rows(w), math.max(1, h - (work.errors and form.height or 2)))
    form.hidden = not work.hidden and h < (work.errors and 5 or 4)
    if form.hidden then work.height = h end
  end
  local split = ui.split{ master = left, detail = right, breakpoint = "xs", ratio = 0.39,
    gutter = 2, min_master = 18, min_detail = 26, min_height = 5,
    detail_height = function(self, h)
      -- Extra height belongs below the field, not between it and the list.
      return math.max(form:height_for(page) + work:rows(self.room), h - 1 - (3 + count))
    end }
  -- The rows for the progress or its result in a dialog of w by h cells.
  local function work_rows(w, h)
    local mode, master = ui.split_mode(split, w, h)
    return work:rows(mode == "side" and w - master - 1 - split.gutter or w)
  end
  local below = ui.label{ text = "" }
  local buttons = ui.dialog_buttons(cancel, primary)
  local body = ui.column{ heading, split, below, buttons }
  page = ui.app{
    host = owner.host, body = body, card_title = opts.title, card_detail = caption(),
    focus = opts.read_only and cancel or form.input,
    close_hint = false, bracketed_paste = true,
    on_layout = function(_, w, h)
      heading.hidden, buttons.hidden = page.bordered or h < 4, h < 2
      -- A stacked split needs three source rows, a divider, then the field
      -- or progress. Leave space for the failure reason before adding gaps.
      split.min_height = work.errors and 7 or 6
      local side = ui.split_mode(split, w, h) == "side"
      split.room = w
      local needed = form:height_for(page) + work_rows(w, h) + (side and 0 or 4)
      below.hidden = h < math.max(8, needed + 2)
      local room = h - (heading.hidden and 1 or 2) - (below.hidden and 0 or 1)
      -- An exceptionally short pane must still expose the input and controls.
      body[2] = ui.split_mode(split, w, room) == "hidden" and right or split
      if body[2] == right then right.hidden, right.width, right.height = false, nil, nil end
    end,
    on_key = function(self, key, y, x)
      if not work.hidden then return work:handle(key) end
      if form:handle(self, key, y, x) then return true end
      if opts.read_only then
        if key == "left" or key == "right" then
          self.focus = self.focus == cancel and primary or cancel
          return true
        end
        if key == "first" or key == "last" or key == "up" or key == "down" then
          self.focus = items
          return items:handle(key)
        end
      end
      -- Scroll the source list independently without taking focus from the field.
      if key == "page_up" or key == "page_down" or key == "wheel_up" or key == "wheel_down" then
        for _, box in ipairs(self.boxes) do
          if box.node == items and (key == "page_up" or key == "page_down"
            or (y and x and y >= box.y and y < box.y + box.h and x >= box.x and x < box.x + box.w)) then
            items.top = ui.navigate(items.top, count, key, box.h)
            return items:handle(key)
          end
        end
      end
    end,
  }
  local card = owner:card(page, function(_, w, h)
    local width = opts.max_width and w or math.min(w, math.max(64, opts.min_width or 0))
    local border = h >= 10 and width >= math.max(24, cancel.width + primary.width + 5)
    page.bordered = border
    local inner = width - (border and 4 or 0)
    -- Give long source paths up to half the available space on wide panes.
    local available = inner - split.gutter - 1
    local preferred = math.min(ui.width(opts.source) + 1, math.floor(available / 2), available - split.min_detail)
    split.min_master = width <= (opts.compact_max or 50) and width or math.max(18, preferred)
    local wide = ui.split_mode(split, inner, h) == "side"
    local source_rows = 3 + count
    local fields, matches = form:height_for(page)
    local base = wide and math.max(6, source_rows) or source_rows + 1 + fields - matches
    local result = work_rows(inner, h)
    local rows = wide and math.max(base, fields + result) or base + matches + result
    return width, math.min(h - (border and 2 or 0), rows + (border and 2 or 3)), border, rows - base
  end, opts)
  if opts.check then
    ui.check_first(page, opts.check, function(ok, reason)
      opts.check, primary.disabled = nil, count == 0 or not ok
      page.card_detail, heading.right = detail, { { detail, "muted" } }
      if not ok then page:notify(reason, "warning") end
    end)
  end
  return card
end

-- File transfers have one layout for editable paths, locked pane targets and
-- inline progress. Callers own path resolution, validation and the operation.
function ui.transfer_dialog(owner, opts)
  local items = {}
  for i, entry in ipairs(opts.items) do
    local style = ui.file_style{ name = entry.name, file = not entry.directory }
    items[i] = { id = i, label = entry.name .. (entry.directory and "/" or ""), data = entry,
      icon = opts.icons ~= false and style.icon or nil, icon_style = style.color,
      style = #opts.items > 1 and "warning" or entry.directory and "accent" or "text", note = entry.note }
  end
  return ui.item_prompt(owner, {
    title = opts.title, verb = opts.verb, items = items, source = opts.source,
    source_label = (opts.icons ~= false and ui.icon("folder_open") or "") .. "From",
    source_detail = opts.source_detail, label = "Destination", detail = opts.detail,
    value = opts.value, read_only = opts.read_only, placeholder = "Path or ssh://host/path",
    inspect = opts.inspect and function(list, item) opts.inspect(list, item.data, item.id) end,
    complete = opts.complete, run = opts.run, check = opts.check, invalidates = opts.invalidates,
    min_width = opts.min_width or 50, min_height = opts.min_height or 30,
    max_width = opts.max_width or 100, max_height = opts.max_height or 70,
  })
end
