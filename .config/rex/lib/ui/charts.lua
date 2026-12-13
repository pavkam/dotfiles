local ui = ...

-- Chips are filled labels with half-block caps, so a row of them reads as
-- separate rounded pills. Fills are palette names, indexes or #RRGGBB, since
-- theme roles are foreground codes and cannot become a background.
local light_fills = { yellow = true, green = true, cyan = true, white = true }

function ui.chip_ink(fill)
  if type(fill) == "string" and (light_fills[fill] or (fill:match("^bright_") and fill ~= "bright_black")) then
    return "black"
  end
  return "bright_white"
end

function ui.chip(label, fill, width, ink)
  label = ui.text(label)
  width = width or ui.width(label) + 2
  if width <= 0 then return {} end
  local cap = { fg = fill }
  if width == 1 then return { { "█", cap } } end
  local inner = width - 2
  local text = inner > 0 and ui.fit_head(label, inner) or ""
  local spare = inner - ui.width(text)
  local left = math.floor(spare / 2)
  return {
    { "▐", cap },
    { string.rep(" ", left) .. text .. string.rep(" ", spare - left), { fg = ink or ui.chip_ink(fill), bg = fill } },
    { "▌", cap },
  }
end

-- Legend entries are {label, fill}; each is drawn as a colored square and its label.
function ui.legend(items, style)
  local spans = {}
  for i, item in ipairs(items) do
    if i > 1 then spans[#spans + 1] = "  " end
    spans[#spans + 1] = { "■ ", { fg = item[2] } }
    spans[#spans + 1] = { item[1], item.style or style or "text" }
  end
  return spans
end

-- Split count cells between parts in proportion to their amounts. Returns the
-- part index for each cell, sampling the middle of the cell.
function ui.proportion(amounts, count)
  local total = 0
  for _, n in ipairs(amounts) do total = total + math.max(0, n) end
  local cells, part, edge = {}, 1, 0
  if total <= 0 then
    for i = 1, count do cells[i] = #amounts end
    return cells
  end
  for i = 1, count do
    local at = (i - 0.5) / count * total
    while part < #amounts and at > edge + math.max(0, amounts[part]) do
      edge = edge + math.max(0, amounts[part])
      part = part + 1
    end
    cells[i] = part
  end
  return cells
end

-- A grid of chips that fills its rectangle. chips is a list or a function
-- returning {label=, fill=, ink=} records. columns is a number or a function
-- of (width, count). Columns shrink until each chip has min_width cells.
-- Set chip_width for fixed-size chips that fill rows from the left.
function ui.chip_grid(opts)
  local methods = { focusable = opts.on_press ~= nil }
  function methods:layout(w, n)
    local gap, least = self.gap or 1, self.min_width or 2
    if self.chip_width then
      -- Fixed-size chips: fill rows from the left, however few there are.
      local columns = math.max(1, math.floor((w + gap) / (self.chip_width + gap)))
      return columns, gap, math.min(w, self.chip_width)
    end
    local columns = math.max(1, math.min(n, ui.resolve(self.columns, w, n) or n))
    while columns > 1 and math.floor((w - gap * (columns - 1)) / columns) < least do columns = columns - 1 end
    return columns, gap, math.max(1, math.floor((w - gap * (columns - 1)) / columns))
  end
  function methods:draw(w, h)
    local chips = ui.resolve(self.chips, self) or {}
    local lines = {}
    if #chips == 0 then
      for i = 1, h do lines[i] = ui.line(w, {}) end
      return lines
    end
    local columns, gap, size = self:layout(w, #chips)
    local rows = math.ceil(#chips / columns)
    local top = self.center ~= false and h > rows and math.floor((h - rows) / 2) or 0
    for y = 1, h do
      local row = y - top
      local spans = {}
      if row >= 1 and row <= rows then
        for column = 1, columns do
          local chip = chips[(row - 1) * columns + column]
          if not chip then break end
          if column > 1 then spans[#spans + 1] = string.rep(" ", gap) end
          for _, span in ipairs(ui.chip(chip.label or "", chip.fill or "bright_black", size, chip.ink)) do
            spans[#spans + 1] = span
          end
        end
      end
      lines[y] = ui.line(w, spans)
    end
    return lines
  end
  function methods:handle(key)
    if self.on_press and (key == "click" or key == "open") then
      self:on_press()
      return true
    end
    return false
  end
  return ui.widget(opts, methods)
end

-- Braille dots: two columns and four rows per cell, bottom row first.
local dot_bits = { { 64, 4, 2, 1 }, { 128, 32, 16, 8 } }
local function braille(bits)
  local code = 0x2800 + bits
  return string.char(0xE0 + math.floor(code / 4096), 0x80 + math.floor(code / 64) % 64, 0x80 + code % 64)
end

local function finite(v) return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge end

-- A time series chart drawn with braille dots, newest sample at the right
-- edge, one sample per dot column. series is a list or function returning
-- {values=, style=, fill=}. Filled series shade the area below the line with
-- a dim version of their style. All series share one scale: ceiling (number
-- or function) or the visible peak, never below min_ceiling.
function ui.plot(opts)
  local methods = { focusable = false }
  function methods:draw(w, h)
    local series = ui.resolve(self.series, self) or {}
    local columns, rows = w * 2, h * 4
    local low = self.floor or 0
    local high = ui.resolve(self.ceiling, self)
    if not high then
      high = self.min_ceiling or 0
      for _, s in ipairs(series) do
        local values = s.values or {}
        for i = math.max(1, #values - columns + 1), #values do
          if finite(values[i]) then high = math.max(high, values[i]) end
        end
      end
    end
    if high <= low then high = low + 1 end
    -- cells[y][x] = { bits, line series index, fill series index }
    local cells = {}
    for y = 1, h do
      cells[y] = {}
      for x = 1, w do cells[y][x] = { 0, nil, nil } end
    end
    local seen = {}
    local function set(x, dot, index, line)
      local key = x * 4096 + dot
      local cell = cells[h - math.floor(dot / 4)][math.floor(x / 2) + 1]
      if not seen[key] then
        seen[key] = true
        cell[1] = cell[1] + dot_bits[x % 2 + 1][dot % 4 + 1]
      end
      if line then cell[2] = index elseif not cell[2] then cell[3] = index end
    end
    for index, s in ipairs(series) do
      local values = s.values or {}
      local first = math.max(1, #values - columns + 1)
      local offset = columns - (#values - first + 1)
      local previous
      for i = first, #values do
        local v = values[i]
        local x = offset + i - first
        if finite(v) then
          local level = (math.max(low, math.min(high, v)) - low) / (high - low)
          local y = math.floor(level * (rows - 1) + 0.5)
          local from, to = y, y
          if previous then from, to = math.min(previous, y), math.max(previous, y) end
          for dot = from, to do set(x, dot, index, true) end
          if s.fill then
            for dot = 0, from - 1 do set(x, dot, index, false) end
          end
          previous = y
        else
          previous = nil
        end
      end
    end
    local lines = {}
    for y = 1, h do
      local spans = {}
      for x = 1, w do
        local cell = cells[y][x]
        if cell[1] == 0 then
          spans[#spans + 1] = " "
        else
          local s = series[cell[2] or cell[3]]
          local style = s.style or "accent"
          if not cell[2] then style = s.fill_style or ("2;" .. ui.style(style)) end
          spans[#spans + 1] = { braille(cell[1]), style }
        end
      end
      lines[y] = ui.line(w, spans)
    end
    return lines
  end
  return ui.widget(opts, methods)
end

-- Lay out any widget tree inside a rectangle and return its rows, as the app
-- does for its body. Nested focus and the caret are not tracked.
function ui.compose(node, w, h)
  local lines = {}
  if w < 1 or h < 1 then
    for row = 1, math.max(0, h) do lines[row] = "" end
    return lines
  end
  local boxes, positions = {}, {}
  if not ui.resolve(node.hidden, node) then ui.layout(node, boxes, 1, 1, w, h) end
  for _, box in ipairs(boxes) do
    local drawn = box.node:draw(box.w, box.h, false)
    for i = 1, box.h do
      local row = box.y + i - 1
      local gap = box.x - (positions[row] or 1)
      lines[row] = (lines[row] or "") .. string.rep(" ", gap) .. (drawn[i] or string.rep(" ", box.w))
      positions[row] = box.x + box.w
    end
  end
  for row = 1, h do
    lines[row] = (lines[row] or "") .. string.rep(" ", w - (positions[row] or 1) + 1)
  end
  return lines
end

-- A rounded panel with a title in its top border and any widget tree inside.
-- Set on_press to make the whole card a button: click or Enter runs it.
function ui.card(opts)
  local methods = { focusable = opts.on_press ~= nil }
  local function spans(value, self)
    value = ui.resolve(value, self)
    if value == nil then return {} end
    if type(value) == "table" then return value end
    return { { value, "title" } }
  end
  function methods:draw(w, h, focus)
    local border = focus and "focus" or self.border or "divider"
    if w < 6 or h < 3 then
      local lines = { ui.line(w, spans(self.title, self)) }
      local inner = ui.compose(self.body, w, h - 1)
      for i = 1, h - 1 do lines[i + 1] = inner[i] end
      return lines
    end
    local title, right = spans(self.title, self), spans(self.right, self)
    -- Corners and dashes take five cells around the title; the right label adds three.
    local room = w - 5
    local right_width = ui.measure(right)
    if right_width + 3 > room - math.min(ui.measure(title), 8) then right_width = 0 end
    local title_width = math.max(0, math.min(ui.measure(title), room - (right_width > 0 and right_width + 3 or 0)))
    local function edge(n, text) return ui.line(n, { { text, border } }) end
    local parts = { edge(2, "╭─") }
    if title_width > 0 then parts[#parts + 1] = " " .. ui.line(title_width, title) .. " " end
    local used = 2 + (title_width > 0 and title_width + 2 or 0)
    local fill = w - used - 1 - (right_width > 0 and right_width + 3 or 0)
    parts[#parts + 1] = edge(math.max(0, fill), string.rep("─", math.max(0, fill)))
    if right_width > 0 then parts[#parts + 1] = " " .. ui.line(right_width, right) .. edge(2, " ─") end
    parts[#parts + 1] = edge(1, "╮")
    local lines = { table.concat(parts) }
    local pad = self.padding or 1
    local inner = ui.compose(self.body, w - 2 - pad * 2, h - 2)
    local left = ui.line(1 + pad, { { "│", border } })
    local right_edge = ui.line(1 + pad, { { "│", border } }, { align = "right" })
    for i = 1, h - 2 do lines[i + 1] = left .. inner[i] .. right_edge end
    lines[h] = ui.line(w, { { "╰" .. string.rep("─", w - 2) .. "╯", border } })
    return lines
  end
  function methods:handle(key)
    if self.on_press and (key == "click" or key == "open") then
      self:on_press()
      return true
    end
    return false
  end
  return ui.widget(opts, methods)
end
