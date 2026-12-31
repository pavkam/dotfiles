local ui = ...

-- The leaves of every screen: the only widgets that turn content into cells.
-- A composite places leaves (see compose.lua) and never writes a row itself.
-- Each leaf sanitizes its text, clips it and fills its rectangle, so a parent
-- only decides about content, roles and sizes.
local function leaf(draw, height)
  local meta = { __index = { draw = draw, height = height, focusable = false } }
  return function(opts) return setmetatable(opts or {}, meta) end
end

local function fill_rows(lines, w, h, props)
  for i = #lines + 1, h or 1 do lines[i] = ui.line(w, {}, props) end
  return lines
end

-- One row of text. Set text to a value or one {text, style} span, or spans to
-- a list of them. Either can be a function of the label and its width. tail
-- keeps the end of a long text, caret is the cell of the terminal cursor and
-- glow the seconds since the row changed.
ui.label = leaf(function(self, w, h, _, header_width)
  w = header_width or w
  local spans = ui.resolve(self.spans, self, w)
  if not spans then
    local text = ui.resolve(self.text, self, w)
    if self.tail then text = ui.fit_tail(ui.text(text), w) end
    spans = { text }
  end
  local line = ui.line(w, spans, self)
  if self.glow then line = ui.glow_line(line, self.glow) or line end
  local lines = { line }
  if self.background then fill_rows(lines, w, h, self) end
  return lines, self.caret and 1, self.caret
end, 1)

-- One row of cells from left to right: { text or spans, width, align, style,
-- tail }. gap leaves that many cells between them, a cell without a width takes
-- the rest, and the background fills the row. Tables and list rows draw many of
-- these per frame, so a whole row is a single leaf.
ui.cells = leaf(function(self, w, _, _, header_width)
  w = header_width or w
  local parts, used, gap, background = {}, 0, self.gap or 0, self.background
  local function blank(n) parts[#parts + 1] = ui.line(n, {}, self) end
  for i, cell in ipairs(self) do
    if i > 1 and gap > 0 then
      local n = math.min(gap, w - used)
      blank(n)
      used = used + n
    end
    local size = math.min(cell.width or w, w - used)
    if size < 1 then break end
    local spans = cell.spans
    if not spans then spans = { cell.tail and ui.fit_tail(ui.text(cell.text), size) or cell.text } end
    cell.background, cell.bold = background, cell.bold or self.bold
    parts[#parts + 1] = ui.line(size, spans, cell)
    used = used + size
  end
  if used < w then blank(w - used) end
  return { table.concat(parts) }
end, 1)

-- Empty cells. Without a background the compositor leaves them blank.
ui.spacer = leaf(function(self, w, h)
  return self.background and fill_rows({}, w, h, self) or {}
end)

-- One single-cell glyph repeated over the whole rectangle, for rules, borders and tracks.
ui.fill = leaf(function(self, w, h)
  -- The glyph is one cell wide, so there is nothing to measure or clip.
  local glyph, base = ui.text(self.glyph or "─"), self.background and ui.style(self.background)
  local line = ui.paint(ui.style(self.style) .. (base and ";" .. base or ""), string.rep(glyph, w))
  local lines = {}
  for i = 1, h do lines[i] = line end
  return lines
end)

-- Powerline segments for locations. divider names the style of a rule that
-- fills the cells before them.
ui.segments = leaf(function(self, w, _, _, header_width)
  w = header_width or w
  return { ui.statusline(w, ui.resolve(self.segments, self, w) or {}, self.icons, self.divider) }
end, 1)

-- Rows that were composed earlier, such as a cached frame.
ui.rendered = leaf(function(self) return self.lines end)

-- The placeholder for a first read: one still, muted line. The divider's
-- spinner already says work is under way, so nothing here moves.
function ui.loading_label(text)
  return ui.label{ spans = function(_, w) return { { (w >= 4 and "  " or "") .. (text or "Loading…"), "muted" } } end }
end

-- Content from a renderer as a node: a node stays as it is, and text or a list
-- of spans goes on a label with the given properties.
function ui.content(value, props)
  if type(value) == "table" and (value.draw or value.axis) then return value end
  props = props or {}
  props.spans = type(value) == "table" and value or { value }
  return ui.label(props)
end

-- Keep the styles of a finished row and drop every other control sequence.
local function styled_row(line)
  local out, at = {}, 1
  while true do
    local first, last = line:find("\27%[[%d;]*m", at)
    out[#out + 1] = ui.display(line:sub(at, (first or #line + 1) - 1))
    if not first then return table.concat(out) end
    out[#out + 1] = line:sub(first, last)
    at = last + 1
  end
end

-- A custom renderer may still hand over a finished row as a string.
function ui.row_content(value, props)
  if type(value) == "string" then return ui.rendered{ height = 1, lines = { styled_row(value) } } end
  return ui.content(value or {}, props)
end
