local ui = ...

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
  ["OP"] = "help",
  ["[P"] = "help",
  ["[11~"] = "help",
  ["[57364u"] = "help",
}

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

function ui.edit_key(widget, raw)
  if not widget or widget.disabled or type(widget.selection) ~= "function" then return end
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
local function layout(node, boxes, x, y, w, h)
  if w < 1 or h < 1 then return end
  if not node.axis then
    boxes[#boxes + 1] = { node = node, x = x, y = y, w = w, h = h }
    return
  end
  local horizontal = node.axis == "width"
  local space = horizontal and w or h
  local gap, fixed, weight, children = node.gap or 0, 0, 0, {}
  for _, child in ipairs(node) do
    if not ui.resolve(child.hidden, child) then
      children[#children + 1] = child
      local n = child[node.axis]
      assert(n or (child.weight or 1) > 0, "A layout weight must be positive")
      if n then
        fixed = fixed + n
      else
        weight = weight + (child.weight or 1)
      end
    end
  end
  local free = math.max(0, space - fixed - gap * (#children - 1))
  for _, child in ipairs(children) do
    local size = child[node.axis]
    if not size then
      local share = child.weight or 1
      size = math.floor(free * share / weight)
      free, weight = free - size, weight - share
    end
    size = math.min(space, size)
    layout(child, boxes, x, y, horizontal and size or w, horizontal and h or size)
    if horizontal then
      x = x + size + gap
    else
      y = y + size + gap
    end
    space = space - size - gap
    if space <= 0 then break end
  end
end

local app = {}
local function draw_body(self, frame, w, h, top, header_width)
  local boxes, positions = {}, {}
  local cursor_row, cursor_col
  if not ui.resolve(self.body.hidden, self.body) then layout(self.body, boxes, 1, top, w, h) end
  self.focus_order, self.boxes = {}, boxes
  local found = false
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
    local lines, row, col = box.node:draw(box.w, box.h, focused, box.y == 1 and header_width or nil)
    if focused and row and col then
      cursor_row, cursor_col = box.y + row - 1, box.x + col - 1
    end
    for i = 1, box.h do
      local row = box.y + i - 1
      local gap = box.x - (positions[row] or 1)
      frame[row] = (frame[row] or "") .. string.rep(" ", gap) .. (lines[i] or string.rep(" ", box.w))
      positions[row] = box.x + box.w
    end
  end
  return cursor_row, cursor_col
end

-- A nested page owns its actions and focus until dismissed.
function app:push(page)
  self.pages[#self.pages + 1] = page
  return page
end

function app:pop() return table.remove(self.pages) end

-- Rex exposes a high-resolution elapsed clock. Finish the current pass after
-- short reads, and keep sweeping if the refresh spans more than one pass.
local sweep_seconds = 0.65
function app:pulse()
  self.pulse_start = os.clock()
  if self.repaint then self:repaint() end
end

function app:animate(frame, now)
  if not self.pulse_start then return false end
  local phase = (now - self.pulse_start) / sweep_seconds
  if phase >= 1 and not self.refreshing then self.pulse_start = nil end
  local row = self.divider_row
  if not row or self.help_top then return false end
  local line = ui.divider(self.width, self.pulse_start and phase % 1)
  if frame[row] == line then return false end
  frame[row] = line
  return true
end

function app:refresh(reason)
  if not self.on_refresh then return false end
  self.refreshing = true
  self:pulse()
  local ok, err = pcall(self.on_refresh, self, reason or "manual")
  self.refreshing = nil
  if not ok then error(err, 0) end
  return true
end

-- Repaint between bounded waits without rerunning a layout or data callback.
-- The job retains the original command timeout and owns the sole execution.
function app:exec(argv, options)
  if not self.refreshing or not self.repaint or type(rex.exec) ~= "table" or not rex.exec.start then
    return rex.exec(argv, options)
  end
  self:repaint()
  local job, err = rex.exec.start(argv, options)
  if not job then return nil, err end
  while true do
    local result, failure = job:wait(0.065)
    if result or failure ~= "timeout" then return result, failure end
    if not job:running() then return job:wait() end
    self:repaint()
  end
end

function app:search_box()
  if self.help_top then return self.guide_field end
  local view = ui.resolve(self.search, self)
  if view and not view.cell_editor then return ui.search_field(view), view end
end

function app:frame(w, h)
  local page = self.pages[#self.pages]
  if page then return page:frame(w, h) end
  local frame = {}
  self.divider_row, self.search_x = nil, nil
  if w < 1 or h < 1 then return frame end
  self.width, self.height = w, h
  if self.before_frame then self:before_frame(w, h) end
  if self.help_top then return ui.help_frame(self, w, h) end
  local counter = self.counter == true and self.body:counter(w) or ui.text(ui.resolve(self.counter, self))
  local message = self.edit_notice or ui.resolve(self.message, self)
  local hints = ui.resolve(self.hints, self)
  local field, view = self:search_box()
  if field then
    local empty = view.current and not view:current()
    hints = ui.search_hints(hints or {}, field.value ~= "", empty)
  end
  if self.selection_value and not message then
    local focus = field or self.focus
    local selected = focus and type(focus.selection) == "function" and focus:selection()
    local value = selected or self:selection_value()
    if value and value ~= "" then hints = ui.selection_hints(hints or {}, w) end
  end
  -- Keep a filtered row in place while its cell owns the keyboard and caret.
  local editing = self.focus and self.focus.cell_editor
  if editing then field = self.focus.search_field end
  local searching = field and field.value ~= ""
  local footer = {}
  if h > 1 and (hints or message or counter ~= "") then
    footer = ui.footer(w, {
      hints = hints or {}, help = self.shortcuts ~= nil, count_width = ui.width(counter), message = message,
      wrap = h >= 4, fit_message = self.fit_message,
    })
  end
  local divider = #footer > 0 and h - #footer >= 3
  local height = h - #footer - (divider and 1 or 0)
  local header = self.body.axis == "height" and self.body[1] or self.body
  local inline = searching and header.search_header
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
  if self.counter == true then counter = self.body:counter() end
  ui.place_footer(frame, h, w, footer, counter, divider)
  self.divider_row = divider and h - #footer or nil
  if self.pulse_start then self:animate(frame, os.clock()) end
  return frame, row, col
end

-- Only an entity hit calls the returned function, after selecting its row.
-- The app owns the pair so another widget or an intervening action cancels it.
-- Standalone widgets use the same dispatcher with themselves as the owner.
function ui.item_click(owner, key)
  if not key or key == "idle" or key == "release" then return end
  local previous = owner.last_click
  owner.last_click = nil
  if key ~= "click" then return end
  local now = os.clock()
  return function(view, id)
    local double = previous and previous.view == view and previous.id == id and now - previous.time <= 0.4
    -- Single-click views have already opened the item on the first press.
    if (double and not view.open_on_click) or (not double and view.open_on_click) then
      owner:handle(owner.binding and owner:binding("\r") or "open")
    end
    if not double then owner.last_click = { view = view, id = id, time = now } end
    return true
  end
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
  local field = self:search_box()
  if key == "click" then self.search_drag = nil end
  if field and self.search_x and ((key == "click" and y == 1 and x >= self.search_x)
    or (key == "drag" and self.search_drag == field)) then
    self.grab, self.search_drag = nil, field
    return field:handle(key, 1, x - self.search_x + 1)
  end
  if key == "release" then self.search_drag = nil end
  -- Keep motion and release with the editor that received the press, even
  -- over a neighboring button or list. Never replay a drag as a new click.
  if key == "drag" or key == "release" then
    local grab = self.grab
    if key == "release" then self.grab = nil end
    if not grab or self.focus ~= grab.node or self.help_top then return false end
    if grab.y == y and grab.x == x then return false end
    grab.y, grab.x = y, x
    for _, box in ipairs(self.boxes) do
      if box.node == grab.node then
        return box.node:handle("drag", y - box.y + 1, x - box.x + 1)
      end
    end
    return false
  end
  if key and key ~= "idle" then self.grab, self.edit_notice = nil, nil end
  if ui.search_input(field, key, y, x) then return true end
  local focus = field or self.focus
  if (key == "copy" or key == "cut") and focus and type(focus.selection) == "function"
    and focus:selection() then
    local ok, err = focus:handle(key)
    self.edit_notice = ok and (key == "copy" and "Copied" or "Cut") or err
    return true
  end
  if self.help_top then
    if key ~= "close" then return ui.help_key(self, key, y, x) end
    ui.help_key(self, "quit")
  end
  if key == "help" and self.shortcuts then
    self.help_top = 1
    self.guide_shortcuts = field and ui.search_shortcuts(self.shortcuts) or self.shortcuts
    if self.selection_value then self.guide_shortcuts = ui.selection_shortcuts(self.guide_shortcuts) end
    self.guide_field = ui.field {
      on_change = function() self.help_top = 1 end,
    }
    return true
  end
  if self.on_key and self:on_key(key, y, x) then return true end
  if self.selection_value and (key == "copy" or key == "paste_work") then
    ui.copy_selection(self, focus, key == "paste_work")
    return true
  end
  if key == "refresh" and self:refresh() then return true end
  if key == "quit" or key == "close" then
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
  if key == "click" or key == "wheel_up" or key == "wheel_down" then
    for _, box in ipairs(self.boxes) do
      if y and x and y >= box.y and y < box.y + box.h and x >= box.x and x < box.x + box.w then
        local target = box.node
        if not target.focusable or target.disabled then return false end
        if key == "click" then self.focus = target end
        local draggable = key == "click" and target.draggable
        local handled = target:handle(key, y - box.y + 1, x - box.x + 1, click)
        if handled and draggable then
          self.grab = { node = target, y = y, x = x }
        end
        return true
      end
    end
    return false
  end
  return self.focus and not self.focus.disabled and self.focus:handle(key, y, x)
end

function app:binding(raw)
  local field = self:search_box()
  local action = self.keys and self.keys[raw]
  if field then
    if raw == " " and field.value == "" and not self.help_top then return action end
    if #raw == 1 and raw:byte() >= 32 and raw:byte() < 127 then return nil end
    if self.help_top and action == "close" then return "close" end
    if field.value ~= "" then
      local edit = ui.edit_key(field, raw)
      if edit then return edit end
    end
  end
  if self.help_top then return defaults[raw] end
  if self.selection_value then
    if raw == "\3" or raw == "[99;5u" then return "copy" end
    if raw == "\22" or raw == "[118;5u" then return "paste_work" end
  end
  return ui.edit_key(self.focus, raw) or action or defaults[raw]
end

function app:run(status)
  status = status or { id = "view", app = "rex-ui" }
  local keys = setmetatable({}, {
    __index = function(_, raw)
      local page = self
      while #page.pages > 0 do page = page.pages[#page.pages] end
      return page:binding(raw)
    end,
  })
  local options = { idle = "idle", text = "utf8", kitty_keys = self.kitty_keys ~= false,
    bracketed_paste = self.bracketed_paste }
  local read = ui.input(keys, options)
  ui.full_screen(status, options, function()
    local drawn, w, h, checked, dirty = {}, 80, 24, nil, true
    local frame, row, col
    local function repaint(page)
      if frame and page:animate(frame, os.clock()) then ui.render(frame, drawn, h, row, col) end
    end
    while not self.closed do
      local page = self
      while #page.pages > 0 do page = page.pages[#page.pages] end
      local now = os.time()
      if now ~= checked then
        checked = now
        local size = rex.block.call("com.superlogical.terminal", "size")
        if size and size.columns > 0 and size.rows > 0 and (size.columns ~= w or size.rows ~= h) then
          w, h, drawn, dirty, frame = size.columns, size.rows, {}, true, nil
        end
        if page.on_tick and page:on_tick(now) then dirty = true end
      end
      if dirty then
        frame, row, col = self:frame(w, h)
        ui.render(frame, drawn, h, row, col)
      elseif page.pulse_start then
        repaint(page)
      end
      page.repaint = repaint
      dirty = self:handle(read())
      if page.closed or #page.pages > 0 then page.repaint = nil end
    end
  end)
end

function ui.app(opts)
  assert(opts.body, "An app needs a body")
  if opts.selection_value then opts.shortcuts = opts.shortcuts or {} end
  if opts.search or opts.shortcuts then opts.bracketed_paste = true end
  opts.boxes, opts.focus_order, opts.pages = {}, {}, {}
  return ui.widget(opts, app)
end

function app:confirm(question, accepted)
  local function cancel() self:pop() end
  local cancel_button = ui.button { label = "Cancel", on_press = cancel }
  local function accept()
    self:pop()
    accepted()
  end
  return self:push(ui.app {
    focus = cancel_button,
    body = ui.column {
      ui.label { text = "Confirm", style = "warning" },
      ui.rule(),
      ui.text_view { text = question, focus_style = "accent" },
      ui.row { height = 1, cancel_button, ui.button { label = "OK", on_press = accept } },
    },
    hints = { { "Tab", "Choose", "accent" }, { "↵", "Select", "success" }, { "Esc", "Cancel", "danger" } },
  })
end
