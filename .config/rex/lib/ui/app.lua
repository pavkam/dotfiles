local ui = ...

local defaults = {
  ["\3"] = "quit",
  ["\17"] = "quit",
  ["[99;5u"] = "quit",
  ["[113;5u"] = "quit",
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
local function draw_body(self, frame, w, h)
  local boxes, positions = {}, {}
  local cursor_row, cursor_col
  if not ui.resolve(self.body.hidden, self.body) then layout(self.body, boxes, 1, 1, w, h) end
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
    local lines, row, col = box.node:draw(box.w, box.h, focused)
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

function app:frame(w, h)
  local page = self.pages[#self.pages]
  if page then return page:frame(w, h) end
  local frame = {}
  if w < 1 or h < 1 then return frame end
  self.width, self.height = w, h
  if self.before_frame then self:before_frame(w, h) end
  if self.help_top then return ui.help_frame(self, w, h) end
  local counter = self.counter == true and self.body:counter(w) or ui.text(ui.resolve(self.counter, self))
  local message = self.edit_notice or ui.resolve(self.message, self)
  local hints = ui.resolve(self.hints, self)
  local footer = {}
  if h > 1 and (hints or message or counter ~= "") then
    footer = ui.footer(w, {
      hints = hints or {}, help = self.shortcuts ~= nil, count_width = ui.width(counter), message = message,
      wrap = h >= 4, fit_message = self.fit_message,
    })
  end
  local divider = #footer > 0 and h - #footer >= 3
  local height = h - #footer - (divider and 1 or 0)
  if self.on_layout then self:on_layout(w, height) end
  local row, col = draw_body(self, frame, w, height)
  if self.counter == true then counter = self.body:counter() end
  ui.place_footer(frame, h, w, footer, counter, divider)
  return frame, row, col
end

function app:handle(key, y, x)
  local page = self.pages[#self.pages]
  if page then
    local changed = page:handle(key, y, x)
    if page.closed and self.pages[#self.pages] == page then
      self:pop()
      return true
    end
    return changed
  end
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
  if key and key ~= "idle" then self.grab = nil end
  if self.help_top then
    if key ~= "close" then return ui.help_key(self, key, y, x) end
    ui.help_key(self, "quit")
  end
  if key and key ~= "idle" then self.edit_notice = nil end
  local focus = self.focus
  if (key == "copy" or key == "cut") and focus and type(focus.selection) == "function"
    and focus:selection() then
    local ok, err = focus:handle(key)
    self.edit_notice = ok and (key == "copy" and "Copied" or "Cut") or err
    return true
  end
  if key == "help" and self.shortcuts then
    self.help_top = 1
    return true
  end
  if self.on_key and self:on_key(key, y, x) then return true end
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
        local handled = target:handle(key, y - box.y + 1, x - box.x + 1)
        if handled and key == "click" and target.draggable then
          self.grab = { node = target, y = y, x = x }
        end
        return true
      end
    end
    return false
  end
  return self.focus and not self.focus.disabled and self.focus:handle(key, y, x)
end

function app:run(status)
  status = status or { id = "view", app = "rex-ui" }
  local keys = setmetatable({}, {
    __index = function(_, raw)
      local page = self
      while #page.pages > 0 do page = page.pages[#page.pages] end
      local action = page.keys and page.keys[raw]
      if page.help_query and action ~= "close" then return defaults[raw] end
      if not page.help_top then
        local edit = ui.edit_key(page.focus, raw)
        if edit then return edit end
      end
      return action or defaults[raw]
    end,
  })
  local options = { idle = "idle", text = "utf8", kitty_keys = self.kitty_keys ~= false,
    bracketed_paste = self.bracketed_paste }
  local read = ui.input(keys, options)
  ui.full_screen(status, options, function()
    local drawn, w, h, checked, dirty = {}, 80, 24, nil, true
    while not self.closed do
      local now = os.time()
      if now ~= checked then
        checked = now
        local size = rex.block.call("com.superlogical.terminal", "size")
        if size and size.columns > 0 and size.rows > 0 and (size.columns ~= w or size.rows ~= h) then
          w, h, drawn, dirty = size.columns, size.rows, {}, true
        end
        local page = self
        while #page.pages > 0 do page = page.pages[#page.pages] end
        if page.on_tick and page:on_tick(now) then dirty = true end
      end
      if dirty then
        local frame, row, col = self:frame(w, h)
        ui.render(frame, drawn, h, row, col)
      end
      dirty = self:handle(read())
    end
  end)
end

function ui.app(opts)
  assert(opts.body, "An app needs a body")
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
