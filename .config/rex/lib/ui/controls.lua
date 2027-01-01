local ui = ...
local G = ui.glyphs

-- A one-row control. build(self, w, focus) returns its node.
local function single(opts, build, handle)
  opts.height = opts.height or 1
  if opts.focusable == nil then opts.focusable = handle ~= nil end
  return ui.component(opts, {
    one_row = true,
    build = function(self, w, _, focus) return build(self, w, focus and not self.disabled) end,
    handle = handle,
  })
end

local function spans(source, self)
  local value = ui.resolve(source, self)
  if type(value) == "table" then return value end
  return { value }
end

-- Text at the left and at the right of one row. The right end keeps its cells.
function ui.status(opts)
  opts.search_header = true
  if opts.transitions == nil then opts.transitions = false end
  return single(opts, function(self, w)
    local right = spans(self.right, self)
    local n = math.min(w, ui.measure(right))
    local gap = n > 0 and w > n and 1 or 0
    local function text(content, width)
      return ui.label{ spans = content, width = width, style = self.style, background = self.background,
        align = self.align, bold = self.bold }
    end
    local room = w - n - gap
    local left = self.segments
      and ui.segments{ width = room, segments = ui.resolve(self.segments, self, room), icons = self.icons }
      or text(spans(self.left, self), room)
    return ui.row{ left, ui.spacer{ width = gap, background = self.background }, text(right, n) }
  end)
end

-- Keep each metric intact. Drop unit labels before tightening the gaps.
function ui.metric_spans(metrics, w, icons)
  local function render(compact, gap)
    local spans = {}
    for i, metric in ipairs(metrics) do
      if i > 1 then spans[#spans + 1] = { gap, "muted" } end
      local icon = icons ~= false and ui.icon(metric.icon) or ""
      local unit = compact and (icons == false and metric.short or "") or metric.label
      spans[#spans + 1] = { icon .. metric.value, metric.style }
      if unit and unit ~= "" then spans[#spans + 1] = { " " .. unit, "muted" } end
    end
    return spans
  end
  local spans = render(false, " " .. G.sep:pad())
  if ui.measure(spans) <= w then return spans end
  spans = render(true, "  ")
  if ui.measure(spans) <= w then return spans end
  return render(true, " ")
end

-- Share one line between totals and the selection. Stack them only when
-- enough list rows remain, giving the selection priority in short panes.
function ui.summary()
  local totals, selection = ui.status{}, ui.status{}
  local block = ui.column{ totals, selection }
  function block:set(w, h, left, right)
    local stack = #right > 0 and ui.measure(left) + 3 + ui.measure(right) > w
    self.height = stack and h >= 5 and 2 or 1
    selection.hidden, selection.left = self.height == 1, right
    totals.left = stack and selection.hidden and right or left
    totals.right = not stack and right or nil
  end
  return block
end

function ui.item_summary(icon, color, name, detail, columns)
  name = ui.display(name)
  detail = detail and detail ~= "" and " " .. (G.sep + ui.display(detail)) or ""
  local min_name = math.min(4, ui.width(name))
  if ui.width(detail) + min_name > columns then detail = "" end
  if ui.width(icon .. detail) + min_name > columns then icon = "" end
  return { { icon, color }, { ui.fit_head(name, columns - ui.width(icon .. detail)), "title" }, { detail, "muted" } }
end

-- The one section heading style: bold title, a rule to the edge and optional muted detail.
-- Sections, grouped lists, detail documents and Help share it. Powerline segments are for locations only.
function ui.heading(opts)
  return single(opts, function(self, w)
    local inset, title, icon = ui.text(self.inset), ui.text(ui.resolve(self.title, self)), ui.text(self.icon)
    local detail = ui.text(ui.resolve(self.detail, self))
    local lead = icon ~= "" and ui.width(icon) + 1 or 0
    local used = ui.width(inset) + lead + ui.width(title) + 1
    local detail_width = ui.width(detail)
    local shown = detail_width > 0 and w - used >= detail_width + 2
    local left = { inset, { icon ~= "" and icon .. " " or "", self.icon_style or "accent" },
      { title, self.style or "help_section" }, " " }
    local tree = ui.row{ ui.label{ spans = left, width = math.min(w, used) }, ui.fill{ style = "divider" } }
    if shown then
      tree[3] = ui.label{ spans = { " ", { detail, self.detail_style or "muted" } }, width = detail_width + 1 }
    end
    return tree
  end)
end

-- Keep a title and its breathing room together. Give 1 as the height when
-- only the title fits.
ui.section_height = 2
function ui.add_heading(rows, heading, height)
  rows[#rows + 1] = ui.heading(heading)
  if (height or ui.section_height) > 1 then rows[#rows + 1] = ui.spacer{ height = 1 } end
  return rows
end

-- Status lines and rules can head a section without a separate spacer widget.
function ui.section_header(widget)
  widget.height, widget.compact_height = ui.section_height, 1
  return widget
end

function ui.section(opts)
  if opts.transitions == nil then opts.transitions = false end
  return ui.component(opts, {
    height = ui.section_height, compact_height = 1,
    build = function(self, _, h)
      return ui.add_heading(ui.column{}, { title = ui.resolve(self.title, self), detail = ui.resolve(self.detail, self),
        icon = self.icon, icon_style = self.icon_style }, h)
    end,
  })
end

function ui.rule(opts)
  opts = opts or {}
  if opts.transitions == nil then opts.transitions = false end
  return single(opts, function(self, w)
    local style = self.style or "divider"
    if self.segments then
      return ui.segments{ segments = ui.resolve(self.segments, w), icons = self.icons, divider = style }
    end
    local available = w - 4 -- Two ends, one cell of padding at either end.
    local badge = available > 0 and ui.resolve(self.badge, available)
    local size = badge and #badge > 0 and math.min(ui.measure(badge), available) or 0
    local room = size > 0 and w - size - 4 or w
    local left = ui.resolve(self.left, math.max(0, room - 1)) or {}
    local used = ui.measure(left)
    -- Keep a complete summary when even the compact version needs the full row.
    if size > 0 and used > 0 and used >= room then
      room, size = w, 0
      left = ui.resolve(self.left, w) or {}
      used = ui.measure(left)
    end
    local tree = ui.row{ ui.label{ spans = left, width = used > 0 and math.min(room, used + 1) or 0 },
      ui.fill{ style = style } }
    if size > 0 then
      tree[3] = ui.label{ text = tostring(G.powerline_left), style = ui.selection.edge, width = 1 }
      tree[4] = ui.label{ spans = badge, align = "center", background = "selection", width = size + 2 }
      tree[5] = ui.label{ text = tostring(G.powerline_right), style = ui.selection.edge, width = 1 }
    end
    return tree
  end)
end

local function filled_units(width, fraction)
  if fraction >= 1 then return width end
  return math.max(0, math.min(width - 1, math.floor(width * fraction + 0.5)))
end

-- A progress bar is a meter in the success colour (charts.lua).
-- Pass a stable key to ease the fill toward each new fraction.
function ui.progress_spans(width, fraction, style, key)
  if key ~= nil then fraction = ui.animate_value(key, fraction) end
  return ui.meter_spans(width, fraction, { style = style or "success" })
end

function ui.progress(opts)
  return single(opts, function(self, w)
    local fraction = ui.resolve(self.value, self) or 0
    if self.animate ~= false then fraction = ui.animate_value(self, fraction) end
    local label = w >= 9 and self.percent ~= false
      and { filled_units(100, fraction) .. "%", "title", width = 5, align = "right" }
    local bar = ui.progress_spans(label and w - label.width or w, fraction, self.style)
    if label then bar[#bar + 1] = label end
    return ui.label{ spans = bar }
  end)
end

-- The rows of a bar chart, top first, each with one glyph per sample.
local bars = { "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" }
function ui.spark_glyphs(samples, height, ceiling)
  local rows = {}
  if not ceiling then
    ceiling = 0
    for _, sample in ipairs(samples) do ceiling = math.max(ceiling, sample) end
  end
  local dot = tostring(G.sep)
  for row = 1, height do
    local glyphs, base = {}, (height - row) * #bars
    for i, sample in ipairs(samples) do
      local level = ceiling > 0 and math.ceil(sample / ceiling * height * #bars) or 0
      glyphs[i] = level > base and bars[math.min(level - base, #bars)] or row == height and dot or " "
    end
    rows[row] = glyphs
  end
  return rows
end

-- The same rows as spans, oldest to newest and right-aligned. Use a fixed
-- ceiling for comparable rows.
function ui.sparkbars(samples, width, height, ceiling, opts)
  opts = opts or {}
  local bar_width, gap = opts.bar_width or 1, opts.gap or 0
  local visible = math.floor((width + gap) / (bar_width + gap))
  local start = math.max(1, #samples - visible + 1)
  local shown = {}
  for i = start, #samples do shown[#shown + 1] = samples[i] end
  local rows = ui.spark_glyphs(shown, height, ceiling)
  for row, glyphs in ipairs(rows) do
    if bar_width == 1 and gap == 0 then
      rows[row] = { { table.concat(glyphs), opts.style, width = width, align = "right" } }
    else
      local parts = { { "", width = width - #glyphs * bar_width - math.max(0, #glyphs - 1) * gap } }
      for i, glyph in ipairs(glyphs) do
        if i > 1 then parts[#parts + 1] = { "", width = gap } end
        parts[#parts + 1] = { "", opts.style, width = bar_width, fill = glyph }
      end
      rows[row] = parts
    end
  end
  return rows
end

function ui.sparkline(samples, width, ceiling, style)
  return ui.sparkbars(samples, width, 1, ceiling, { style = style })[1]
end

local function activate(key, value) return key == "open" or key == "click" or (key == "text" and value == " ") end

-- Return the display text, byte position of the underline, and the Alt key.
function ui.caption(label, short)
  local position, key, removed = nil, nil, 0
  local text = ui.text(label):gsub("()&([&A-Za-z0-9])", function(at, char)
    if char ~= "&" then
      if key then return "&" .. char end
      position, key = at - removed, char:lower()
    end
    removed = removed + 1
    return char
  end)
  if short then
    text = ui.text(short)
    position = key and text:lower():find(key, 1, true)
  end
  return text, position, key
end

function ui.caption_spans(text, at, style, parts)
  parts = parts or {}
  if at then
    parts[#parts + 1] = { text:sub(1, at - 1), style }
    local mark = (style == "tab_text" or style == "button") and ("1;4;" .. ui.theme[style]) or "accelerator"
    parts[#parts + 1] = { text:sub(at, at), mark }
    text = text:sub(at + 1)
  end
  parts[#parts + 1] = { text, style }
  return parts
end

function ui.accelerate(control, letter)
  return control.accelerate and not control.disabled and not ui.resolve(control.hidden, control)
    and control:accelerate(letter) or false
end

local function press_caption(self, letter)
  local _, _, key = ui.caption(ui.resolve(self.label, self))
  return key == letter and self:handle("open")
end

function ui.button(opts)
  opts.accelerate = press_caption
  return single(opts, function(self, _, focus)
    local style = self.disabled and "muted" or focus and (self.focus_style or "button") or self.style or "accent"
    local text, at = ui.caption(ui.resolve(self.label, self))
    local solid = not self.disabled and ui.resolve(self.primary, self)
    local label = solid and ("  " .. text .. "  ") or ("[ " .. text .. " ]")
    return ui.label{ spans = ui.caption_spans(label, not self.disabled and at and at + 2, solid and "button" or style),
      align = "center" }
  end, function(self, key, value)
    if self.disabled or not activate(key, value) then return false end
    if self.on_press then self:on_press() end
    return true
  end)
end

function ui.checkbox(opts)
  opts.checked = not not opts.checked
  opts.accelerate = press_caption
  local function caption(self, mode)
    return ui.caption(ui.resolve(self.label, self), mode == "short" and ui.resolve(self.short, self))
  end
  local function hint(self)
    return self.shortcut and (" (" .. self.shortcut .. ")") or ""
  end
  local box = single(opts, function(self, w, focus)
    local mark = ui.toggle_mark(self.checked) .. " "
    local label, at = caption(self)
    local key = hint(self)
    if 2 + ui.width(label .. key) > w then key = "" end
    if 2 + ui.width(label) > w then label, at = caption(self, "short") end
    local parts = { { mark, self.disabled and "muted" or self.checked and "success" or "muted" } }
    ui.caption_spans(label, not self.disabled and at, self.disabled and "muted" or focus and "active" or "text", parts)
    parts[#parts + 1] = { key, "muted" }
    return ui.label{ spans = parts }
  end, function(self, key, value)
    if self.disabled or not activate(key, value) then return false end
    self.checked = not self.checked
    if self.on_change then self:on_change(self.checked) end
    return true
  end)
  function box:preferred_width(mode)
    return 2 + ui.width(caption(self, mode)) + ((not mode or mode == "full") and ui.width(hint(self)) or 0)
  end
  return box
end

function ui.item_label(item)
  if type(item) == "table" then return ui.text(item.label or item.name or item.id) end
  return ui.text(item)
end

-- For inline choices. Use ui.tabs for switching pages.
function ui.selector(opts)
  local methods = { focusable = true, height = 1 }
  function methods:current() return self.items[self.index] end
  function methods:select(index)
    if not self.items[index] or self.index == index then return end
    self.index = index
    if self.on_change then self:on_change(self:current(), index) end
  end
  function methods:accelerate(letter)
    for i, item in ipairs(self.items) do
      local _, _, key = ui.caption(ui.item_label(item))
      if key == letter then self:select(i) return true end
    end
    return false
  end
  function methods:build(w, _, focus)
    local labels, positions, sizes, parts = {}, {}, {}, {}
    for i, item in ipairs(self.items) do
      labels[i], positions[i] = ui.caption(ui.item_label(item))
      sizes[i] = ui.width(labels[i])
    end
    local first, used = self.index, sizes[self.index] or 0
    while first > 1 and used + sizes[first - 1] + 3 <= w do
      first, used = first - 1, used + sizes[first - 1] + 3
    end
    self.hits, used = {}, 0
    for i = first, #labels do
      if i ~= first then
        if used + 3 + sizes[i] > w then break end
        parts[#parts + 1], used = "   ", used + 3
      end
      local style = i == self.index and (focus and "search" or "active") or "muted"
      ui.caption_spans(labels[i], not self.disabled and positions[i], self.disabled and "muted" or style, parts)
      self.hits[i] = { used + 1, used + sizes[i] }
      used = used + sizes[i]
    end
    return ui.label{ spans = parts }
  end
  function methods:handle(key, _, x)
    if self.disabled or #self.items == 0 then return false end
    if key == "click" then
      for i, hit in pairs(self.hits) do
        if x >= hit[1] and x <= hit[2] then self:select(i) end
      end
    elseif key == "first" then
      self:select(1)
    elseif key == "last" then
      self:select(#self.items)
    elseif key == "right" or key == "open" then
      self:select(self.index % #self.items + 1)
    elseif key == "left" then
      self:select((self.index - 2) % #self.items + 1)
    else
      return false
    end
    return true
  end
  opts.index = math.max(1, math.min(opts.index or 1, #opts.items))
  return ui.component(opts, methods)
end

function ui.text_view(opts)
  local methods = { focusable = true }
  opts.top = 1
  local function wrap_lines(text, w)
    if not opts.word_wrap then return ui.wrap_text(text, w) end
    local lines = {}
    for line in (text .. "\n"):gmatch("(.-)\n") do
      for _, row in ipairs(ui.wrap_words(line, w)) do lines[#lines + 1] = row end
    end
    return lines
  end
  local function wrap(self, text, w, h)
    self.styles, self.on_line_click = nil, nil
    self.window = nil
    if self.render then
      self.lines, self.on_line_click = self.render(text, w, h)
      -- A node with a height scrolls as a whole and routes its own clicks.
      if self.lines.axis or self.lines.draw then
        local node = self.lines
        self.window, self.lines = ui.window{ body = node }, {}
        for i = 1, node.height do self.lines[i] = "" end
      end
    elseif type(text) == "table" then
      -- Each paragraph is plain text or {text, style}. Wrapped rows inherit its style.
      self.lines, self.styles = {}, {}
      for _, paragraph in ipairs(text) do
        local styled = type(paragraph) == "table"
        local value = styled and paragraph[1] or paragraph
        for _, row in ipairs(wrap_lines(value:gsub("\r\n", "\n"), w)) do
          self.lines[#self.lines + 1] = row
          if styled then self.styles[#self.lines] = paragraph[2] end
        end
      end
    else
      self.lines = wrap_lines(tostring(text):gsub("\r\n", "\n"), w)
    end
  end
  function methods:prepare(w, h)
    local text = ui.resolve(self.text, self) or ""
    if self.last_text ~= text or self.last_width ~= w or self.last_height ~= h then
      wrap(self, text, w, h)
      self.content_width = w
      if self.scrollbar and h then
        self.content_width = ui.scrollbar.layout(self, w, h, 1, #self.lines)
        if self.content_width < w then wrap(self, text, self.content_width, h) end
      end
      self.last_text, self.last_width, self.last_height = text, w, h
    end
  end
  function methods:counter(w)
    if w then self:prepare(w, self.page) end
    return self.top .. "/" .. #self.lines
  end
  function methods:build(w, h, focus)
    self:prepare(w, h)
    self.page = h
    self.top = ui.viewport(self.top, 1, #self.lines, h, false)
    local rows = ui.column{ self.window }
    if self.window then self.window.top = self.top end
    for i = self.top, self.window and 0 or math.min(#self.lines, self.top + h - 1) do
      local row = self.lines[i]
      if self.render then rows[#rows + 1] = ui.content(row, { height = 1 })
      else
        local style = self.styles and self.styles[i] or self.line_style and self.line_style(row, i)
        if self.word_wrap and self.scrollbar and h == 1 and i < #self.lines then
          row = ui.fit_head(row .. "…", self.content_width)
        end
        rows[#rows + 1] = ui.label{ text = row, style = style or focus and self.focus_style or self.style }
      end
    end
    if not self.scrollbar then return rows end
    ui.scrollbar.layout(self, w, h, self.top, #self.lines)
    return ui.scrollbar.beside(self, rows)
  end
  function methods:handle(key, y, x)
    if key == "click" and self.bar and x == self.bar.x then return ui.scrollbar.press(self, y) end
    if key == "click" and type(self.on_line_click) == "function" and x <= self.content_width then
      return self.on_line_click(self.top + y - 1, x)
    end
    if key == "click" and self.window then return ui.chart_click(self.window.child_boxes, y, x) end
    local n = ui.navigate(self.top, #self.lines, key, self.page)
    if not n then return false end
    self.top = ui.viewport(n, 1, #self.lines, self.page, false)
    return true
  end
  return ui.component(opts, methods)
end
