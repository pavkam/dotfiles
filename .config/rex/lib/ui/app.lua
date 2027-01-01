local ui = ...
local G = ui.glyphs

local defaults = {
  ["\9"] = "tab",
  ["[9u"] = "tab",
  ["[Z"] = "backtab",
  ["[9;2u"] = "backtab",
  ["\21"] = "clear",
  ["[117;5u"] = "clear",
  ["\18"] = "refresh",
  ["[114;5u"] = "refresh",
  ["\8"] = "backspace",
  ["\127"] = "backspace",
  ["[127u"] = "backspace",
  ["[3~"] = "delete",
  ["\r"] = "open",
  ["\n"] = "open",
  ["[13u"] = "open",
  ["[13;5u"] = "root",
  ["[A"] = "up",
  ["OA"] = "up",
  ["[B"] = "down",
  ["OB"] = "down",
  ["[C"] = "right",
  ["OC"] = "right",
  ["[D"] = "left",
  ["OD"] = "left",
  ["[5~"] = "page_up",
  ["[6~"] = "page_down",
  ["[1;9A"] = "page_up",
  ["[1;9B"] = "page_down",
  ["[H"] = "first",
  ["OH"] = "first",
  ["[1~"] = "first",
  ["[1;9D"] = "first",
  ["[F"] = "last",
  ["OF"] = "last",
  ["[4~"] = "last",
  ["[1;9C"] = "last",
  F1 = "palette",
  F10 = "palette",
  ["\16"] = "palette",
  ["[112;5u"] = "palette",
}

-- Decode terminal variants once. Plugin keymaps can bind F2, F4, etc. by name.
local function_keys = {}
for n, code in ipairs({ 11, 12, 13, 14, 15, 17, 18, 19, 20, 21, 23, 24 }) do
  local key = "F" .. n
  function_keys["[" .. code .. "~"] = key
  function_keys["[" .. (57363 + n) .. "u"] = key
  if n <= 4 then
    local letter = string.char(79 + n)
    function_keys["O" .. letter], function_keys["[" .. letter] = key, key
  end
end

-- Kitty's disambiguated keys and the legacy control bytes used by other terminals.
local editing = {
  ["\1"] = "select_all", ["[97;5u"] = "select_all", ["[97;9u"] = "select_all",
  ["\26"] = "undo", ["[122;5u"] = "undo", ["[122;9u"] = "undo",
  ["[1;2D"] = "select_left", ["[1;2C"] = "select_right",
  ["[1;2A"] = "select_up", ["[1;2B"] = "select_down",
  ["[1;2H"] = "select_first", ["[1;2F"] = "select_last",
  ["[1;2~"] = "select_first", ["[4;2~"] = "select_last",
  ["[5;2~"] = "select_page_up", ["[6;2~"] = "select_page_down",
  ["[1;3D"] = "word_left", ["[1;3C"] = "word_right",
  ["[1;5D"] = "word_left", ["[1;5C"] = "word_right",
  ["[1;4D"] = "select_word_left", ["[1;4C"] = "select_word_right",
  ["[1;6D"] = "select_word_left", ["[1;6C"] = "select_word_right",
  ["[1;10D"] = "select_first", ["[1;10C"] = "select_last",
  ["[1;6A"] = "select_document_start", ["[1;6B"] = "select_document_end",
  ["[1;10A"] = "select_document_start", ["[1;10B"] = "select_document_end",
  ["[1;5H"] = "document_start", ["[1;5F"] = "document_end",
  ["[1;6H"] = "select_document_start", ["[1;6F"] = "select_document_end",
  ["[57349u"] = "delete",
}
local selection_keys = {
  ["\3"] = "copy", ["[99;5u"] = "copy", ["[99;9u"] = "copy",
  ["\24"] = "cut", ["[120;5u"] = "cut", ["[120;9u"] = "cut",
}
local range_keys = {
  select_up = true, select_down = true, select_left = true, select_right = true,
  select_first = true, select_last = true, select_page_up = true, select_page_down = true,
}

function ui.edit_key(widget, raw)
  if not widget or widget.disabled then return end
  if widget.range_select and range_keys[editing[raw]] then return editing[raw] end
  if type(widget.selection) ~= "function" then return end
  if selection_keys[raw] and widget:selection() then return selection_keys[raw] end
  return editing[raw]
end

function ui.row(children)
  children.axis = "width"
  return children
end
function ui.column(children)
  children.axis = "height"
  return children
end

-- Resolve sizes before drawing. Mouse routing and focus use the same rectangles.
local function layout(node, boxes, x, y, w, h, app)
  if w < 1 or h < 1 then return end
  -- Containers such as ui.split choose their axis and sizes for this box.
  if node.arrange then node:arrange(w, h, app) end
  if not node.axis then
    boxes[#boxes + 1] = { node = node, x = x, y = y, w = w, h = h }
    return
  end
  local horizontal = node.axis == "width"
  local space = horizontal and w or h
  local gap, fixed, weight, children = node.gap or 0, 0, 0, {}
  local minimum = 0
  for _, child in ipairs(node) do
    if not ui.resolve(child.hidden, child) then
      children[#children + 1] = child
      local n = child[node.axis]
      assert(n or (child.weight or 1) > 0, "A layout weight must be positive")
      if n then
        fixed = fixed + n
      else
        weight = weight + (child.weight or 1)
        -- Keep room for a table heading and up to three data rows.
        local rows = child.columns and math.min(3, math.max(1, #(child.rows or child.items or {})))
        minimum = minimum + (rows and 1 + rows or 1)
      end
    end
  end
  local free = space - fixed - gap * (#children - 1)
  -- Sacrifice optional spacing before a data row or a fixed control below it.
  local compact = not horizontal and free < minimum
  if compact then
    for _, child in ipairs(children) do
      if child.compact_height then free = free + child.height - child.compact_height end
    end
  end
  free = math.max(0, free)
  for _, child in ipairs(children) do
    local size = compact and child.compact_height or child[node.axis]
    if not size then
      local share = child.weight or 1
      size = math.floor(free * share / weight)
      free, weight = free - size, weight - share
    end
    size = math.min(space, size)
    layout(child, boxes, x, y, horizontal and size or w, horizontal and h or size, app)
    if horizontal then
      x = x + size + gap
    else
      y = y + size + gap
    end
    space = space - size - gap
    if space <= 0 then break end
  end
end

ui.layout = layout

local reader = ui.effects()
local app = ui.widget({}, reader)
local function draw_body(self, frame, w, h, top, header_width)
  local boxes, canvas = {}, ui.canvas(true)
  local cursor_row, cursor_col
  if not ui.resolve(self.body.hidden, self.body) then layout(self.body, boxes, 1, top, w, h, self) end
  self.focus_order, self.boxes = {}, boxes
  -- Overlays repaint a widget's own lines between layouts, and the canvas makes
  -- just the rows they touch again.
  self.overlays, self.canvas = {}, canvas
  local found, first_load = false, self.loading or ui.first_load(self)
  for _, box in ipairs(boxes) do
    local node = box.node
    if node.focusable and not node.disabled then
      self.focus_order[#self.focus_order + 1] = node
      if node == self.focus then found = true end
    end
  end
  if not found then self.focus = self.focus_order[1] end
  for _, box in ipairs(boxes) do
    local focused = box.node == self.focus
    local node, source = box.node, self.source
    local available = box.y == 1 and header_width or nil
    local lines, row, col
    if source and source.display and node == source.view then
      local inset = node.draw_header and 1 or 0
      lines = source.results:draw(box.w, math.max(0, box.h - inset), focused)
      if inset == 1 then table.insert(lines, 1, node:draw_header(available or box.w)) end
    elseif source and node == source.provider.input then
      lines = ui.label{ text = source.provider.title, style = "title" }:draw(box.w, 1, false, available)
    else
      -- A collection with no rows shows "Loading…" while its page's first read runs.
      if node.rows then node.page_loading = first_load and true or nil end
      lines, row, col = node:draw(box.w, box.h, focused, available)
    end
    if focused and row and col then
      cursor_row, cursor_col = box.y + row - 1, box.x + col - 1
    end
    box.lines = lines
    if node.overlay then self.overlays[#self.overlays + 1] = box end
    canvas:put(box, lines)
  end
  canvas:write(frame)
  self:sync_effects(boxes)
  return cursor_row, cursor_col
end

-- A nested page owns its actions and focus until dismissed.
function app:push(page)
  page.is_page, page.parent_page = true, self
  if page.navigation_hints == nil then page.navigation_hints = self.navigation_hints end
  if page.compact_max == nil then page.compact_max = self.compact_max end
  self.pages[#self.pages + 1] = page
  return page
end

-- Asks every operation on this page and the pages above it to stop, and returns
-- those that still run.
local function stop_operations(page)
  local live = {}
  local function visit(open)
    local work = open.operation
    if work and work.thread then
      work:cancel()
      live[#live + 1] = work
    end
    for _, child in ipairs(open.pages or {}) do visit(child) end
  end
  visit(page)
  return live
end

-- A page whose operation runs stays: the operation stops as after Cancel, and
-- its dialog closes when everything is cleaned up, or shows what went wrong.
function app:pop()
  local page = self.pages[#self.pages]
  if page and #stop_operations(page) > 0 then
    page.closed = nil
    return nil
  end
  table.remove(self.pages)
  if page then page:shutdown() end
  return page
end

-- Rex exposes a high-resolution elapsed clock. Finish the current pass after
-- short reads, and keep sweeping if the refresh spans more than one pass.
local sweep_seconds = 0.65
-- Animation runs at 30 fps and only while something moves.
ui.frame_seconds = 1 / 30
ui.size_interval = 0.05
function app:pulse()
  self.pulse_start = os.clock()
  if self.repaint then self:repaint() end
end

-- The page the user sees: the last one opened, down every level.
local function top_page(page)
  while page.pages and #page.pages > 0 do page = page.pages[#page.pages] end
  return page
end

local function root_page(page)
  while page.parent_page do page = page.parent_page end
  return page
end

local function each_page(page, visit)
  visit(page)
  for _, child in ipairs(page.pages or {}) do each_page(child, visit) end
end

-- A read that only waits for news is not work. A quiet one is work once it
-- has run for a moment, or a fast poll would keep the divider moving.
local function reading(read, shown, now)
  if not read or read.waiting or read.revision_wait then return false end
  if not shown then return read.job.running ~= nil and read.job:running() end
  return not read.quiet or not read.started or now - read.started >= ui.query_defaults.grace
end

-- Everything under way on this page and on the pages and dialogs above and
-- below it: { kind, key } for each. The divider moves while there is any.
function app:work(now)
  now = now or os.clock()
  local root, items, seen = root_page(self), {}, {}
  local visible = top_page(root)
  local function add(kind, key) items[#items + 1] = { kind = kind, key = key } end
  each_page(root, function(page)
    local shown = page == visible
    -- Under a dialog a read that has ended waits to be collected: no work.
    if page.pending_read then
      if reading(page.pending_read, shown, now) then add("read", "read") end
    elseif page.loading then add("read", "loading") end
    if shown and page.refreshing then add("effect", "refresh") end
    for key, task in pairs(page.readers or {}) do
      if shown or (task.job and task.job:running()) then add("effect", key) end
    end
    if page.operation and page.operation.thread then add("operation", "operation") end
    if ui.resolve(page.busy, page) then add("busy", "busy") end
    local host = page.host or rex or ui
    if not seen[host] then
      seen[host] = true
      ui.query_work(page, now, items)
    end
  end)
  return items
end

function app:working(now) return #self:work(now) > 0 end

local divider_spinner = ui.spinner("braille")
-- Start, continue or end the sweep of the visible page.
local function advance_sweep(self, now)
  local busy = self:working(now)
  if not self.pulse_start then
    if not busy then return false end
    self.pulse_start = now
  end
  local phase = (now - self.pulse_start) / sweep_seconds
  if phase >= 1 and not busy then self.pulse_start = nil end
  return busy, phase
end

-- A dialog without a divider of its own shows its work on the page behind it,
-- where that divider is still in view.
local function sweep_backdrop(self, frame, now)
  local backdrop = self.backdrop
  if not backdrop or self.beneath then return false end
  local busy, phase = advance_sweep(self, now)
  local line = backdrop.idle
  if busy or self.pulse_start then
    line = ui.compose(ui.divider_row(self.pulse_start and ui.motion_enabled() and phase % 1 or nil,
      busy and divider_spinner:frame(now) or nil), backdrop.width, 1)[1]
  end
  if frame[backdrop.row] == line then return false end
  frame[backdrop.row] = line
  return true
end

local function sweep(self, frame, now)
  if self.beneath then
    -- No later frame would end a sweep, a spinner or a message of progress here.
    if self.notice_line and self.notice and self.notice.kind == "progress" then
      frame[self.divider_row] = ui.compose(ui.divider_row(), self.width, 1)[1]
    end
    return false, false
  end
  local busy, phase = advance_sweep(self, now)
  if not phase then return false, false end
  local row = self.divider_row
  if not row then return false, false end
  -- Reduced motion keeps a still spinner as the only sign of a read.
  local sweeping = self.pulse_start and ui.motion_enabled()
  local spinner = busy and divider_spinner:frame(now) or nil
  local line = self.notice_line
  if not line then line = ui.compose(ui.divider_row(sweeping and phase % 1 or nil, spinner), self.width, 1)[1]
  elseif spinner and not (self.notice and self.notice.kind == "progress") then
    -- A message keeps its place. Work still shows at the end of the row.
    line = ui.mark_line(line, self.width, spinner)
  end
  local active = self.pulse_start ~= nil and ui.motion_enabled()
  if frame[row] == line then return false, active end
  frame[row] = line
  return true, active
end

-- Patch the cached frame for everything in motion: the divider sweep, then
-- each drawn widget with an overlay(lines, now, box) method. An overlay edits
-- a fresh copy of the lines its draw returned and reports whether it is still
-- moving. Returns whether any cell changed; app:animating() reports motion.
function app:animate(frame, now)
  local changed, active = sweep(self, frame, now)
  -- Eased progress fills and rolling counters feed draw(), so they relayout.
  if ui.values_moving(now) then active, self.needs_frame = true, true end
  local playing = self.playing
  for i = #(playing or {}), 1, -1 do
    local item = playing[i]
    if item:settled(now) then
      table.remove(playing, i)
      if item.redraw then self.needs_frame = true end
    else
      active = true
      if item.redraw then self.needs_frame = true end
    end
  end
  -- Overlays return true to animate at the frame rate, or the os.clock time of their next
  -- visual change (a stepped glow), so the loop can sleep until then.
  local full, next_at = active, nil
  for _, box in ipairs(self.overlays or {}) do
    local lines = {}
    for i = 1, box.h do lines[i] = box.lines[i] end
    local moving = box.node:overlay(lines, now, box)
    if type(moving) == "number" then
      active = true
      if not next_at or moving < next_at then next_at = moving end
    elseif moving then
      active, full = true, true
    end
    for i = 1, box.h do
      if self.canvas:replace(frame, box, i, lines[i]) then changed = true end
    end
  end
  self.motion_active = active
  self.motion_full, self.motion_next = full, not full and next_at or nil
  return changed
end

-- Count a tween, spring or anything with settled(now) as motion on this page
-- until it settles. Set item.redraw when draw() reads its value, so each frame
-- relayouts; an overlay that reads it needs no redraw.
function app:play(item)
  self.playing = self.playing or {}
  for _, playing in ipairs(self.playing) do
    if playing == item then return item end
  end
  self.playing[#self.playing + 1] = item
  self.motion_active = true
  return item
end

-- True while the visible page has something in motion, so the run loop
-- draws at the frame rate instead of waiting for input.
function app:animating()
  local page = self.pages[#self.pages]
  if page then return page:animating() end
  return self.operation ~= nil or self.motion_active == true
end

-- Data shared through queries and mutations: see query.lua.
function app:observe(name, def, on_change) return ui.observe(self, name, def, on_change) end
function app:unobserve(name) return ui.unobserve(self, name) end
function app:observed(name) return ui.observed(self, name) end
function app:mutation(def) return ui.mutation(self, def) end

function app:refresh(reason)
  -- A periodic refresh leaves queries to their own schedule.
  local observing = (reason == nil or reason == "manual") and ui.refetch(self)
  if not self.on_refresh then
    if observing then self:pulse() end
    return observing
  end
  self:pulse()
  return self:effect("refresh", function(exec)
    return self:on_refresh(reason or "manual", exec)
  end, { quiet = true })
end

-- Refreshes and component effects suspend here, leaving the input loop free.
-- Explicit operations outside a read retain their original ordering.
function app:exec(argv, options)
  local exec = self.effect_exec or (self.host or rex).exec
  return exec(argv, options)
end

-- One replaceable read per page. A new selection must never wait for a
-- previous request or accept its late reply. Keep writes on the normal path.
local function cancel_single(self)
  local read = self.pending_read
  self.pending_read, self.loading = nil, nil
  if read and read.job:running() then read.job:kill() end
end

function reader:cancel_read()
  cancel_single(self)
  self:cancel_effects()
end

-- argv can also be a function(exec) that returns a result, or nil and an
-- error. Each command it runs through exec suspends it, so a read of several
-- steps leaves the input loop free. It is still one read: a new one replaces
-- it with whichever step runs.
function reader:read_async(argv, options, done, foreground)
  cancel_single(self)
  local exec = (self.host or rex).exec
  local function complete(result, err)
    local changed = done(result, err)
    if changed and not foreground then self:pulse() end
    return changed
  end
  if foreground then self:pulse() end
  if type(argv) == "function" then return self:read_steps(argv, complete, foreground) end
  if type(exec) ~= "table" or not exec.start then return complete(exec(argv, options)) end
  local job, err = exec.start(argv, options)
  if not job then return complete(nil, err) end
  self.pending_read = { job = job, done = complete, quiet = not foreground, started = os.clock() }
  self.loading = foreground or nil
  return not not foreground
end

local not_started = { running = function() return false end, wait = function() end }
function reader:read_steps(run, complete, foreground)
  local exec = (self.host or rex).exec
  if type(exec) ~= "table" or not exec.start then
    return complete(run(function(argv, options) return exec(argv, options) end))
  end
  local thread
  local function steps()
    return run(function(argv, options)
      local job, err = exec.start(argv, options)
      if not job then return nil, err end
      return coroutine.yield(job)
    end)
  end
  local read = { quiet = not foreground, started = os.clock() }
  local function settle(ok, value, err)
    if not ok then return complete(nil, tostring(value)) end
    if coroutine.status(thread) == "dead" then return complete(value, err) end
    read.job = value
    self.pending_read, self.loading = read, foreground or nil
    return false
  end
  -- Rex cancels a coroutine and its jobs when the one that created it returns.
  -- So a read that starts inside an effect creates its own from the main loop.
  function read.done(...)
    thread = thread or coroutine.create(steps)
    return settle(coroutine.resume(thread, ...))
  end
  local outer, main = coroutine.running()
  if outer and not main then
    read.job = not_started
    self.pending_read, self.loading = read, foreground or nil
    return not not foreground
  end
  local changed = read.done()
  if self.pending_read == read then return not not foreground end
  return changed
end

function reader:poll_read()
  local read = self.pending_read
  if not read then return false end
  if read.job:running() then return false end
  local visible = self.loading ~= nil
  self.pending_read, self.loading = nil, nil
  local changed = read.done(read.job:wait())
  return changed or visible and self.pending_read ~= read
end

-- A content area for a page's first read. opts.label replaces "Loading…".
function ui.loader(opts)
  return ui.component(opts, { build = function(self) return ui.column{ ui.loading_label(self.label) } end })
end

function app:end_source()
  local source = self.source
  if source then
    self.source, self.search_drag = nil, nil
    source:cancel_read()
  end
end

function app:poll_source(now)
  local source = self.source
  if not source then return false end
  if source:moved() then
    source:schedule()
    return true
  end
  if source.due and now >= source.due then
    source:load(false)
    return true
  end
  if source.provider.rows then return source:follow() end
  return source:take_answer()
end

-- Whether another page is open in front of this one.
function app:covered() return top_page(root_page(self)) ~= self end

function app:current_item(view)
  if self.source and self.source.view == view and self.source.display then
    return self.source:current()
  end
  return view:current()
end

function app:selected_value()
  if self.source and self.source.field.value:find("%S") then
    return self.source:selection_value()
  end
  if self.selection_value then return self:selection_value() end
end

function app:search_box()
  if self.source then return self.source.field, self.source.view end
  local view = ui.resolve(self.search, self)
  if view and not view.cell_editor then return ui.search_field(view), view end
end

-- The action a footer hint runs: its own action, or what its F-key or Ctrl letter is bound to.
local function hint_action(app, hint)
  if hint.action then return hint.action end
  local key = tostring(hint[1] or "")
  if key:match("^F%d+$") then return app.keys and app.keys[key] or defaults[key] end
  local letter = ui.ctrl_letter(ui.key_label(key))
  if letter then
    local raw = string.char(letter:byte() - 64)
    return app.keys and app.keys[raw] or defaults[raw]
  end
  if key == tostring(G.key_enter) or key == "Enter" then return "open" end
end

-- Avoid building the command list (and evaluating its callbacks) on every repaint.
local skip_command = { palette = true, help = true, quit = true, close = true, tab = true }
local f1_actions = { "F1", "Actions", "key", action = "palette", priority = 0 }
local function has_palette(self, hints, toggles)
  if self.is_card or self.palette_enabled == false then return false end
  if self.send_with_ctrl_p then return f1_actions end
  if self.keys and self.keys["\16"] and self.keys["\16"] ~= "palette" then return false end
  if self.source or self.actions or self.shortcuts or self.on_details or self.on_refresh
    or ui.refreshable(self) or self.selection_value or (toggles and #toggles > 0) then return true end
  for _, hint in ipairs(hints or {}) do
    local action = hint_action(self, hint)
    if action and not skip_command[action] and action ~= "open" and hint ~= ui.source_hint then return true end
  end
  return false
end

-- Only actions present on the page appear, in the same order across viewers.
function ui.action_order(extra)
  local keys = { "Ctrl+P", "Esc" }
  if extra.search_first then keys[#keys + 1] = "/" end
  if extra.selection ~= false then
    keys[#keys + 1] = "Ctrl+C"
    keys[#keys + 1] = "Ctrl+V"
  end
  if not extra.search_first then keys[#keys + 1] = "/" end
  if extra.refresh ~= false then keys[#keys + 1] = "Ctrl+R" end
  if extra.open ~= false then keys[#keys + 1] = "Enter" end
  for _, key in ipairs(extra) do keys[#keys + 1] = key end
  return keys
end

local function selection_hints(app)
  return {
    { "Ctrl+C", app.copy_label or "Copy", short = "Copy", action = "copy", icon = tostring(G.copy) },
    { app.send_with_ctrl_p and "Ctrl+P" or "Ctrl+V", app.send_label or "Send to work pane",
      short = "Send", action = "paste_work", icon = tostring(G.paste) },
  }
end

local function draw_page(self, frame, w, h)
  if self.before_frame then self:before_frame(w, h) end
  local counter = self.counter == true and self.body:counter(w) or self.counter and ui.text(ui.resolve(self.counter, self)) or ""
  local notice = not self.edit_notice and ui.notice_message(self)
  local message = self.edit_notice or notice or ui.resolve(self.message, self)
  local hints = ui.resolve(self.hints, self)
  local field, view = self:search_box()
  local source = self.source
  if self.filter_prompt and (self.filter_prompt ~= field or field.value ~= "") then self.filter_prompt = nil end
  if source then
    if self.counter ~= false and (source.display or source.due or source:reading()) then counter = source:counter() end
    message = self.edit_notice or (source.message and (source.message + G.sep + (G.key_ctrl + "R to retry")))
    hints = { { "/", source.provider.title, "info", short = "Search" } }
    if source.ready and source.results:current() then
      hints[#hints + 1] = ui.move_hint
      hints[#hints + 1] = { tostring(G.key_enter), source:open_label(), "success", action = "open" }
    end
    hints[#hints + 1] = { "Esc", "Back to filter", "muted", action = "quit" }
    for _, hint in ipairs(source.provider.hints or {}) do hints[#hints + 1] = hint end
  elseif field and not self.show_search then
    local empty = view.current and not view:current()
    hints = ui.search_hints(hints or {}, field.value ~= "" or self.filter_prompt ~= nil, empty,
      view.source_search or self.source_search, self.shortcuts and not self.is_card)
  end
  -- Hide routine navigation only in the legend. Bindings and Actions still
  -- use the original hints, including on search results and nested cards.
  if self.navigation_hints == false and hints then
    local visible = {}
    for _, hint in ipairs(hints) do
      if not hint.navigation then visible[#visible + 1] = hint end
    end
    hints = visible
  end
  -- Keep a filtered row in place while its cell owns the keyboard and caret.
  local editing = self.focus and self.focus.cell_editor
  if editing then field = self.focus.search_field end
  local searching = field and (field.value ~= "" or source or self.filter_prompt or self.show_search)
  local footer = {}
  -- A tab strip and its route take two rows. Leave space for the active
  -- record and a possible heading before wrapping shortcuts or adding a rule.
  local min_body = self.option_strip and self.option_strip.height and self.option_strip.height + 2 or 1
  local max_lines = math.max(1, math.min(h - min_body, self.footer_lines or h))
  local divider_space = math.max(3, min_body + 1)
  local toggles = self.option_strip and self.option_strip:option_hints()
  local palette = has_palette(self, hints, toggles)
  if palette or (hints and #hints > 0) then
    local close = not self.is_page and self.close_hint ~= false
    local refresh = palette and (source or ui.refreshable(self)) and self:binding("\18") == "refresh"
    hints = ui.with_core_hints(hints or {}, close, refresh, self.on_details)
  end
  if self.footer_order and (self.selection_value or source) then
    local selection = selection_hints(self)
    for _, hint in ipairs(hints or {}) do selection[#selection + 1] = hint end
    hints = selection
  end
  if h > 1 and (hints or palette or message or counter ~= "") then
    footer = ui.footer(w, {
      hints = hints or {}, count_width = ui.width(counter), message = message,
      toggles = toggles, palette = palette, order = self.footer_order,
      hits = self.footer_hits,
      wrap = max_lines >= 2 and h >= 4, max_lines = max_lines, height = h, fit_message = self.fit_message,
    })
    -- A notice rides on the divider when there is one, so every footer hint
    -- stays put; only panes too short for a divider lend it a footer row.
    -- Plain messages (errors, warnings) do the same, cut at the end, never the start.
    if message and not (notice and message == notice) then
      local styled = type(message) == "table"
      local where = self.where
      local text = ui.readable_error(styled and message.text or message,
        where and where.kind ~= "local" and ui.host and ui.host.label(where) or nil)
      local retry = ui.refreshable(self) and self:binding("\18") == "refresh"
        and (text:find("^Can't ") or (styled and message.style == "danger"))
        and not text:find(G.key_ctrl + "R", 1, true) and " " .. (G.sep + (G.key_ctrl + "R Retry")) or ""
      -- Shorten the message itself so the retry key always stays in view.
      local room = math.max(8, w - 6 - ui.width(retry))
      if ui.width(text) > room then text = ui.fit_head(text, room) end
      notice = { text = G.alert + text .. retry, style = styled and message.style or "warning" }
      message = notice
    end
    if notice and message == notice then
      local shown = notice
      local plan = {
        hints = hints or {}, count_width = ui.width(counter), toggles = toggles, palette = palette, order = self.footer_order,
        wrap = max_lines >= 2 and h >= 4, max_lines = max_lines, height = h, fit_message = self.fit_message,
      }
      self.footer_hits = {}
      plan.hits = self.footer_hits
      footer = ui.footer(w, plan)
      if h - #footer < divider_space then
        notice = nil
        self.footer_hits = {}
        plan.hits = self.footer_hits
        footer = ui.notice_footer(w, plan, shown)
      end
    end
  end
  local divider = #footer > 0 and h - #footer >= divider_space and self.footer_divider ~= false
  local height = h - #footer - (divider and 1 or 0)
  local header = self.body.axis == "height" and self.body[1] or self.body
  local inline = searching and (header.search_header or source and header == source.provider.input)
  local separate = searching and not inline and height > 1
  if separate then height = height - 1 end
  if self.on_layout then self:on_layout(w, height) end
  if inline and ui.resolve(header.hidden, header) then
    inline, separate = false, height > 1
    if separate then height = height - 1 end
  end
  local row, col = draw_body(self, frame, w, height, separate and 2 or 1, inline and w - ui.search_width(w))
  if separate or inline then
    local sy, sx = ui.draw_search(self, field, frame, w)
    if not editing then row, col = sy, sx end
  end
  if self.counter == true and not source then counter = self.body:counter() end
  ui.place_footer(frame, h, w, footer, counter, divider)
  self.footer_offset = h - #footer
  self.divider_row = divider and h - #footer or nil
  self.notice_line = divider and notice and ui.notice_divider(w, notice) or nil
  if self.notice_line then frame[self.divider_row] = self.notice_line end
  return row, col
end

function app:frame(w, h, redrawn)
  local page = self.pages[#self.pages]
  if page then return page:frame(w, h) end
  local frame = {}
  self.footer_hits, self.footer_offset = {}, nil
  self.divider_row, self.search_x = nil, nil
  if w < 1 or h < 1 then return frame end
  self.width, self.height = w, h
  self.size = ui.size(w, h, self.compact_max)
  -- Compact is a property of the pane, not of a column inside it (ui.compact()).
  ui.pane_width, ui.pane_compact_max = w, self.compact_max
  local offered = ui.refreshable(self)
  local outer = ui.begin_queries(self)
  local ok, row, col = pcall(draw_page, self, frame, w, h)
  ui.end_queries(self, outer, not ok)
  if not ok then error(row, 0) end
  -- The footer comes first, and only the body tells whether there is something to
  -- refresh. Draw once more when that has changed.
  if not redrawn and ui.refreshable(self) ~= offered then return self:frame(w, h, true) end
  self:animate(frame, os.clock())
  return frame, row, col
end

-- Only an entity hit calls the returned function, after selecting its row.
-- The app owns the pair so another widget or an intervening action cancels it.
-- Standalone widgets use the same dispatcher with themselves as the owner.
-- Two clicks on one row within this many seconds (os.clock is wall time in Rex) count as a double click.
ui.double_click_seconds = ui.double_click_seconds or 0.4
function ui.item_click(owner, key)
  if not key or key == "idle" or key == "release" then return end
  local previous = owner.last_click
  owner.last_click = nil
  if key ~= "click" then return end
  local now = os.clock()
  return function(view, id)
    local double = previous and previous.view == view and previous.id == id
      and now - previous.time <= ui.double_click_seconds
    local open = double and not view.open_on_click or not double and view.open_on_click
    local pair = not double and { view = view, id = id, time = now } or nil
    owner.last_click = pair
    local function activate()
      if open then
        owner:handle(owner.binding and owner:binding("\r") or "open")
        owner.last_click = pair
      end
    end
    -- A primary press selects immediately. Even a single-click menu waits
    -- for a stationary release before running an action.
    if view.drag_to and owner ~= view then
      local item = view:current()
      return true, open and function() if view:current() == item then activate() end end or nil, view.drag_to
    end
    activate()
    return true
  end
end

local function box_at(boxes, y, x)
  for _, box in ipairs(boxes) do
    if y >= box.y and y < box.y + box.h and x >= box.x and x < box.x + box.w then return box end
  end
end

local function accelerate(self, letter)
  for _, box in ipairs(self.boxes or {}) do
    -- Source search takes over the body but leaves the tab strip interactive.
    if (not self.source or box.node.activate_option) and ui.accelerate(box.node, letter) then return true end
  end
  return false
end

-- Capture motion for the row, scrollbar or text field under the press.
-- Search results share the source widget's layout box below its header.
local function pointer(self, box, target, key, y, x, click, inset)
  local handled, release, drag = target:handle(key, y - box.y + 1 - (inset or 0), x - box.x + 1, click)
  if handled and key == "click" and (target.draggable or drag) then
    self.grab = { node = target, box = box.node, focus = self.focus, inset = inset or 0,
      y = y, x = x, on_release = type(release) == "function" and release, drag = drag }
  end
  return handled
end

function app:handle(key, y, x)
  local click = ui.item_click(self, key)
  local page = self.pages[#self.pages]
  if page then
    local changed = page:handle(key, y, x)
    if page.closed and self.pages[#self.pages] == page then
      self:pop()
      return true
    end
    return changed
  end
  if key == "click" and self.footer_offset and y > self.footer_offset then
    self.grab, self.search_drag = nil, nil
    for _, hit in ipairs(self.footer_hits) do
      if hit.row == y - self.footer_offset and x >= hit.first and x <= hit.last then
        local action = hit.action or self:binding(hit.key)
        return action and self:handle(action) or false
      end
    end
    return false
  end
  local field, view = self:search_box()
  if key == "quit" and self.source then
    self:end_source()
    self.edit_notice = nil
    return true
  end
  if field and self.filter_prompt == field and (key == "quit" or key == "clear") then
    self.filter_prompt = nil
    if field.value == "" then return true end
  end
  if (key == "search_source" or (key == "text" and y == "/")) and not self.source then
    local provider = ui.resolve(view and view.source_search or self.source_search, self)
    if provider then
      ui.start_source(self, provider.view or view, provider, field and field.value or provider.initial_query)
      self.edit_notice = nil
      return true
    elseif field and self.shortcuts and not self.is_card and field.value == "" and not self.filter_prompt then
      -- A local list normally filters as you type. Slash also reveals its empty field.
      self.filter_prompt = field
      return true
    end
  end
  if self.source and (key == "idle" or not key) then return false end
  if key == "click" then self.search_drag = nil end
  if field and self.search_x and ((key == "click" and y == 1 and x >= self.search_x)
    or (key == "drag" and self.search_drag == field)) then
    self.grab, self.search_drag = nil, field
    return field:handle(key, 1, x - self.search_x + 1)
  end
  if key == "release" then self.search_drag = nil end
  -- Keep motion and release with the widget that received the press, even
  -- over a neighboring button or list. Never replay a drag as a new click.
  if key == "drag" or key == "release" then
    local grab = self.grab
    if key == "release" then self.grab = nil end
    if not grab or self.focus ~= grab.focus then return false end
    if grab.y == y and grab.x == x then
      if key == "release" and grab.on_release then grab.on_release() return true end
      return false
    end
    self.last_click = nil
    grab.y, grab.x, grab.on_release = y, x, nil
    for _, box in ipairs(self.boxes) do
      if box.node == grab.box then
        local row, col = y - box.y + 1 - grab.inset, x - box.x + 1
        if grab.drag then return grab.drag(grab.node, row, col) end
        return grab.node:handle("drag", row, col)
      end
    end
    return false
  end
  if key and key ~= "idle" then self.grab, self.edit_notice = nil, nil end
  if ui.notice_handle(self, key) then return true end
  if field and (field.value ~= "" or self.filter_prompt) and (key == "page_up" or key == "page_down" or key == "last") then
    return field:handle(key == "page_up" and "document_start" or "document_end")
  end
  -- Shift+vertical movement targets the filtered list. Horizontal selection
  -- stays with the active text field.
  if not self.source and self.focus and self.focus.range_select
    and (key == "select_up" or key == "select_down" or key == "select_page_up" or key == "select_page_down") then
    return self.focus:handle(key, y, x)
  end
  if ui.search_input(field, key, y, x, self.source) then return true end
  local focus = field or self.focus
  if (key == "copy" or key == "cut") and focus and type(focus.selection) == "function"
    and focus:selection() then
    local input = focus.cell_editor and focus.cell_editor.field or focus
    if input.selected_text and not input.on_copy then
      if key == "copy" then return self:copy_value(input:selected_text()) end
      if input.single_line or input.active or input.editable then return ui.cut_selection(self, focus, input) end
    end
    local ok, err = focus:handle(key)
    if ok then self:notify(key == "copy" and "Copied" or "Cut", "success")
    else self:notify(err or "Cannot copy selection", "error") end
    return true
  end
  if key == "palette" then return self:palette() end
  if key == "details" and self.on_details then
    local target = self.source or self.focus
    local item = target and target.current and target:current()
    if item and (not self.source or self.source.ready) then self:on_details(item)
    else self:notify("Select an item first", "warning") end
    return true
  end
  if self.option_strip and self.option_strip:activate_option(key) then return true end
  local source = self.source
  if source then
    if source.provider.on_key and source.provider.on_key(source, key) then return true end
    if key == "accelerator" then return accelerate(self, y) end
    if key == "refresh" then
      if source.provider.rows then
        self:refresh("manual")
      elseif source.retry_more and source.cursor then
        source:load(true)
      else
        source:schedule(true)
        if source.due then source:load(false) end
      end
      return true
    end
    if key == "tab" or key == "backtab" then
      self:end_source()
    elseif key ~= "copy" and key ~= "paste_work" and key ~= "close" then
      local mouse = key == "click" or key == "shift_click" or key == "wheel_up" or key == "wheel_down"
      if mouse then
        local box = box_at(self.boxes, y, x)
        if box then
          local node, row, col = box.node, y - box.y + 1, x - box.x + 1
          if node.activate_option then return node:handle(key, row, col) end
          if node == source.view and source.display then
            if node.draw_header then row = row - 1 end
            return row > 0 and source.ready
              and pointer(self, box, source.results, key, y, x, click, node.draw_header and 1 or 0)
          end
        end
      else
        for _, box in ipairs(self.boxes) do
          if box.node.activate_option and box.node:activate_option(key) then return true end
        end
      end
      -- Keep prior rows visible during a read, but never act on an outdated match.
      if source.field.value:find("%S") then
        return not mouse and source.ready and source.results:handle(key, y, x, click) or false
      end
      if key == "open" then self:end_source() end
    end
  end
  local transfer = key == "copy" or key == "paste_work"
  if not (self.source and transfer) and self.on_key and self:on_key(key, y, x) then return true end
  if key == "accelerator" then return accelerate(self, y) end
  if transfer and (self.source or self.selection_value) then
    local text = focus and focus.selected_text and focus:selected_text()
    if self.source and not text and self.source:refuse() then return true end
    ui.copy_selection(self, focus, key == "paste_work")
    return true
  end
  if key == "refresh" and self:refresh() then return true end
  if key == "quit" or key == "close" then
    self:end_source()
    self:cancel_read()
    self.closed = true
    return true
  end
  if key == "tab" or key == "backtab" then
    for i, node in ipairs(self.focus_order) do
      if node == self.focus then
        self.focus = self.focus_order[(i - 1 + (key == "tab" and 1 or -1)) % #self.focus_order + 1]
        return true
      end
    end
    return false
  end
  if key == "click" or key == "shift_click" or key == "wheel_up" or key == "wheel_down" then
    local box = box_at(self.boxes, y, x)
    if not box then return false end
    local target = box.node
    if not target.focusable or target.disabled then return false end
    if key == "shift_click" and not target.range_select then return false end
    if key == "click" or key == "shift_click" then self.focus = target end
    pointer(self, box, target, key, y, x, click)
    return true
  end
  return self.focus and not self.focus.disabled and self.focus:handle(key, y, x)
end

function app:binding(raw)
  if #self.pages > 0 then return self.pages[#self.pages]:binding(raw) end
  local notice_action = ui.notice_binding(self, raw)
  if notice_action then return notice_action end
  local field = self:search_box()
  local key = function_keys[raw] or raw
  if self.source and defaults[key] == "refresh" then return "refresh" end
  local action = self.keys and (self.keys[key] or self.keys[raw])
  if raw == "\4" or raw == "[100;5u" then
    if self.on_details then return "details" end
    if self.option_strip then
      for _, hint in ipairs(self.option_strip:option_hints()) do
        if hint.action == "toggle_details" then return hint.action end
      end
    end
  end
  if field then
    if raw == " " and field.value == "" and not self.source then return action end
    if #raw == 1 and raw:byte() >= 32 and raw:byte() < 127 then return nil end
    if field.value ~= "" or self.source then
      local edit = ui.edit_key(field, raw)
      if edit == "select_all" and self.filter_select_all == false and action then return action end
      if edit then return edit end
    end
  end
  if self.selection_value or self.source then
    if raw == "\3" or raw == "[99;5u" then return "copy" end
    if raw == "\22" or raw == "[118;5u" then return "paste_work" end
    if self.send_with_ctrl_p and (raw == "\16" or raw == "[112;5u") then return "paste_work" end
  end
  return ui.edit_key(self.focus, raw) or action or defaults[key]
end

-- A tab can own reads outside the visible page, such as a shared sampler.
-- Close them even if the terminal disappears or a renderer raises an error.
function app:shutdown(current)
  if current and current ~= self then current:shutdown() end
  for _, page in ipairs(self.pages) do page:shutdown() end
  if self.operation then self.operation:finish() end
  self:end_source()
  self:cancel_read()
  ui.release_queries(self)
  if self.on_exit then self:on_exit() end
  if not self.is_page then ui.close_queries(self) end
end

-- One pass of everything in progress, for the page and all pages above it.
-- The run loop calls it. A test calls it with its own clock.
function app:poll_work(now)
  now = now or os.clock()
  local dirty, pages, all = false, {}, {}
  each_page(self, function(page) all[#all + 1] = page end)
  -- A write must advance even while another page covers its dialog.
  for _, page in ipairs(all) do
    if page.operation and page.operation:poll(now, page ~= top_page(self)) then dirty = true end
  end
  local page = top_page(self)
  if page.source and page:poll_source(now) then dirty = true end
  if page.pending_read and page:poll_read() then dirty = true end
  if page.readers and page:poll_named(now) then dirty = true end
  page = top_page(self)
  each_page(self, function(open) pages[open] = true end)
  local polled = {}
  for open in pairs(pages) do
    local host = open.host or rex or ui
    if not polled[host] then
      polled[host] = true
      local changed, failures = ui.poll_queries(open, now, page, pages)
      if changed then dirty = true end
      -- The page that asked may be gone. Tell the one on screen.
      for _, failure in ipairs(failures or {}) do
        if self.closing then self.close_failed = true end
        if not failure.handled or self.closing then
          top_page(self):notify(failure.text, "error")
          dirty = true
        end
      end
    end
  end
  return dirty
end

-- A closed viewer stays on screen until its writes are done, and stays open
-- when one fails, so nothing typed is lost. An operation stops as after Cancel.
function app:holds_close()
  local saving, work = ui.saving(self)
  local stopping = stop_operations(self)
  if saving or #stopping > 0 then
    if not self.closing then
      self.closing, self.close_failed, self.stopped = true, nil, {}
      self:notify((saving and work or "Stopping safely…") .. " Closes when done", "progress")
      self.needs_frame = true
    end
    for _, operation in ipairs(stopping) do self.stopped[operation] = true end
    return true
  end
  if not self.closing then return false end
  local failed = self.close_failed
  for operation in pairs(self.stopped) do failed = failed or operation.failed end
  self.closing, self.close_failed, self.stopped = nil, nil, nil
  if failed then self.closed = nil end
  return failed == true
end

-- Each replacement brings its own input bindings, renderers and event loop.
-- Keep the terminal session outside the loop so swapping never leaves raw
-- mode, flickers through the shell or nests calls to :run().
function app:run_loop(current, options, watch)
  local function visible_page()
    local page = current()
    while #page.pages > 0 do page = page.pages[#page.pages] end
    return page
  end
  local keys = setmetatable({}, {
    __index = function(_, raw)
      return visible_page():binding(raw)
    end,
  })
  local read = ui.input(keys, options)
  local function loop()
    local drawn, w, h, checked, dirty = {}, 80, 24, nil, true
    local frame, row, col, sized, deadline
    local hangups = 0
    local motion = ui.transitions()
    local function render(now)
      ui.render(motion:paint(frame, now), drawn, h, row, col, w)
    end
    local function finished()
      return current().closed and not current():holds_close()
    end
    local function repaint(page)
      if not frame or page ~= visible_page() then return end
      local clock = os.clock()
      -- Card coordinates are relative to the dialog, not the terminal.
      if page.is_card then
        if page.motion_active then
          frame, row, col = current():frame(w, h)
          render(clock)
        elseif sweep_backdrop(page, frame, clock) or motion:due(clock) then render(clock) end
      elseif page:animate(frame, clock) or motion:due(clock) then
        render(clock)
      end
    end
    local function paint()
      frame, row, col = current():frame(w, h)
      local page, clock = visible_page(), os.clock()
      motion:observe(page, w, h, clock)
      render(clock)
      if page.on_paint then page:on_paint() end
    end
    while not finished() do
      local page = visible_page()
      local clock, now = os.clock(), os.time()
      -- The size call is cheap. Idle passes come every ui.idle_tenths, so check on each one;
      -- in frame mode check every ui.size_interval seconds.
      if not sized or not deadline or clock - sized >= ui.size_interval then
        sized = clock
        local size = rex.block.call("com.superlogical.terminal", "size")
        if size and size.columns > 0 and size.rows > 0 and (size.columns ~= w or size.rows ~= h) then
          w, h, drawn, dirty, frame = size.columns, size.rows, {}, true, nil
        end
      end
      -- Show what is known before anything is asked for the first time.
      if not frame then
        paint()
        dirty = false
      end
      if now ~= checked then
        checked = now
        if page.on_tick and page:on_tick(now) then dirty = true end
      end
      if watch and frame then
        local replacement = watch(self, current(), clock, w, h)
        if replacement then
          if deadline then ui.input_wait(ui.idle_tenths) end
          options.patient = nil
          return replacement
        end
      end
      if page.auto_refresh and ui.auto_refresh(page, clock) then dirty = true end
      if page.expire_notice and page:expire_notice(clock) then dirty = true end
      if current():poll_work(clock) then dirty = true end
      if finished() then break end
      local working = page:working(clock)
      if page.needs_frame then page.needs_frame, dirty = nil, true end
      if dirty then
        paint()
      elseif motion.active or page.pulse_start or working or page.motion_active or page.notice_moving then
        repaint(page)
      end
      page.repaint = repaint
      local animating = frame ~= nil
        and (motion.active ~= nil or working or page:animating() or page.notice_moving == true)
      if animating ~= (deadline ~= nil) then
        -- One tty change per transition: poll input while frames run, block on it when idle.
        ui.input_wait(animating and 0 or ui.idle_tenths)
        options.patient = animating or nil
        deadline = animating and os.clock() or nil
      end
      if deadline then
        -- Frame mode: sleep to the next frame deadline, then drain queued input.
        deadline = math.max(deadline + ui.frame_seconds, os.clock())
        -- Stepped motion only (a change glow): wake at its next step, not every frame.
        if not motion.active and page.motion_next and not page.motion_full
          and not page.notice_moving and not working then
          deadline = math.max(deadline, math.min(page.motion_next, os.clock() + ui.size_interval))
        end
        local wait = deadline - os.clock()
        if wait > 0 and rex.sleep then rex.sleep(wait) end
        dirty = not current().closing and current():handle("idle") or false
        for _ = 1, 64 do
          if current().closed and not current().closing or visible_page() ~= page then break end
          local key, y, x = read()
          if key == "idle" then break end
          if current().closing then key = nil end
          if key then ui.refresh_input(page, os.clock()) end
          if current():handle(key, y, x) then dirty = true end
        end
      else
        local started = os.clock()
        local key, y, x = read()
        -- A blocking read that keeps returning at once has lost its terminal:
        -- the pane closed under the viewer. Stop instead of spinning.
        hangups = key == "idle" and os.clock() - started < 0.005 and hangups + 1 or 0
        if hangups >= 200 then break end
        if key and key ~= "idle" then ui.refresh_input(page, os.clock()) end
        dirty = not current().closing and current():handle(key, y, x) or false
      end
      -- Show the result of input now, before the next pass runs ticks, polls
      -- or a plugin's refresh.
      if dirty and not finished() then
        paint()
        dirty = false
      end
      if page.closed or page ~= visible_page() then page.repaint = nil end
    end
    if deadline then ui.input_wait(ui.idle_tenths) end
  end
  return loop()
end

function app:run(status, current)
  status = status or { id = "view", app = "rex-ui" }
  current = current or function() return self end
  if ui.mount then return ui.mount(self, current, status) end
  local options = { idle = "idle", text = "utf8", kitty_keys = self.kitty_keys ~= false,
    bracketed_paste = self.bracketed_paste }
  local root, watch = self, ui.watch_viewer and ui.watch_viewer()
  local ok, err = pcall(ui.full_screen, status, options, function()
    while true do
      local next_view = root:run_loop(current, options, watch)
      if not next_view then break end
      root:shutdown(current())
      root, current, watch = next_view.root, next_view.current, next_view.watch
    end
  end)
  root:shutdown(current())
  if not ok then error(err, 0) end
end

-- Idle passes wake every ui.idle_tenths of a second when no input arrives: ticks,
-- auto-refresh, notices and resizes are checked then. Keys still arrive at once.
ui.idle_tenths = ui.idle_tenths or 3

-- Show action feedback in the footer: see ui.notify in notify.lua.
function app:copy_value(text, options) return ui.copy_value(self, text, options) end
function app:notify(text, options) return ui.notify(self, text, options) end
function app:expire_notice(now) return ui.expire_notice(self, now) end

function ui.app(opts)
  assert(opts.body, "An app needs a body")
  if opts.option_strip then opts.option_strip.footer_options = true end
  if opts.selection_value then opts.shortcuts = opts.shortcuts or {} end
  if opts.search or opts.shortcuts then opts.bracketed_paste = true end
  opts.boxes, opts.focus_order, opts.pages = {}, {}, {}
  return ui.widget(opts, app)
end

-- The top border of a dialog. Measure the count first. Keep both corners and a
-- visible rule between it and the title, including for wide Unicode characters.
local function card_top(cw, dialog, edge)
  local icon, title = dialog.card_icon, dialog.card_title
  if not title or cw < 12 then return ui.card_edge("╭", "╮", edge) end
  local mark = icon and ui.width(icon[1]) or 0
  local room, detail = cw - 6 - mark, ui.text(dialog.card_detail)
  if ui.width(detail) + 3 > room then detail = "" end
  detail = detail ~= "" and " " .. detail .. " " or ""
  local label = ui.fit_head(ui.text(title), room - ui.width(detail))
  return ui.row{ height = 1, ui.label{ text = "╭─ ", style = edge, width = 3 },
    ui.label{ text = icon or "", width = mark },
    ui.label{ text = label, style = "help_section", width = ui.width(label) }, ui.spacer{ width = 1 },
    ui.fill{ style = edge }, ui.label{ text = detail, style = "muted", width = ui.width(detail) },
    ui.label{ text = "╮", style = edge, width = 1 } }
end

-- Draw content (iw cells wide) as a card centred over the faint view underneath.
-- Returns the frame and the card's content origin for mouse translation.
local function card_frame(under, w, h, content, rows, cw, border, dialog, extra_rows)
  local inset = border and 2 or 0
  -- A minimum height may leave undrawn rows between fixed-size controls.
  local ch = rows + (border and 2 or 0)
  -- Grow suggestions downwards so the editor stays under the pointer.
  local y0 = math.max(0, math.min(h - ch, math.floor((h - ch + (extra_rows or 0)) / 2)))
  local x0 = math.max(0, math.floor((w - cw) / 2))
  local card = { y = y0 + (border and 1 or 0), x = x0 + inset, rows = rows, w = cw - inset * 2, content = content }
  local edge = "border_focus"
  -- The rows of the page between the borders of the card.
  local function middle(page, height)
    local side = { glyph = "│", style = edge, width = border and 1 or 0 }
    return ui.row{ width = cw, height = height, ui.fill(side),
      ui.sheet{ page = page, margin = border and 1 or 0 }, ui.fill(side) }
  end
  -- The page underneath stays in view around the card.
  local function around(node, y, height)
    return ui.row{ height = height, ui.backdrop{ page = under, x = 0, y = y, width = x0 }, node,
      ui.backdrop{ page = under, x = x0 + cw, y = y } }
  end
  -- A fade replaces only the inner cells of the row that owns the changed widget.
  function card.render(index, line)
    return ui.compose(around(middle({ line }), card.y + index - 1, 1), w, 1)[1]
  end
  local panel = middle(content, rows)
  if border then
    panel = ui.column{ width = cw, card_top(cw, dialog, edge), panel, ui.card_edge("╰", "╯", edge) }
  end
  local frame = ui.compose(ui.column{ ui.backdrop{ page = under, x = 0, y = 0, height = y0 },
    around(panel, y0, ch), ui.backdrop{ page = under, x = 0, y = y0 + ch } }, w, h)
  return frame, card
end

-- Limits include the border. Percentages use the enclosing pane, recomputed
-- on resize. A minimum can override a percentage but never the pane itself.
local function card_bounds(available, minimum, maximum)
  if type(maximum) == "string" then
    local percent = assert(tonumber(maximum:match("^(%d+%.?%d*)%%$")), "Expected cells or a percentage")
    maximum = math.floor(available * percent / 100)
  end
  local low = math.min(available, math.max(1, minimum or 1))
  return low, math.min(available, math.max(low, maximum or available))
end

-- Run a pushed dialog app as a card over its owner: frame(w, h) supplies the content,
-- and mouse events are mapped into the card.
local function as_card(owner, dialog, layout, opts, default_width, default_height)
  opts = opts or {}
  dialog.is_card = true
  local inner_frame, inner_handle = dialog.frame, dialog.handle
  local card, under, width, height
  function dialog:frame(w, h)
    if #self.pages > 0 then return self.pages[#self.pages]:frame(w, h) end
    -- Freeze the parent for the lifetime of the dialog. Only a terminal
    -- resize needs another layout of the covered page.
    if not under or w ~= width or h ~= height then
      local pages = owner.pages
      local top = table.remove(pages)
      owner.beneath = true
      under, width, height = owner:frame(w, h), w, h
      owner.beneath = nil
      pages[#pages + 1] = top
    end
    local min_w, max_w = card_bounds(w, opts.min_width, opts.max_width)
    local min_h, max_h = card_bounds(h, opts.min_height, opts.max_height or default_height)
    if default_width and not opts.max_width and w >= 50 then
      max_w = math.max(min_w, math.min(default_width, w - 4))
    end
    local cw, rows, border, extra_rows = layout(self, max_w, max_h, min_w, min_h)
    cw = math.max(min_w, math.min(cw, max_w))
    border = border and cw >= 5 and max_h >= 3
    local inset = border and 2 or 0
    rows = math.max(min_h - inset, math.min(rows, max_h - inset))
    -- Only the part of the expansion above the minimum can shift the card.
    extra_rows = math.max(0, math.min(extra_rows or 0, rows + inset - min_h))
    local iw = cw - (border and 4 or 0)
    local content, row, col = inner_frame(self, iw, rows)
    local frame
    frame, card = card_frame(under, w, h, content, rows, cw, border, self, extra_rows)
    self.card_layer = card
    self.backdrop = nil
    local behind = owner
    while behind.is_card and behind.parent_page do behind = behind.parent_page end
    local row_at = not self.divider_row and behind.footer_divider ~= false and behind.divider_row
    if row_at then
      local covered, layer = false, self
      while layer and layer.is_card do
        local area = layer.card_layer
        if area and row_at >= area.y and row_at <= area.y + area.rows + 1 then covered = true end
        layer = layer.parent_page
      end
      if not covered then
        self.backdrop = { row = row_at, width = w, idle = frame[row_at] }
        sweep_backdrop(self, frame, os.clock())
      end
    end
    if row and col then return frame, card.y + row, card.x + col end
    return frame
  end
  function dialog:handle(key, y, x)
    if #self.pages == 0 and card and type(y) == "number" and type(x) == "number"
      and (key == "click" or key == "shift_click" or key == "drag" or key == "release" or key == "wheel_up" or key == "wheel_down") then
      local cy, cx = y - card.y, x - card.x
      if not self.grab and (cy < 1 or cy > card.rows or cx < 1 or cx > card.w) then return false end
      return inner_handle(self, key, cy, cx)
    end
    return inner_handle(self, key, y, x)
  end
  return owner:push(dialog)
end

function app:card(dialog, layout, opts)
  return as_card(self, dialog, layout, opts)
end

-- Commands for the palette: app.actions first, then footer hints and toggles, then
-- shortcuts that name an action. Each is {label, key, section, action | run, enabled, reason}.
function ui.palette_items(app)
  local items, seen = {}, {}
  local function add(item)
    if not item.label or item.label == "" then return end
    if seen.cut and item.action ~= "cut" and ui.key_label(item.key):find(ui.key_label("Ctrl+X"), 1, true) == 1 then return end
    local id = item.id or item.action or item.label
    if skip_command[item.action] then return end
    -- Explicit commands own their label and section. Their footer control
    -- still owns the current state, including false (e.g. Hidden and Pin).
    if seen[id] then
      if item.checked ~= nil then seen[id].checked = item.checked end
      if item.short then seen[id].short = item.short end
      return
    end
    seen[id] = item
    item.id = id
    items[#items + 1] = item
  end
  local field = app:search_box() or app.focus
  local selection = field and type(field.selection) == "function" and field:selection()
  local editable = field and (field.single_line or field.active or field.editable)
  if selection then
    add { label = "Copy selection", key = "Ctrl+C", section = "Selection", action = "copy" }
    if editable then add { label = "Cut", key = "Ctrl+X", section = "Selection", action = "cut" } end
    if app.filter_select_all ~= false then
      add { label = "Select all", key = "Ctrl+A", section = "Selection", action = "select_all" }
    end
    if editable then add { label = "Undo", key = "Ctrl+Z", section = "Selection", action = "undo" } end
  end
  local hints, actions
  if app.source then
    -- Only offer commands that operate on the search results, never on a hidden selection.
    hints = { ui.refresh_hint }
    for _, hint in ipairs(app.source.provider.hints or {}) do hints[#hints + 1] = hint end
    if app.source.ready and app.source.results:current() then
      hints[#hints + 1] = { tostring(G.key_enter), app.source:open_label() }
    end
  else
    hints, actions = ui.resolve(app.hints, app), ui.resolve(app.actions, app)
  end
  for _, a in ipairs(actions or {}) do
    add { label = (ui.caption(ui.text(a.label or a[1]))), key = a.key or a[2], section = a.section or "Current view", short = a.short,
      action = a.action, alias = a.alias, run = a.run, enabled = a.enabled, reason = a.reason, icon = a.icon,
      description = a.description, checked = ui.resolve(a.checked, app) }
  end
  local toggles = app.option_strip and app.option_strip:option_hints() or {}
  for _, list in ipairs({ hints or {}, toggles }) do
    for _, hint in ipairs(list) do
      local action = hint_action(app, hint)
      if action then
        local label = (ui.caption(ui.text(hint[2])))
        if hint.needs_space then label = label + G.sep + "Needs more space" end
        add { label = label, short = hint.short, key = hint[1], section = hint.section or "Current view",
          action = action, checked = hint.checked }
      end
    end
  end
  if app.selection_value or app.source then
    local field = app:search_box() or app.focus
    local value = field and field.selected_text and field:selected_text() or app:selected_value()
    local enabled = value ~= nil and value ~= ""
    for _, hint in ipairs(selection_hints(app)) do
      add { label = hint[2], short = hint.short, key = hint[1], section = "Selection", action = hint.action,
        icon = app.icons ~= false and hint.icon or nil, enabled = enabled, reason = "Nothing selected" }
    end
  end
  if app.on_details then
    add { label = ui.details_hint[2], key = ui.details_hint[1], action = "details", section = "Current view",
      icon = app.icons ~= false and tostring(G.info) or nil }
  end
  if ui.refreshable(app) and not app.source then
    local key = app:binding("\18") == "refresh" and "Ctrl+R" or nil
    add { label = "Refresh", key = key, action = "refresh", section = "Current view" }
  end
  ui.palette_shortcuts(app, items, add)
  return items
end

-- A searchable card of the page's commands. Rows show their key so the palette teaches
-- shortcuts. Recent commands lead an empty query. opts.title names the card.
function app:palette(opts)
  opts = opts or {}
  -- Cards (the palette itself, confirmations) never open a palette of their own.
  if self.is_card or self.palette_enabled == false then return false end
  local owner = self
  local items = ui.palette_items(self)
  if #items == 0 then return false end
  owner.palette_recent = owner.palette_recent or {}
  local rank = {}
  for i, id in ipairs(owner.palette_recent) do rank[id] = i end
  local groups, known, entries, send, send_row = {}, {}, {}, nil, nil
  local function group(name)
    if not known[name] then
      known[name] = true
      groups[#groups + 1] = { id = name, title = name }
    end
  end
  if next(rank) then group("Recent") end
  for _, item in ipairs(items) do
    local enabled = item.enabled == nil or ui.resolve(item.enabled, owner)
    item.disabled = not enabled
    local keys = ui.key_label(item.key)
    if item.alias then keys = keys + G.sep + ui.key_label(item.alias) end
    local entry = {
      label = item.label, icon = item.icon, item = item, keys = keys, order = #entries + 1,
      detail = item.disabled and item.reason or keys,
      detail_style = item.disabled and "faint" or ui.shortcut_style(item.checked), style = item.disabled and "faint" or nil,
      section = rank[item.id] and "Recent" or item.section or "Current view",
    }
    group(entry.section)
    if item.action == "paste_work" then send, send_row = item, entry end
    entries[#entries + 1] = entry
  end
  table.sort(entries, function(a, b)
    if (a.section == "Recent") ~= (b.section == "Recent") then return a.section == "Recent" end
    if a.section == "Recent" then return rank[a.item.id] < rank[b.item.id] end
    return a.order < b.order
  end)
  local dialog
  local list = ui.grouped_list {
    continuous = true, group_gap = true, scrollbar = true, hide_empty_groups = true,
    items = entries, groups = groups, open_on_click = true, icons = owner.icons,
    group_of = function(entry) return entry.section end,
    id_of = function(entry) return entry.item.id end,
    search_text = function(entry)
      local item = entry.item
      return table.concat({ item.label, item.short or "", item.key or "", item.alias or "", entry.keys,
        item.section, item.topic or "", item.description or "" }, " ")
    end,
    on_open = function(_, entry)
      local item = entry.item
      if item.reference then return end
      if item.disabled then
        dialog.edit_notice = item.reason or "Not available here"
        return
      end
      owner:pop()
      for i = #owner.palette_recent, 1, -1 do
        if owner.palette_recent[i] == item.id then table.remove(owner.palette_recent, i) end
      end
      table.insert(owner.palette_recent, 1, item.id)
      owner.palette_recent[6] = nil
      -- A send may only go to the pane that this card named.
      owner.named_target = item.target
      if item.run then item.run(owner) else owner:handle(item.action) end
      owner.named_target = nil
    end,
  }
  -- The selected row already shows the shortcut. Keep the explanation brief
  -- and leave the complete text searchable even on very narrow cards.
  local description = ui.text_view{ focusable = false, render = function(text, w)
    local lines = ui.wrap_words(text, w)
    if #lines > 2 then lines = { lines[1], ui.fit_head(table.concat(lines, " ", 2), w) } end
    for i, line in ipairs(lines) do lines[i] = { { line, ui.style{ italic = true } } } end
    return lines
  end }
  local group_hint = { "Tab", "Group", action = "tab", reminder = true, navigation = true }
  local run_hint = { tostring(G.key_enter), "Run", "key", action = "open" }
  local close_hint = { "Esc", "Close", "key", action = "quit" }
  dialog = ui.app {
    body = ui.column{ list, description, gap = 1 }, card_title = opts.title or self.palette_title or "Actions", footer_divider = false,
    focus = list, search = list, show_search = true, close_hint = false, footer_lines = 1,
    hints = function()
      local entry = list:current()
      local close = list.query ~= "" and ui.clear_filter_hint or close_hint
      if entry and not entry.item.reference then return { group_hint, run_hint, close } end
      return { group_hint, close }
    end,
    on_layout = function(_, w, h)
      if send then
        -- The card is on screen before anyone looks at the panes.
        local found = ui.query(ui.send_target_query(owner.host or rex)).data
        send.target = found and found.target
        send.description = send.target and ui.send_label(owner, send.target) or nil
      end
      local entry = list:current()
      description.hidden = h < 5
      if send then
        -- Without room for the description, the row itself says who gets the text.
        local row = send_row
        local used = 4 + (row.icon and ui.width(row.icon) + 1 or 0) + ui.width(row.detail)
        row.label = description.hidden and send.target and not send.disabled
          and ui.send_label(owner, send.target, w - used) or send.label
      end
      if description.hidden then return end
      description.text = entry and (entry.item.description or entry.label) or ""
      description:prepare(w)
      description.height = 2
    end,
    on_key = function(_, key)
      if key ~= "tab" and key ~= "backtab" then return false end
      local sections = list.sections
      for i, section in ipairs(sections) do
        if list.index > section.start and list.index <= section.start + section.count then
          local step = key == "tab" and 1 or -1
          list:select(sections[(i - 1 + step) % #sections + 1].start + 1)
          return true
        end
      end
      return false
    end,
  }
  -- Measure the unfiltered list once, including group headings and gaps.
  local list_height = #list.lines
  return as_card(self, dialog, function(_, cw, h)
    local border = h >= 7 and cw >= 24
    -- Keep the frame stable while filtering and moving between groups.
    -- Search, one blank row above help, two help lines and the footer.
    local want = list_height + 5
    return cw, math.min(h - (border and 2 or 0), want), border
  end, opts, 72, "50%") and true
end

-- Reserve Alt+C for Cancel, even if the caller explicitly marked a C.
local function dialog_verb(label)
  label = label or "OK"
  local text, _, key = ui.caption(label)
  if key and key ~= "c" then return label end
  local at = text:lower():find("[a-bd-z0-9]")
  local function escape(s) return (s:gsub("&", "&&")) end
  if not at then return escape(text) end
  return escape(text:sub(1, at - 1)) .. "&" .. escape(text:sub(at))
end

function ui.dialog_buttons(cancel, verb)
  return ui.row{ height = 1, gap = 1, ui.label{ text = "" }, cancel, verb }
end

-- A prompt uses the same labelled field as an inline form. Reserve the input
-- and actions before spending rows on spacing, border and secondary text.
function app:prompt(opts)
  local owner = self
  local dialog, form, field, cancel, accept
  -- Keep validation and save errors with the field, above the buttons.
  local problem, lines
  local function invalid(text) problem = ui.display(ui.readable_error(text)) end
  local feedback = ui.rows(function()
    local rows = {}
    for i, line in ipairs(lines) do
      rows[i] = { { (i == 1 and G.alert + "" or "  ") .. line, "warning" } }
    end
    return rows
  end, { hidden = true })
  local work = opts.run and ui.operation{ on_invalid = invalid, invalidates = opts.invalidates }
  local function submit()
    if field.disabled then return end
    problem = nil
    -- opts.read(exec, value) looks the value up. The dialog waits for it, and
    -- typing or closing drops the read.
    if opts.read then
      form:clear_matches()
      return dialog:effect("accept", function(exec)
        local value, err = opts.read(exec, field.value)
        if value == nil then return invalid(err or "Check the value") end
        owner:pop()
        if opts.accepted then opts.accepted(value) end
      end)
    end
    if work then
      form:clear_matches()
      return work:start(owner, dialog, cancel, accept, field, function(progress)
        return opts.run(progress, field.value)
      end)
    end
    local value, err = field.value, nil
    if opts.validate then value, err = opts.validate(field.value) end
    if value == nil then invalid(err or "Check the value") return end
    owner:pop()
    if opts.accepted then opts.accepted(value) end
  end
  form = ui.form_field{ label = opts.label or opts.caption, help = opts.help, value = opts.value,
    placeholder = opts.placeholder, complete = opts.complete, on_submit = submit,
    on_change = function()
      problem = nil
      if dialog then dialog:cancel_named("accept") end
    end }
  field = form.input
  if field.value ~= "" then field:handle("select_all") end
  local verb = dialog_verb(opts.verb)
  cancel = ui.button{ label = "&Cancel", width = 10, on_press = function() owner:pop() end }
  accept = ui.button{ label = verb, width = ui.width((ui.caption(verb))) + 4, on_press = submit }
  local title = ui.label{ text = opts.title or "", style = "title", bold = true }
  local below = ui.label{ text = "" }
  local buttons = ui.dialog_buttons(cancel, accept)
  dialog = ui.app{
    host = owner.host, focus = field, close_hint = false, bracketed_paste = true,
    card_title = opts.title, body = ui.column{ title, form, feedback, work or ui.label{ hidden = true }, below, buttons },
    on_key = function(page, ...)
      if work and not work.hidden then return work:handle(...) end
      return form:handle(page, ...)
    end,
    on_layout = function(page, w, h)
      title.hidden, buttons.hidden = page.bordered or not opts.title or h < 3, h < 2
      local running = work and not work.hidden
      local room = h - (title.hidden and 0 or 1) - (buttons.hidden and 0 or 1) - 1
      feedback.height = math.max(0, math.min(#lines, room))
      feedback.hidden = feedback.height == 0
      below.hidden = h - feedback.height < (running and 7 or 5)
      if running then
        local extra = (title.hidden and 0 or 1) + (below.hidden and 0 or 1)
        work.height = math.min(work:rows(w), math.max(1, h - 3 - extra))
      end
    end,
  }
  return as_card(self, dialog, function(page, cw, h)
    local rows, matches = form:height_for(page)
    local minimum = work and not work.hidden and 8 or math.min(rows - matches + 2, 7) + 2
    local border = h >= minimum and cw - 4 >= cancel.width + accept.width + 1
    page.bordered = border
    local width = math.max(1, cw - (border and 4 or 0) - 2)
    lines = problem and ui.wrap_words(problem, width) or {}
    local extra = (work and work:rows(width + 2) or 0) + #lines
    return cw, math.min(h - (border and 2 or 0), rows + (border and 2 or 3) + extra), border, matches + extra
  end, opts, 64) and true
end

function app:confirm(question, accepted, opts)
  opts = opts or {}
  local owner = self
  local lines = type(question) == "table" and question or { question }
  local title, detail = lines[1] or "", {}
  for i = 2, #lines do detail[#detail + 1] = lines[i] end
  for _, line in ipairs(opts.detail or {}) do detail[#detail + 1] = line end
  local verb = dialog_verb(opts.verb)
  local cancel_button = ui.button { label = "&Cancel", width = 10, on_press = function() owner:pop() end }
  -- opts.check(exec) looks first. The action stays disabled until it returns the
  -- lines that replace the detail, or shows the reason it returns after nil.
  local checking = opts.check and { "Checking…", "muted" }
  -- opts.run(progress) works in the dialog, which then shows progress and the result.
  local dialog
  local work = opts.run and ui.operation{ invalidates = opts.invalidates, once = true }
  local verb_button
  verb_button = ui.button {
    label = verb, width = ui.width((ui.caption(verb))) + 4,
    style = opts.danger and "danger" or "accent", focus_style = opts.danger and "button_danger" or "button",
    on_press = function()
      if work then return work:start(owner, dialog, cancel_button, verb_button, nil, opts.run) end
      owner:pop()
      accepted()
    end,
  }
  local copy = ui.component({ height = 1, rows = {} }, {
    build = function(view)
      local out = ui.column{}
      for i = 1, view.height do out[i] = ui.label{ spans = view.rows[i + (view.offset or 0)] or {} } end
      return out
    end,
  })
  local gap = ui.label{ text = "" }
  dialog = ui.app {
    host = work and owner.host or nil,
    focus = cancel_button, close_hint = false, keys = opts.keys,
    on_key = function(_, key)
      if work and not work.hidden then return work:handle(key) end
      if key == "confirm" and opts.keys then
        if not verb_button.disabled then verb_button:on_press()
        elseif opts.on_too_small then owner:pop() opts.on_too_small() end
        return true
      elseif key == "cancel" or (opts.cancel_on_input and
          (key == "text" or key == "copy" or key == "paste_work" or key == "palette" or key == "insert")) then
        owner:pop()
        return true
      end
      local step = ({ up = -1, down = 1, wheel_up = -2, wheel_down = 2,
        page_up = -copy.height, page_down = copy.height })[key]
      if step then
        copy.offset = math.max(0, math.min(#copy.rows - copy.height, (copy.offset or 0) + step))
        return true
      end
    end,
    body = ui.column { copy, gap, work or ui.label{ hidden = true }, ui.dialog_buttons(cancel_button, verb_button) },
  }
  local card = as_card(self, dialog, function(_, cw, h, _, min_h)
    -- Drop the border before the buttons stop fitting side by side.
    local border = h >= (#detail > 0 and 7 or 5) and cw - 4 >= cancel_button.width + verb_button.width + 1
    local inset = border and 2 or 0
    local iw = math.max(1, cw - inset * 2)
    local icon = { G.triangle_up + "", opts.danger and "danger" or "warning" }
    local rows = {}
    -- Never truncate a confirmation question. When it wraps, continue the
    -- remaining lines in the scrollable body, including after a resize.
    dialog.card_title, dialog.card_icon = nil, nil
    local room = border and cw - 8 or iw - 2
    for i, part in ipairs(ui.wrap_words(ui.text(title), math.max(1, room))) do
      if border and i == 1 then dialog.card_title, dialog.card_icon = part, icon
      else rows[#rows + 1] = { not border and (i == 1 and icon or "  ") or "", { part, "title" } } end
    end
    local body = {}
    for _, line in ipairs(detail) do
      if type(line) == "table" then body[#body + 1] = line
      else
        local text = ui.text(line)
        -- Keep a line that fits exactly as written, including aligned spacing.
        local parts = ui.width(text) <= iw and { text } or ui.wrap_words(text, iw)
        for _, part in ipairs(parts) do body[#body + 1] = { { part, "muted" } } end
      end
    end
    if checking then
      for _, part in ipairs(ui.wrap_words(checking[1], iw)) do body[#body + 1] = { { part, checking[2] } } end
    end
    if not border and #body > 0 then rows[#rows + 1] = {} end
    for _, row in ipairs(body) do rows[#rows + 1] = row end
    gap.hidden = #rows == 0 or h < (#body > 0 and 5 or 3)
    local running = work and not work.hidden
    local actions = gap.hidden and 1 or 2
    if running then
      -- One row of the question stays, and progress gets the others it needs.
      work.height = math.max(1, math.min(work:rows(iw), h - inset - actions - 1))
      actions = actions + work.height
    end
    copy.rows, copy.height = rows, math.max(1, math.min(math.max(#rows, min_h - inset - actions), h - inset - actions))
    copy.offset = math.max(0, math.min(copy.offset or 0, #rows - copy.height))
    verb_button.disabled = running or checking ~= nil or h < 2 or iw < cancel_button.width + verb_button.width + 1
    if verb_button.disabled then dialog.focus = cancel_button end
    return cw, copy.height + actions, border
  end, opts, 60)
  if checking then
    ui.check_first(dialog, opts.check, function(checked, reason)
      if checked then detail, checking = checked, nil else checking = { reason, "warning" } end
    end)
  end
  return card
end
