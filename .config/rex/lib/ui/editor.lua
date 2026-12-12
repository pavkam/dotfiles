local ui = ...
local editor = { focusable = true, draggable = true }

-- Positions are byte offsets between characters. Soft wraps are display-only.
local function next_char(value, pos)
  if value:sub(pos + 1, pos + 2) == "\r\n" then return "\r\n" end
  return value:match("^" .. ui.utf8_char, pos + 1) or value:sub(pos + 1, pos + 1)
end

local function previous(value, pos)
  if pos >= 2 and value:sub(pos - 1, pos) == "\r\n" then return pos - 2 end
  while pos > 0 and value:byte(pos) >= 128 and value:byte(pos) < 192 do pos = pos - 1 end
  return math.max(0, pos - 1)
end

local function visible(text, width)
  return (text:gsub("\t", string.rep(" ", math.min(width, 4))))
end

function editor:set(text, cursor)
  self.value = self.single_line and ui.text(text) or text or ""
  self.cursor, self.anchor = cursor or (self.single_line and #self.value or 0), nil
  self.top, self.goal, self.rows, self.history = 1, nil, nil, {}
  self.view_start = nil
  self.newline = self.value:match("\r\n") or "\n"
end

function editor:selection()
  local a, b = self.anchor, self.cursor
  if not a or a == b then return end
  return math.min(a, b), math.max(a, b)
end

function editor:selected_text()
  local first, last = self:selection()
  if first then return self.value:sub(first + 1, last) end
end

local function replace(self, first, last, inserted)
  if first == last and inserted == "" then return false end
  local value = self.value
  local changed = value:sub(1, first) .. inserted .. value:sub(last + 1)
  if self.accept and not self:accept(changed) then return false end
  if changed == value then
    self.cursor, self.anchor = first + #inserted, nil
    return true
  end
  local history = self.history
  history[#history + 1] = {
    start = first, size = #inserted, removed = value:sub(first + 1, last), cursor = self.cursor, anchor = self.anchor,
  }
  if #history > 100 then table.remove(history, 1) end
  self.value, self.cursor, self.rows, self.anchor = changed, first + #inserted, nil, nil
  self.view_start = nil
  if self.on_change then self:on_change(self.value) end
  return true
end

function editor:prepare(w)
  if self.rows and self.width == w then return end
  self.width, self.room = w, math.max(1, w - 1)
  local rows, start, cells, line = {}, 0, 0, 1
  local wrap_at, wrap_cells
  local function finish(stop, soft)
    rows[#rows + 1] = { start = start, stop = stop, line = line, soft = soft }
    start, cells = stop, 0
    wrap_at = nil
  end
  local pos = 0
  while pos < #self.value do
    local byte = self.value:byte(pos + 1)
    if byte == 10 or byte == 13 then
      finish(pos)
      pos = pos + #next_char(self.value, pos)
      start, line = pos, line + 1
    else
      local size, width = 1, 1
      if byte == 9 then
        width = math.min(self.room, 4)
      elseif byte >= 128 then
        local char = next_char(self.value, pos)
        size, width = #char, ui.width(char)
      end
      if cells + width > self.room and wrap_at then
        -- Carry the partial word onto the next display row. Keep every byte
        -- in the buffer, including the whitespace preceding the word.
        local trailing = cells - wrap_cells
        finish(wrap_at, true)
        cells = trailing
      end
      if cells > 0 and cells + width > self.room then finish(pos, true) end
      cells, pos = cells + width, pos + size
      if self.word_wrap and (byte == 32 or byte == 9) then wrap_at, wrap_cells = pos, cells end
    end
  end
  finish(pos)
  self.rows = rows
end

local function locate(self)
  local low, high = 1, #self.rows
  while low < high do
    local mid = math.ceil((low + high) / 2)
    if self.rows[mid].start <= self.cursor then low = mid else high = mid - 1 end
  end
  return low
end

local function column(self, row)
  return ui.width(visible(self.value:sub(row.start + 1, self.cursor), self.room))
end

local function at_column(self, row, x, dragging)
  local pos = row.start
  while pos < row.stop do
    local char = next_char(self.value, pos)
    x = x - ui.width(visible(char, self.room))
    if x < 0 or (row.soft and not dragging and pos + #char == row.stop) then break end
    pos = pos + #char
  end
  return pos
end

function editor:at_first_row()
  self:prepare(self.width or 80)
  return locate(self) == 1
end

function editor:counter(w, offset)
  self:prepare(w or self.width or 80)
  local row = self.rows[locate(self)]
  return (row.line + (offset or 0)) .. ":" .. (column(self, row) + 1)
end

-- Split only at selection boundaries. The terminal draws the actual caret.
-- The extra cell at a selected hard line break makes blank lines visible.
local function draw_text(self, parts, start, stop, newline)
  local first, last = self:selection()
  local function emit(a, b, style)
    if a < b then
      local text = self.value:sub(a + 1, b)
      parts[#parts + 1] = { self.single_line and text or visible(text, self.room), style }
    end
  end
  local function span(a, b, style)
    local runs = self.style_runs
    if not runs or style or a >= b then return emit(a, b, style) end
    -- Locate only the spans on this display row, even far into a large patch.
    local low, high = 1, #runs
    while low <= high do
      local mid = math.floor((low + high) / 2)
      if runs[mid].stop <= a then low = mid + 1 else high = mid - 1 end
    end
    for i = low, #runs do
      local run = runs[i]
      if run.start >= b then break end
      emit(a, run.start)
      emit(math.max(a, run.start), math.min(b, run.stop), run.style)
      a = math.min(b, run.stop)
    end
    emit(a, b)
  end
  if first and last > start and first < stop then
    span(start, first)
    span(math.max(start, first), math.min(stop, last), "text_selection")
    span(last, stop)
  else
    span(start, stop)
  end
  if newline and first and first <= stop and last > stop then
    parts[#parts + 1] = { " ", "text_selection" }
  end
end

local function draw_field(self, w, _, focus, align)
  local prefix = ui.fit_head(ui.text(self.prefix), math.max(0, w - 1))
  self.prefix_cells = ui.width(prefix)
  local parts = { { prefix, focus and "focus" or "muted" } }
  local start = 0
  local caret
  self.skipped = 0
  if focus and not self.disabled then
    local before = self.value:sub(1, self.cursor)
    local char = next_char(self.value, self.cursor)
    local room = w - self.prefix_cells - math.max(1, ui.width(char))
    if self.cursor + #char < #self.value and room > 1 then room = room - 1 end
    -- Keep the same text under the pointer when pressing in a scrolled field.
    local old = self.view_width == w and self.view_start or 0
    if old > 0 and old <= self.cursor and 1 + ui.width(before:sub(old + 1)) <= room then
      start = old
    elseif ui.width(before) > room then
      local tail = ui.fit_tail(before, room)
      start = #before - #tail:sub(#"…" + 1)
    end
    local marker = start > 0 and room > 0
    if marker then parts[#parts + 1] = { "…", "muted" } end
    self.skipped = ui.width(before:sub(1, start)) - (marker and 1 or 0)
    if not self:selection() then caret = self.prefix_cells + ui.width(before) - self.skipped + 1 end
  end
  self.view_start, self.view_width = start, w
  draw_text(self, parts, start, #self.value)
  if self.value == "" then parts[#parts + 1] = { self.placeholder, "muted" } end
  -- Mouse hit testing and the caret share the rendered text's left padding.
  if align == "center" or align == "right" then
    local pad = ui.align_offset(align, w - ui.measure(parts))
    self.prefix_cells = self.prefix_cells + pad
    if caret then caret = caret + pad end
  end
  local line = ui.line(w, parts, { align = align, style = self.disabled and "muted" or self.style or "text" })
  return { line }, caret and 1, caret
end

function editor:draw(w, h, focus)
  self:prepare(w)
  local current = locate(self)
  local lines, hits = {}, {}
  local cursor_row, cursor_col
  self.hits = hits
  local function draw_row(i)
    local row = self.rows[i]
    local style = self.title_line and row.line == 1 and "focus" or self.style
    local parts = {}
    draw_text(self, parts, row.start, row.stop, not row.soft)
    lines[#lines + 1] = ui.line(w, parts, { style = style })
    hits[#lines] = i
    if focus and i == current and not self:selection() then
      cursor_row, cursor_col = #lines, math.min(w, column(self, row) + 1)
    end
  end

  -- Keep the title above the scrolling body whenever it fits.
  local pinned = 0
  if self.title_line and h >= 3 then
    while self.rows[pinned + 1] and self.rows[pinned + 1].line == 1 do pinned = pinned + 1 end
    if pinned <= h - 2 then
      for i = 1, pinned do draw_row(i) end
      lines[#lines + 1] = ui.line(w, { string.rep("─", w) }, { style = "divider" })
      if pinned == #self.rows and self.body_hint then
        lines[#lines + 1] = ui.line(w, { { self.body_hint, "muted" } })
        return lines, cursor_row, cursor_col
      end
    else
      pinned = 0
    end
  end
  self.page = h - #lines
  self.top = pinned + ui.viewport(self.top - pinned, current - pinned, #self.rows - pinned, self.page, not self.free_scroll)
  for i = self.top, math.min(#self.rows, self.top + self.page - 1) do draw_row(i) end
  return lines, cursor_row, cursor_col
end

-- Only write to the clipboard on explicit copy/cut. Send the text on stdin.
function ui.copy_text(text, host)
  host = host or rex
  if ui.remote then
    -- Rex forwards terminal clipboard writes to the attached client.
    local encoded, err = host.exec({ "base64" }, { stdin = text, timeout = 3 })
    if not encoded or not encoded.ok then return false, err or "Cannot encode clipboard text" end
    io.write("\27]52;c;" .. encoded.stdout:gsub("%s", "") .. "\7")
    io.flush()
    return true
  end
  local result, err = host.exec({ "sh", "-c", [[
    if command -v pbcopy >/dev/null; then exec pbcopy
    elif [ -n "$WAYLAND_DISPLAY" ] && command -v wl-copy >/dev/null; then exec wl-copy
    elif command -v xclip >/dev/null; then exec xclip -selection clipboard
    else exec xsel --clipboard --input; fi
  ]] }, { stdin = text, timeout = 3 })
  if result and result.ok then return true end
  return false, err or "Cannot copy selection"
end

-- Shared help keeps selection shortcuts consistent across all editable views.
function ui.edit_shortcuts(shortcuts)
  local bindings = {
    { section = "Text selection" },
    { "Drag", "Select text with the mouse" },
    { "Shift+arrows", "Extend or shrink the selection" },
    { "Shift+Home/End", "Select to the start or end of a line" },
    { "Alt+Shift+←/→", "Select by word" },
    { "Ctrl+A", "Select all text" },
    { "Ctrl+C / Ctrl+X", "Copy or cut the selection" },
    { "⌫ / Del", "Delete selected text, or type to replace it" },
    { "Ctrl+Z", "Undo the last edit and restore its selection" },
  }
  for _, binding in ipairs(bindings) do shortcuts[#shortcuts + 1] = binding end
  return shortcuts
end

local function word_boundary(value, pos, left)
  -- Stop at punctuation as well as whitespace so URLs can be edited by component.
  local kind
  while (left and pos > 0) or (not left and pos < #value) do
    local start = left and previous(value, pos) or pos
    local char = next_char(value, start)
    local group = char:match("^%s") and "space" or (char:match("^%p") and char ~= "_" and "punct" or "word")
    if kind and kind ~= group then break end
    if group ~= "space" then kind = group end
    pos = left and start or start + #char
  end
  return pos
end

local function move(self, key, data, x, goal)
  local pos, value = self.cursor, self.value
  if key == "left" then return previous(value, pos) end
  if key == "right" then return pos + #next_char(value, pos) end
  if key == "word_left" or key == "word_right" then return word_boundary(value, pos, key == "word_left") end
  if key == "document_start" then return 0 end
  if key == "document_end" then return #value end
  if self.single_line then
    if key == "first" or key == "up" or key == "page_up" then return 0 end
    if key == "last" or key == "down" or key == "page_down" then return #value end
    if key == "click" or key == "drag" then
      local col = x - 1 - self.prefix_cells + self.skipped
      local offset = 0
      for char in value:gmatch(ui.utf8_char) do
        col = col - ui.width(char)
        if col < 0 then break end
        offset = offset + #char
      end
      return offset
    end
    return
  end
  self:prepare(self.width or 80)
  local i = locate(self)
  local row = self.rows[i]
  if key == "click" or key == "drag" then
    local hit = self.hits[data]
    if key == "drag" and not hit then
      if data < 1 then
        if self.top == 1 then return 0 end
        hit = self.top - 1
      elseif data > #self.hits then
        local bottom = self.hits[#self.hits]
        if not bottom or bottom == #self.rows then return #value end
        hit = bottom + 1
      end
    end
    if hit then return at_column(self, self.rows[hit], x - 1, key == "drag") end
  elseif key == "first" then
    return row.start
  elseif key == "last" then
    return row.soft and previous(value, row.stop) or row.stop
  else
    local target = ui.navigate(i, #self.rows, key, self.page)
    if not target then return end
    if target == i and (key == "up" or key == "page_up") then return 0 end
    if target == i and (key == "down" or key == "page_down") then return #value end
    self.goal = goal or column(self, row)
    return at_column(self, self.rows[target], self.goal)
  end
end

function editor:handle(key, data, x)
  if self.disabled or not key or key == "idle" then return false end
  local pos, value, goal = self.cursor, self.value, self.goal
  local a, b = self:selection()
  local first, last = a or pos, b or pos
  self.goal = nil
  if key == "select_all" then
    self.anchor, self.cursor = 0, #value
  elseif key == "copy" or key == "cut" then
    if not a then return false end
    local text = self:selected_text()
    local ok, err
    if self.on_copy then ok, err = self:on_copy(text) else ok, err = ui.copy_text(text) end
    if not ok then return false, err or "Cannot copy selection" end
    if key == "cut" then return replace(self, a, b, "") end
  elseif key == "text" or key == "insert" then
    if self.single_line then data = ui.text((data:gsub("[\r\n\t]+", " "))) end
    if data == "" then return false end
    return replace(self, first, last, data)
  elseif key == "open" and self.single_line then
    if not self.on_submit then return false end
    self:on_submit(value)
  elseif key == "open" or (key == "tab" and not self.single_line) then
    return replace(self, first, last, key == "open" and self.newline or "\t")
  elseif key == "clear" and self.single_line then
    return replace(self, 0, #value, "")
  elseif key == "backspace" then
    return replace(self, a or previous(value, pos), last, "")
  elseif key == "delete" then
    return replace(self, first, b or pos + #next_char(value, pos), "")
  elseif key == "undo" then
    local edit = table.remove(self.history)
    if not edit then return false end
    self.value = value:sub(1, edit.start) .. edit.removed .. value:sub(edit.start + edit.size + 1)
    self.cursor, self.rows, self.anchor = edit.cursor, nil, edit.anchor
    self.view_start = nil
    if self.on_change then self:on_change(self.value) end
  elseif key == "click" and self.title_line and self.rows[#self.rows].line == 1 and data > #self.rows + 1 then
    return replace(self, #value, #value, self.newline)
  elseif a and (key == "left" or key == "right") then
    self.cursor, self.anchor = key == "left" and a or b, nil
  else
    local shift = key:match("^select_(.+)$")
    local dest = move(self, shift or key, data, x, goal)
    if not dest then return false end
    self.anchor = (shift or key == "drag") and (self.anchor or pos) or nil
    self.cursor = dest
  end
  return true
end

function ui.field(opts)
  local widget = ui.widget(opts or {}, editor)
  widget.single_line, widget.height, widget.draw = true, widget.height or 1, draw_field
  widget:set(widget.value)
  return widget
end

function ui.editor(opts)
  local widget = ui.widget(opts or {}, editor)
  widget:set(widget.value, widget.cursor)
  return widget
end

-- A read-only document of paragraphs, each a string or a list of styled spans.
-- Selection offsets refer to the underlying text across styling and soft wraps.
local rich = setmetatable({}, { __index = editor })
function rich:set_content(paragraphs)
  local chunks, runs, pos = {}, {}, 0
  for i, paragraph in ipairs(paragraphs) do
    if i > 1 then chunks[#chunks + 1], pos = "\n", pos + 1 end
    for _, span in ipairs(type(paragraph) == "string" and { paragraph } or paragraph) do
      local text, style = span, nil
      if type(span) == "table" then text, style = span[1], span[2] end
      chunks[#chunks + 1] = text
      if style and #text > 0 then
        runs[#runs + 1] = { start = pos, stop = pos + #text, style = style }
      end
      pos = pos + #text
    end
  end
  local text = table.concat(chunks)
  if self.value ~= text then
    self:set(text)
    self.free_scroll, self.show_caret = false, false
  end
  self.style_runs = runs
end

function rich:draw(w, h, focus)
  return editor.draw(self, w, h, focus and self.show_caret)
end

function rich:counter(w)
  self:prepare(w or self.width or 80)
  return self.top .. "/" .. #self.rows
end

local scroll = { wheel_up = true, wheel_down = true, page_up = true, page_down = true }
local mutations = { cut = true, text = true, insert = true, open = true, tab = true,
  clear = true, backspace = true, delete = true, undo = true }
function rich:handle(key, data, x)
  if not key or key == "idle" or self.disabled or mutations[key] then return false end
  self:prepare(self.width or 80)
  if scroll[key] then
    self.top = ui.viewport(ui.navigate(self.top, #self.rows, key, self.page), 1, #self.rows, self.page, false)
    self.free_scroll = true
    return true
  end
  if self.free_scroll and not self:selection() and key ~= "copy" then
    local row = locate(self)
    if row < self.top or row >= self.top + self.page then self.cursor = self.rows[self.top].start end
  end
  local handled, err = editor.handle(self, key, data, x)
  if handled and key ~= "copy" then self.free_scroll, self.show_caret = false, true end
  return handled, err
end

function ui.rich_text(opts)
  local view = ui.widget(opts or {}, rich)
  view.page = 1
  view:set_content(view.paragraphs or {})
  return view
end
