local ui = ...
local G = ui.glyphs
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
  self.touched = (self.touched or 0) + 1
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
  if self.single_line and inserted ~= "" then
    inserted = ui.text((inserted:gsub("[\r\n\t]+", " ")))
    if inserted == "" then return false end
  end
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

-- Replacing a suggestion is one edit. Undo restores the original cursor and selection.
function editor:replace_value(text)
  return replace(self, 0, #self.value, text)
end

function editor:prepare(w)
  -- Containers reset width during layout. Only the available text cells
  -- determine whether the existing line breaks can be reused.
  self.width = w
  local room = math.max(1, w - 1)
  if self.rows and self.room == room then return false end
  self.room = room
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
      if self.word_wrap and (byte == 32 or byte == 9) then
        local span = self.keep_words and self.keep_words[pos + (self.offset or 0)]
        if not span or span > room then wrap_at, wrap_cells = pos, cells end
      end
    end
  end
  finish(pos)
  self.rows = rows
  return true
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
  local gap = row.gap_at and self.cursor > row.gap_at and row.gap or 0
  if row.pad_at and self.cursor > row.pad_at then gap = gap + row.pad end
  return (row.indent or 0) + gap + ui.width(visible(self.value:sub(row.start + 1, self.cursor), row.room or self.room))
end

local function at_column(self, row, x, dragging)
  local pos = row.start
  x = x - (row.indent or 0)
  while pos < row.stop do
    local char = next_char(self.value, pos)
    if pos == row.gap_at then x = x - row.gap end
    if pos == row.pad_at then x = x - row.pad end
    x = x - ui.width(visible(char, row.room or self.room))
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
local function draw_text(self, parts, start, stop, newline, room)
  local first, last = self:selection()
  local function emit(a, b, style)
    if a < b then
      local text = self.value:sub(a + 1, b)
      parts[#parts + 1] = { self.single_line and text or visible(text, room or self.room), style, opaque = style == "text_selection" }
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

local function field_row(self, w, _, focus)
  local align = self.align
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
  if self.disabled then
    parts[#parts + 1] = { ui.fit_tail(self.value, math.max(0, w - self.prefix_cells)), "muted" }
  else
    draw_text(self, parts, start, #self.value)
  end
  if self.value == "" then parts[#parts + 1] = { self.placeholder, "muted" } end
  -- Mouse hit testing and the caret share the rendered text's left padding.
  if align == "center" or align == "right" then
    local pad = ui.align_offset(align, w - ui.measure(parts))
    self.prefix_cells = self.prefix_cells + pad
    if caret then caret = caret + pad end
  end
  local row = ui.label{ spans = parts, caret = caret, align = align, background = self.background,
    style = self.disabled and "muted" or self.style or "text" }
  return row, row
end

-- The node of one wrapped row, and whether the caret is on it.
function editor:row_node(i, w, caret)
  local row = self.rows[i]
  local style = self.title_line and row.line == 1 and "focus" or self.style
  local parts = {}
  local background
  if row.item then
    local selected = self.active_item == row.item
    if selected then background = self.item_focus and "selection" or "selection_inactive" end
    if row.gutter then
      parts[1] = { selected and row.start == row.item.start and G.prompt_chevron + "" or "  ", self.item_focus and "focus" or "muted" }
    end
  end
  if row.indent then
    if row.lead then parts[#parts + 1] = { "", width = row.lead } end
    parts[#parts + 1] = { row.prefix or "", row.icon_style or "accent",
      width = row.prefix_width or row.indent - (row.gutter or 0) }
  end
  if row.gap_at then
    draw_text(self, parts, row.start, row.gap_at)
    parts[#parts + 1] = { "", width = row.gap }
  end
  local start = row.gap_at or row.start
  if row.pad_at then
    draw_text(self, parts, start, row.pad_at)
    parts[#parts + 1] = { "", width = row.pad }
    start = row.pad_at
  end
  draw_text(self, parts, start, row.paint_stop or row.stop, not row.soft, row.room)
  if self.value == "" and self.placeholder then parts[#parts + 1] = { self.placeholder, "muted" } end
  -- Section headings extend to the edge with the shared rule. It is not part of the text.
  local rule = self.rule_lines and self.rule_lines[row.line]
  if rule and not row.soft then
    local room = w - ui.measure(parts) - 1
    if rule.on_open and room >= 2 then
      local badge = rule.shortcut and rule.shortcut + G.arrow_ne or tostring(G.arrow_ne)
      if ui.width(badge) > room then badge = tostring(G.arrow_ne) end
      parts[#parts + 1] = { " " .. badge, "accent" }
      room = room - 1 - ui.width(badge)
    end
    if room > 0 then parts[#parts + 1] = { " ", "divider", width = room + 1, fill = "─" } end
  end
  local col = caret and not self:selection() and math.min(w, column(self, row) + 1) or nil
  return ui.label{ spans = parts, style = style, background = background, caret = col }, col ~= nil
end

function editor:build(w, h, focus)
  self:prepare(w)
  local current = locate(self)
  local rows, hits, focused = ui.column{}, {}, nil
  self.hits = hits
  local function add_row(i)
    local node, caret = self:row_node(i, w, focus and i == current)
    rows[#rows + 1] = node
    hits[#rows] = i
    if caret then focused = node end
  end

  -- Keep the title above the scrolling body whenever it fits.
  local pinned = 0
  if self.title_line and h >= 3 then
    while self.rows[pinned + 1] and self.rows[pinned + 1].line == 1 do pinned = pinned + 1 end
    if pinned <= h - 2 then
      for i = 1, pinned do add_row(i) end
      rows[#rows + 1] = ui.fill{ height = 1, style = "divider" }
      if pinned == #self.rows and self.body_hint then
        rows[#rows + 1] = ui.label{ text = self.body_hint, style = "muted" }
        return rows, focused
      end
    else
      pinned = 0
    end
  end
  self.page = h - #rows
  self.top = pinned + ui.viewport(self.top - pinned, current - pinned, #self.rows - pinned, self.page, not self.free_scroll)
  for i = self.top, math.min(#self.rows, self.top + self.page - 1) do add_row(i) end
  return rows, focused
end

-- Only write to the clipboard on explicit copy/cut. Send the text on stdin.
local b64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
function ui.base64(text)
  local out = {}
  for i = 1, #text, 3 do
    local a, b, c = text:byte(i, i + 2)
    local n = a * 65536 + (b or 0) * 256 + (c or 0)
    local chars = {}
    for k = 3, 0, -1 do
      local index = math.floor(n / 64 ^ k) % 64 + 1
      chars[#chars + 1] = b64:sub(index, index)
    end
    if not b then chars[3], chars[4] = "=", "=" elseif not c then chars[4] = "=" end
    out[#out + 1] = table.concat(chars)
  end
  return table.concat(out)
end

-- Rex forwards OSC 52 clipboard writes to the attached client.
local function terminal_clipboard(text)
  io.write("\27]52;c;" .. ui.base64(text) .. "\7")
  io.flush()
  return true
end

-- The program that writes this machine's clipboard, or nil (tests replace it).
function ui.clipboard_writer()
  return require("dot.tools.clipboard").write_argv(require("dot.sys").at())
end

function ui.copy_text(text, host, exec)
  host = host or rex
  if ui.remote then return terminal_clipboard(text) end
  local writer = ui.clipboard_writer()
  if not writer then return terminal_clipboard(text) end
  local result, err = (exec or host.exec)(writer, { stdin = text, timeout = 3 })
  if result and result.ok then return true end
  -- Without a working desktop clipboard (a headless or SSH-only host), the
  -- viewer still runs in a Rex pane, so the terminal clipboard always works.
  if result or not err then return terminal_clipboard(text) end
  return false, err
end

-- Shared help keeps selection shortcuts consistent across all editable views.
function ui.edit_shortcuts(shortcuts)
  local bindings = {
    { section = "Text selection" },
    { "Drag", "Select text" },
    { "Shift+arrows", "Adjust selection" },
    { "Shift+Home/End", "Select to line edge" },
    { "Alt+Shift+" .. G.arrow_left .. "/" .. G.arrow_right, "Select by word" },
    { "Ctrl+A", "Select all text" },
    { "Ctrl+C / Ctrl+X", "Copy / cut" },
    { G.key_backspace + "/ Del", "Delete selected text, or type to replace it", short = "Delete selection" },
    { "Ctrl+Z", "Undo the last edit and restore its selection", short = "Undo edit" },
  }
  for _, binding in ipairs(bindings) do shortcuts[#shortcuts + 1] = binding end
  return shortcuts
end

function ui.reader_shortcuts(shortcuts)
  shortcuts[#shortcuts + 1] = { section = "Reading" }
  shortcuts[#shortcuts + 1] = { "Drag / Shift+arrows", "Select text" }
  shortcuts[#shortcuts + 1] = { "Ctrl+A", "Select the whole document", short = "Select all" }
  shortcuts[#shortcuts + 1] = { "Wheel / PgUp / PgDn", "Scroll" }
  shortcuts[#shortcuts + 1] = { "Ctrl+Home / Ctrl+End", "Start / end" }
  shortcuts[#shortcuts + 1] = { "Esc", "Close" }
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
  -- A cut waits for its copy. Whatever happens here meanwhile, also an edit that
  -- is taken back, means that the selection is no longer the one it was for.
  if key ~= "copy" and key ~= "cut" then self.touched = (self.touched or 0) + 1 end
  local pos, value, goal = self.cursor, self.value, self.goal
  local a, b = self:selection()
  local first, last = a or pos, b or pos
  self.goal = nil
  if key == "select_all" then
    self.anchor, self.cursor = 0, #value
  elseif key == "copy" or key == "cut" then
    -- The page copies in the background (ui.copy_selection, ui.cut_selection).
    -- Only a widget with a clipboard of its own does it here.
    if not a or not self.on_copy then return false end
    local ok, err = self:on_copy(self:selected_text())
    if not ok then return false, err or "Cannot copy selection" end
    if key == "cut" then return replace(self, a, b, "") end
  elseif key == "text" or key == "insert" then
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
  local widget = ui.component(opts, editor)
  widget.single_line, widget.height = true, widget.height or 1
  widget.build, widget.one_row = field_row, true
  widget:set(widget.value)
  return widget
end

function ui.editor(opts)
  local widget = ui.component(opts, editor)
  widget.editable = true
  widget:set(widget.value, widget.cursor)
  return widget
end

-- A read-only document of paragraphs, each a string or a list of styled spans.
-- Selection offsets refer to the underlying text across styling and soft wraps.
local rich = setmetatable({}, { __index = editor })
rich.cursor_row = locate

-- A document block. Icons, column padding and hanging indents are display-only.
function ui.field_list(items)
  return { fields = items }
end

-- Use the reader's own blocks so cursor offsets and clipboard text always
-- follow the visible document, including across section boundaries.
function ui.detail_document(spec)
  local rows = {}
  if spec.columns == 2 then rows.sections = {} rows.lead = spec.lead and 1 or 0 end
  local function heading(value, style)
    if value and value ~= "" then
      rows[#rows + 1] = type(value) == "string" and { { value, style } } or value
    end
  end
  local function separate()
    if #rows > 0 then rows[#rows + 1] = "" end
  end
  heading(spec.title, "title")
  heading(spec.byline, "muted")
  if spec.fields and #spec.fields > 0 then
    separate()
    rows[#rows + 1] = ui.field_list(spec.fields)
  end
  for _, section in ipairs(spec.sections or {}) do
    if (section.fields and #section.fields > 0) or (section.items and #section.items > 0)
       or (section.paragraphs and #section.paragraphs > 0) then
      separate()
      if rows.sections then rows.sections[#rows + 1] = true end
      if section.title and section.title ~= "" then
        rows[#rows + 1] = { section_heading = section.title, on_open = section.on_open, shortcut = section.shortcut }
        rows[#rows + 1] = { section_gap = true }
      end
      if section.fields and #section.fields > 0 then rows[#rows + 1] = ui.field_list(section.fields) end
      if section.items and #section.items > 0 then rows[#rows + 1] = { fields = section.items, selectable = true } end
      for _, paragraph in ipairs(section.paragraphs or {}) do rows[#rows + 1] = paragraph end
    end
  end
  return rows
end

local function arrow() return " " .. G.arrow_right:pad() end

function rich:prepare(w)
  if not editor.prepare(self, w) then return end
  if not self.fields or #self.fields == 0 then return end
  local base, rows, index = self.rows, {}, 1
  -- A long file or step name can wrap onto its own row. Keep ordinary fields
  -- aligned beside their values without letting that outlier set the column.
  local fitting = {}
  if w >= 32 then
    for _, field in ipairs(self.fields) do
      local icon = field.icon_width > 0 and field.icon_width + 1 or 0
      if field.entry then icon = icon + 2 end
      if not field.multiline and self.room - icon - field.width - 2 >= (field.cell_width or 8) then
        fitting[field.group] = math.max(fitting[field.group] or 0, field.width)
      end
    end
  end
  for _, field in ipairs(self.fields) do
    while base[index] and base[index].start < field.start do
      rows[#rows + 1], index = base[index], index + 1
    end
    local line = base[index].line
    local gutter = (field.entry or field.column_heading) and self.room >= 6 and 2 or 0
    local icon_width = field.icon_width > 0 and self.room - gutter >= field.icon_width + 3 and field.icon_width + 1 or 0
    local icon, prefix_width = icon_width > 0 and field.icon or "", icon_width
    icon_width = icon_width + gutter
    local columns = field.columns
    local label_width = not field.badge_at and not columns and fitting[field.group] or field.label_width
    local aligned = icon_width + label_width + 2
    -- Keep badges beside the label and give their values a readable
    -- column, or the whole row below the pair on a small screen.
    local min_value = field.badge_at and 12 or field.cell_width or 8
    local inline = field.labelled and not field.multiline and field.width <= label_width
        and self.room - aligned >= min_value and (not field.badge_at or not ui.compact(w))
    if inline and columns then
      -- Choose one layout for the group. Stack labels if that lets the
      -- values fit, otherwise wrap long values within their own column.
      local space = self.room - aligned - columns.suffix - 2
      inline = space >= columns.value or (space >= 8 and space + label_width + 2 < columns.value)
    elseif inline and ui.compact() and not field.cell_width and not field.badge_at
        and ui.width(self.value:sub(field.body + 1, field.stop)) > self.room - aligned then
      -- Stack ordinary values that would wrap beside their labels.
      inline = false
    end
    -- Long labels can occupy a separate line while their cells still line
    -- up with shorter labels. Stack the whole group if no label fits.
    local indent = icon_width
    if inline or field.cell_width and fitting[field.group] then indent = aligned end
    local function wrap(start, stop, inset, limit)
      local part = { value = self.value:sub(start + 1, stop), word_wrap = self.word_wrap,
        keep_words = self.keep_words, offset = start }
      editor.prepare(part, limit and limit + 1 or w - inset)
      for _, row in ipairs(part.rows) do
        row.start, row.stop = start + row.start, start + row.stop
        row.line, row.indent = line + row.line - 1, inset
        row.room = part.room
        rows[#rows + 1] = row
      end
    end
    -- Keep the buffer separator for selection, but don't draw it at the
    -- end of a stacked column. Padding can otherwise cause a false ellipsis.
    local function stack_at(offset)
      local row = rows[#rows]
      row.paint_stop, row.stop, row.soft = row.stop, offset, true
    end
    local first = #rows + 1
    if field.labelled and not inline then
      if field.badge_at and self.room - icon_width < field.width then
        wrap(field.start, field.label_end, icon_width)
        stack_at(field.badge_at)
        wrap(field.badge_at, field.body - 2, icon_width)
      else
        wrap(field.start, field.body - 2, icon_width)
      end
      stack_at(field.body)
      line = rows[#rows].line
    end
    -- Wrap the new value at its own column when both columns fit. The
    -- old value and arrow share its first row, with padding outside the buffer.
    local after_indent = field.arrow_at and indent + field.old_column + ui.width(arrow())
    if after_indent and self.room - after_indent >= 4 then
      local i = #rows + 1
      wrap(field.arrow_at + #arrow(), field.stop, after_indent)
      local row = rows[i]
      row.start, row.indent = field.body, indent
      row.pad_at, row.pad = field.arrow_at, field.old_column - field.old_width
    elseif columns then
      local width = math.min(columns.value, self.room - indent - columns.suffix - 2)
      if width >= math.min(8, columns.value) then
        wrap(field.body, field.suffix_at, indent, width)
        local tail = rows[#rows]
        tail.pad_at, tail.pad = tail.stop, width - ui.width(self.value:sub(tail.start + 1, tail.stop))
        tail.stop = field.stop
      else
        wrap(field.body, field.suffix_at, indent)
        stack_at(field.suffix_at + 2)
        wrap(field.suffix_at + 2, field.stop, indent)
      end
    else
      wrap(field.body, field.stop, indent)
    end
    if field.on_open or field.entry then
      for i = first, #rows do
        rows[i].on_open = field.on_open
        if field.entry then rows[i].item, rows[i].gutter = field, gutter > 0 and gutter or nil end
      end
      field.first, field.last = first, #rows
    end
    local head = rows[first]
    if field.column_heading then head.lead = gutter end
    head.prefix, head.indent, head.icon_style = icon, icon_width, field.icon_style
    head.prefix_width = prefix_width
    if field.continuation and icon_width > gutter then
      for i = first + 1, #rows do
        rows[i].prefix, rows[i].icon_style = field.continuation, "divider"
        rows[i].prefix_width = prefix_width
      end
    end
    if inline then
      head.start, head.gap_at = field.start, field.body - 2
      head.gap = label_width - field.width
    end
    while base[index] and base[index].start <= field.stop do index = index + 1 end
  end
  for i = index, #base do rows[#rows + 1] = base[i] end
  self.rows = rows
end

-- Omit display-only span prefixes, even for a drag starting inside one.
-- Positions and wrapping still use the exact text painted on screen.
function rich:plain_text(first, last)
  first, last = first or 0, last or #self.value
  if not self.copy_gaps then return self.value:sub(first + 1, last) end
  local chunks = {}
  for _, gap in ipairs(self.copy_gaps) do
    if gap[1] >= last then break end
    if gap[2] > first then
      chunks[#chunks + 1] = self.value:sub(first + 1, gap[1])
      first = gap[2]
    end
  end
  chunks[#chunks + 1] = self.value:sub(first + 1, last)
  return table.concat(chunks)
end
function rich:selected_text()
  local first, last = self:selection()
  if first then return self:plain_text(first, last) end
end

-- A column puts its padding in the buffer too, so that positions match the screen.
local function buffer_text(span) return span.width and ui.span_text(span) or span[1] end

-- What a live part shows, to tell whether it changed.
local function live_text(part)
  if type(part) ~= "table" then return tostring(part) end
  local value = part.label and part.value or part[1]
  if type(value) == "table" then
    local texts = {}
    for i, span in ipairs(value) do texts[i] = type(span) == "table" and buffer_text(span) or span end
    value = table.concat(texts)
  end
  return table.concat({ part.icon or "", part.label or "", tostring(value or "") }, "\0")
end

function rich:set_content(paragraphs, keep_position)
  local had_keep_words = self.keep_words ~= nil
  self.copy_gaps, self.keep_words = nil, nil
  local chunks, runs, fields, pos, lines = {}, {}, {}, 0, 0
  local starts, rules = {}, {}
  local previous = keep_position and self:current_item()
  local item_row = previous and self.scroll_to_items and locate(self) - previous.first
  local items = {}
  self.content, self.live = paragraphs, nil
  -- A span or field with a `live` function is asked again on every draw.
  local function current(part)
    if type(part) ~= "table" or not part.live then return part end
    local read, value = part.live, part.live()
    self.live = self.live or {}
    self.live[#self.live + 1] = { read = read, shown = live_text(value) }
    return value
  end
  local function paragraph(spans)
    if lines > 0 then chunks[#chunks + 1], pos = "\n", pos + 1 end
    lines = lines + 1
    for _, span in ipairs(type(spans) == "string" and { spans } or spans) do
      span = current(span)
      local text, style = span, nil
      if type(span) == "table" then
        text, style = buffer_text(span), span[2]
        if span.keep_together then
          -- Allow a wrap before the first word. The buffer retains normal
          -- spaces, including when copied or selected across a line break.
          local first = text:find("%S") or 1
          local width = ui.width(text:sub(first))
          self.keep_words = self.keep_words or {}
          for i in text:gmatch("()[ \t]") do
            if i > first then self.keep_words[pos + i] = width end
          end
        end
        if span.copy_skip then
          self.copy_gaps = self.copy_gaps or {}
          self.copy_gaps[#self.copy_gaps + 1] = { pos, pos + math.min(#text, span.copy_skip) }
        end
      end
      chunks[#chunks + 1] = text
      if style and #text > 0 then
        runs[#runs + 1] = { start = pos, stop = pos + #text, style = style }
      end
      pos = pos + #text
    end
  end
  for index, block in ipairs(paragraphs) do
    if paragraphs.sections and paragraphs.sections[index] then
      starts[#starts + 1] = lines > 0 and pos + 1 or pos
    end
    if type(block) == "table" and block.fields then
      local group = #fields + 1
      local label_width, icon_width, old_column = 0, 0, 0
      local columns = { value = 0, suffix = 0 }
      local badge_width = 0
      local widths, cell_width = {}, 0
      local entries = {}
      for i, f in ipairs(block.fields) do entries[i] = current(f) end
      for _, f in ipairs(entries) do
        label_width = math.max(label_width, ui.width(f.label or ""))
        if f.badge then badge_width = math.max(badge_width, ui.width(f.badge)) end
        icon_width = math.max(icon_width, ui.width(f.icon or tostring(G.bullet)))
        for i, cell in ipairs(f.cells or {}) do
          widths[i] = math.max(widths[i] or 0, ui.width(cell[1]))
        end
        if f.transition then
          local old = tostring(f.transition.before)
          if not old:find("[%c]") then old_column = math.max(old_column, ui.width(old)) end
        end
      end
      for i, width in ipairs(widths) do cell_width = cell_width + width + (i > 1 and 2 or 0) end
      for _, f in ipairs(entries) do
        if f.gap and lines > 0 then paragraph("") end
        local start = lines > 0 and pos + 1 or pos
        local spans = f.label and { { f.label, f.label_style or "muted", copy_skip = f.label_copy_skip }, "  " } or {}
        local field = { group = group, start = start, body = start + (f.label and #f.label + 2 or 0), icon = f.icon or tostring(G.bullet),
          labelled = f.label ~= nil, column_heading = f.column_heading, continuation = f.continuation,
          on_open = f.on_open, multiline = f.label and f.label:find("[\r\n\t]"),
          width = ui.width(f.label or ""), icon_style = f.icon_style, icon_width = icon_width, label_width = label_width,
          cell_width = cell_width > 0 and cell_width or nil }
        if f.badge then
          local padding = label_width - field.width
          if padding > 0 then spans[#spans + 1] = { "", width = padding, copy_skip = padding } end
          spans[#spans + 1] = { f.badge, f.badge_style or "muted" }
          spans[#spans + 1] = "  "
          field.label_end, field.badge_at = field.body - 2, field.body + padding
          field.body = field.badge_at + #f.badge + 2
          field.width, field.label_width = label_width + 2 + ui.width(f.badge), label_width + 2 + badge_width
        end
        if block.selectable and not f.column_heading then
          field.entry, field.id, field.index = f, assert(f.id, "Missing item ID"), #items + 1
          items[field.index] = field
        end
        if f.transition then
          local old = tostring(f.transition.before)
          spans[#spans + 1] = old
          spans[#spans + 1] = { arrow(), "muted" }
          spans[#spans + 1] = { tostring(f.transition.after), "accent" }
          if not old:find("[%c]") then
            field.arrow_at, field.old_width, field.old_column = field.body + #old, ui.width(old), old_column
          end
        elseif f.cells then
          local function pad(n)
            if n > 0 then spans[#spans + 1] = { "", width = n, copy_skip = n } end
          end
          for i, cell in ipairs(f.cells) do
            local spare = widths[i] - ui.width(cell[1])
            local left = ui.align_offset(cell.align, spare)
            if i > 1 then spans[#spans + 1] = "  " end
            pad(left)
            spans[#spans + 1] = cell
            if i < #f.cells then pad(spare - left) end
          end
        elseif type(f.value) == "table" then
          for _, span in ipairs(f.value) do spans[#spans + 1] = span end
        else
          local value = tostring(f.value)
          spans[#spans + 1] = { value, f.style or "text" }
          if f.suffix then
            local suffix = tostring(f.suffix)
            spans[#spans + 1] = { "  " .. suffix, f.suffix_style or "muted" }
            columns.value = math.max(columns.value, ui.width(value))
            columns.suffix = math.max(columns.suffix, ui.width(suffix))
            field.columns, field.suffix_at = columns, field.body + #value
          end
        end
        paragraph(spans)
        field.stop = pos
        fields[#fields + 1] = field
      end
    elseif type(block) == "table" and block.section_heading then
      rules[lines > 0 and pos + 1 or pos] = block
      paragraph(type(block.section_heading) == "string" and { { block.section_heading, "help_section" } }
        or block.section_heading)
    elseif type(block) == "table" and block.section_gap then
      self.copy_gaps = self.copy_gaps or {}
      self.copy_gaps[#self.copy_gaps + 1] = { pos, pos + 1 }
      paragraph("")
    else paragraph(block) end
  end
  local text = table.concat(chunks)
  if self.value ~= text then
    local row = keep_position and self.rows and locate(self)
    local x = row and column(self, self.rows[row])
    local at_end = row and self.cursor > 0 and self.cursor == #self.value
    local top, scroll, caret = self.top, self.free_scroll, self.show_caret
    self:set(text)
    self.fields = fields
    self.free_scroll, self.show_caret = false, false
    if row then
      self:prepare(self.width)
      self.cursor = at_end and #text or at_column(self, self.rows[math.min(row, #self.rows)], x)
      self.top, self.free_scroll, self.show_caret = top, scroll, caret
    end
  elseif #fields > 0 or (self.fields and #self.fields > 0) or had_keep_words or self.keep_words then
    self.fields, self.rows = fields, nil
  end
  self.style_runs, self.section_starts, self.mapped_rows = runs, starts, nil
  self.lead_sections = paragraphs.lead or 0
  -- Keep one text buffer for drag selection and copying. The list navigates
  -- logical items, independently of their number of wrapped display lines.
  self.item_list = #items > 0 and ui.list{ items = items } or nil
  if previous and self.item_list and self.item_list:select_id(previous.id) then
    local item = self.item_list:current()
    self.cursor = item.start
    -- A live update can insert rows above a long entry. Keep the same
    -- display line within it even when the timestamp changes byte length.
    if item_row and item_row > 0 then
      self:prepare(self.width)
      self.cursor = self.rows[math.min(item.first + item_row, item.last)].start
      if self.free_scroll then self.top = math.max(1, self.top + item.first - previous.first) end
    end
  end
  -- Map heading offsets to buffer lines; a paragraph may span several lines.
  self.rule_lines = {}
  for start, block in pairs(rules) do
    local _, newlines = text:sub(1, start):gsub("\n", "")
    self.rule_lines[newlines + 1] = block
  end
end

local column_gap = 4
local function reader_layout(self, w)
  local paired = #self.section_starts > 1 and w >= 96
  local width = paired and math.min(76, math.floor((w - column_gap) / 2)) or math.min(w, self.max_width or w)
  self:prepare(width)
  if not paired then
    self.sheet, self.positions, self.mapped_rows = nil, nil, nil
  elseif self.mapped_rows ~= self.rows then
    -- Keep one canonical document in reading order. Only the mapping from
    -- visual cells to wrapped source rows changes when sections sit side by side.
    local sheet, positions = {}, {}
    local section, y, pair_top, col = 0, 0, 1, 1
    local lead = self.lead_sections or 0
    for i, row in ipairs(self.rows) do
      if self.section_starts[section + 1] and row.start >= self.section_starts[section + 1] then
        section = section + 1
        col = section <= lead and 1 or (section - lead - 1) % 2 + 1
        if col == 1 then pair_top = #sheet + 1 end
        y = pair_top - 1
      end
      y = y + 1
      sheet[y] = sheet[y] or {}
      sheet[y][col], positions[i] = i, y
    end
    self.sheet, self.positions, self.mapped_rows = sheet, positions, self.rows
  end
  return width
end

-- A highlighted preview can have hundreds of color runs on screen. Keep the
-- drawn rows while the cursor moves in the adjacent list. Rows with a
-- selection or the caret are always new.
function rich:row_node(i, w, caret)
  if not self.cache_rows or caret or self.anchor or self.rows[i].item then return editor.row_node(self, i, w, caret) end
  local row = self.rows[i]
  if row.runs ~= self.style_runs or row.columns ~= w then
    row.node = editor.row_node(self, i, w, false)
    row.node.cache, row.runs, row.columns = true, self.style_runs, w
  end
  return row.node, false
end

-- Ask every live part, so each keeps its query, and rebuild when one changed.
-- A selection in progress holds the text still.
local function refresh_live(self)
  local changed = false
  for _, part in ipairs(self.live or {}) do changed = live_text(part.read()) ~= part.shown or changed end
  if changed and not self:selection() then self:set_content(self.content, true) end
end

function rich:build(w, h, focus)
  self.viewport_width = w
  refresh_live(self)
  local width = reader_layout(self, w)
  self.active_item, self.item_focus = self:current_item(), focus
  if self.active_item then
    -- Keyboard movement should reveal the value below a wrapped label.
    -- Leave the viewport still during pointer selection and free scrolling.
    if not self.free_scroll and not self.show_caret then
      local item = self.active_item
      local first = self.positions and self.positions[item.first] or item.first
      local last = self.positions and self.positions[item.last] or item.last
      self.top = math.min(first, math.max(self.top, last - h + 1))
    end
    focus = false
  end
  if self.sheet then
    local current = locate(self)
    self.page = h
    self.top = ui.viewport(self.top, self.positions[current], #self.sheet, h, not self.free_scroll)
    local lines, focused = ui.column{}, nil
    for y = self.top, math.min(self.top + h - 1, #self.sheet) do
      local pair = ui.row{ height = 1 }
      for col = 1, 2 do
        local row = self.sheet[y][col]
        local node, caret = ui.spacer{}, false
        if row then node, caret = self:row_node(row, width, focus and self.show_caret and row == current) end
        node.width = width
        if caret then focused = node end
        pair[#pair + 1], pair[#pair + 2] = node, ui.spacer{ width = col == 1 and column_gap or nil }
      end
      lines[#lines + 1] = pair
    end
    return lines, focused
  end
  local rows, focused = editor.build(self, width, h, focus and self.show_caret)
  if width < w then
    rows.width = width
    rows = ui.row{ rows, ui.spacer{} }
  end
  return rows, focused
end

function rich:counter(w)
  w = w or self.viewport_width or self.width or 80
  reader_layout(self, w)
  return self.top .. "/" .. #(self.sheet or self.rows)
end

local scroll = { wheel_up = true, wheel_down = true, page_up = true, page_down = true }
local mutations = { cut = true, text = true, insert = true, open = true, tab = true,
  clear = true, backspace = true, delete = true, undo = true }
function rich:current_item()
  if not self.item_list or not self.rows or self:selection() then return end
  local i = locate(self)
  local y = self.positions and self.positions[i] or i
  if self.free_scroll and (y < self.top or y >= self.top + self.page) then return end
  return self.rows[i].item
end

function rich:select_item(index, from_below)
  if not self.item_list or not self.item_list.rows[index] then return false end
  self.item_list:select(index)
  local item = self.item_list:current()
  self.cursor, self.anchor, self.goal = item.start, nil, nil
  if from_below and item.last - item.first >= self.page then self.cursor = self.rows[item.last].start end
  self.free_scroll, self.show_caret = false, false
  return true
end

function rich:field_action()
  if self.disabled or not self.rows or self:selection() then return end
  if self.free_scroll and not self:current_item() then return end
  local row = self.rows[locate(self)]
  return row and row.on_open
end

-- A document can start with many pages of prose before its first list.
-- Scroll through that text, then navigate visible items as whole records.
local function browse_document(self, key)
  local home = key == "first" or key == "document_start"
  if home or key == "last" or key == "document_end" then
    self.cursor, self.anchor, self.goal = home and 0 or #self.value, nil, nil
    self.free_scroll, self.show_caret = false, false
    return true
  end
  if key ~= "up" and key ~= "down" then return false end
  local down, step = key == "down", key == "down" and 1 or -1
  local top, bottom = self.top, math.min(#self.rows, self.top + self.page - 1)
  local current = self:current_item()
  -- Paging or using the wheel can leave the caret outside the viewport.
  -- Continue through a partly visible item instead of reselecting its start.
  if not current and self.free_scroll then
    local edge = self.rows[down and top or bottom]
    local part = edge and edge.item
    if part and ((down and part.first < top) or (not down and part.last > bottom)) then current = part end
  end
  if current then
    -- A single tall item can span more than one screen.
    if (down and current.last > bottom) or (not down and current.first < top) then
      self.cursor = self.rows[down and bottom + 1 or top - 1].start
    elseif self:select_item(current.index + step, not down) then
      return true
    else
      self.cursor = down and #self.value or 0
    end
  elseif self.item_list then
    -- Moving away from the first or last item must not reselect it.
    local above = self.cursor == 0 and top < self.item_list.items[1].first
    if (down and self.cursor ~= #self.value) or (not down and not above) then
      for i = down and top or bottom, down and bottom or top, step do
        local row = self.rows[i]
        if row.item then return self:select_item(row.item.index, not down) end
      end
    end
  end
  self.top = ui.viewport(top + step, 1, #self.rows, self.page, false)
  self.free_scroll, self.show_caret = true, false
  return true
end

function rich:handle(key, data, x, click)
  if key == "open" then
    local action = self:field_action()
    if action then action() return true end
  end
  if not key or key == "idle" or self.disabled or mutations[key] then return false end
  reader_layout(self, self.viewport_width or self.width or 80)
  if self.scroll_to_items and not self.sheet and not self:selection() and browse_document(self, key) then return true end
  if self.item_list and not self:selection() then
    local current = self:current_item()
    if current and (key == "up" or key == "down" or key == "first" or key == "last") then
      return self:select_item(ui.navigate(current.index, #self.item_list.rows, key, self.page))
    elseif (self.free_scroll or not self.show_caret) and (key == "up" or key == "down") then
      local first, last
      for _, item in ipairs(self.item_list.items) do
        if item.first > self.top + self.page - 1 then break end
        if item.last >= self.top then first, last = first or item.index, item.index end
      end
      return self:select_item(key == "up" and (last or #self.item_list.rows) or (first or 1))
    end
  end
  if scroll[key] then
    local count = #(self.sheet or self.rows)
    self.top = ui.viewport(ui.navigate(self.top, count, key, self.page), 1, count, self.page, false)
    self.free_scroll = true
    return true
  end
  if self.free_scroll and not self:selection() and key ~= "copy" then
    local row = locate(self)
    local y = self.positions and self.positions[row] or row
    if y < self.top or y >= self.top + self.page then
      local pair = self.sheet and self.sheet[self.top]
      self.cursor = self.rows[pair and (pair[1] or pair[2]) or self.top].start
    end
  end
  if self.sheet and (key == "click" or key == "drag") then
    local y = math.max(1, math.min(#self.sheet, self.top + data - 1))
    local col = x > self.width + column_gap and 2 or 1
    local hit = self.sheet[y][col]
    if not hit then return false end
    self.hits, data, x = { hit }, 1, x - (col - 1) * (self.width + column_gap)
  end
  local on_release
  if key == "click" and self.hits and x >= 1 and x <= self.width then
    local row = self.rows[self.hits[data]]
    on_release = row and row.on_open
    if row and row.item then
      local activate = click or ui.item_click(self, key)
      self.item_list:select(row.item.index)
      on_release = function() activate(self, row.item.id) end
    end
    local rule = row and self.rule_lines[row.line]
    if rule and rule.on_open then rule.on_open() return true end
  end
  local handled, err = editor.handle(self, key, data, x)
  if handled and key ~= "copy" then self.free_scroll, self.show_caret = false, true end
  return handled, on_release or err
end

function ui.rich_text(opts)
  local view = ui.component(opts, rich)
  view.page = 1
  view:set_content(view.paragraphs or {})
  return view
end
