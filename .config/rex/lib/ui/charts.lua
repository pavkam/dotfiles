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
    local chips = ui.resolve(self.chips, self, w, h) or {}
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
    if self.on_sample then
      local n = #(series[1] and series[1].values or {})
      self.sample_at = function(x)
        if n == 0 then return end
        if self.stretch and n < columns then
          return 1 + math.floor((x * 2 - 1.5) * (n - 1) / (columns - 1) + 0.5)
        end
        return n - columns + x * 2
      end
    end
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
    -- Test the dot's bit in its cell instead of a seen-set: large integer
    -- table keys are slow and memory-hungry on some Lua hosts.
    local function set(x, dot, index, line)
      local cell = cells[h - math.floor(dot / 4)][math.floor(x / 2) + 1]
      local bit = dot_bits[x % 2 + 1][dot % 4 + 1]
      if math.floor(cell[1] / bit) % 2 == 0 then cell[1] = cell[1] + bit end
      if line then cell[2] = index elseif not cell[2] then cell[3] = index end
    end
    for index, s in ipairs(series) do
      local values = s.values or {}
      -- stretch: a history shorter than the plot spans its full width, resampled
      -- linearly, so a fresh plot is never a sliver at one edge.
      if self.stretch and #values >= 1 and #values < columns then
        local n, wide = #values, {}
        for x = 0, columns - 1 do
          local t = n == 1 and 0 or x / (columns - 1) * (n - 1)
          local i = math.floor(t)
          local a, b = values[i + 1], values[math.min(n, i + 2)]
          wide[x + 1] = (finite(a) and finite(b)) and a + (b - a) * (t - i) or a
        end
        values = wide
      end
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
  return lines, boxes
end

-- Route a click through the same composed card boxes used to draw the charts.
function ui.chart_click(boxes, y, x)
  for _, box in ipairs(boxes or {}) do
    local row, col = y - box.y + 1, x - box.x + 1
    if row >= 1 and row <= box.h and col >= 1 and col <= box.w then
      local node = box.node
      if node.child_boxes then
        local pad = box.w >= 6 and box.h >= 3 and (node.padding or 1) + 1 or 0
        return ui.chart_click(node.child_boxes, row - 1, col - pad)
      end
      if node.on_sample and node.sample_at then
        local i = node.sample_at(col)
        if i and i >= 1 then node.on_sample(i) return true end
      end
      break
    end
  end
  return false
end

-- A rounded panel with a title in its top border and any widget tree inside.
-- Set on_press to make the whole card a button: click or Enter runs it.
function ui.card(opts)
  local methods = { focusable = opts.on_press ~= nil }
  local function spans(value, self)
    value = ui.resolve(value, self)
    if value == nil then return {} end
    if type(value) == "table" then return value end
    -- Card titles use the shared section heading style.
    return { { value, "help_section" } }
  end
  function methods:draw(w, h, focus)
    local border = focus and "border_focus" or self.border or "border"
    if w < 6 or h < 3 then
      local lines = { ui.line(w, spans(self.title, self)) }
      local inner
      inner, self.child_boxes = ui.compose(self.body, w, h - 1)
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
    local inner
    inner, self.child_boxes = ui.compose(self.body, w - 2 - pad * 2, h - 2)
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

-- Data visualisation: meters, gauges and sparklines with 1/8-cell precision.
-- Ramped values take chart_1 (low) to chart_4 (high) from the theme, so the
-- colour reports magnitude rather than role.
local eighths = { "▏", "▎", "▍", "▌", "▋", "▊", "▉" }
local ramp_roles = { "chart_1", "chart_2", "chart_3", "chart_4" }

local function clamp01(v)
  if not finite(v) then return 0 end
  return math.max(0, math.min(1, v))
end

-- Theme role for a fraction 0..1 of the sequential load ramp.
function ui.ramp_style(fraction)
  local role = ramp_roles[math.min(#ramp_roles, math.floor(clamp01(fraction) * #ramp_roles) + 1)]
  return ui.theme[role] and role or "accent"
end

-- The track is a faint rule; 16-colour terminals cannot dim reliably, so they
-- get a light shade that still reads as empty space.
function ui.meter_track()
  return ui.color_depth() <= 16 and "░" or "─"
end

-- A bar with its percentage in the middle. The fill continues behind the
-- digits as a reversed cell, so its colour matches the blocks beside it. A cell
-- under a digit cannot show eighths and counts as filled from the half.
-- Below five cells the label would hide the bar and is left out.
local function inside_spans(width, f, full, part, style, opts)
  -- Started work never reads 0%, and only finished work reads 100%.
  local value = f >= 1 and 100 or f <= 0 and 0 or math.max(1, math.min(99, math.floor(f * 100 + 1e-9)))
  local label = width >= 5 and value .. "%" or ""
  local first = math.floor((width - #label) / 2)
  local code = ui.style(style)
  local reversed = (code == "" and "" or code .. ";") .. "7"
  local track, track_style = opts.track == false and " " or "░", opts.track_style or "faint"
  local spans = {}
  for i = 1, width do
    local digit = i > first and i <= first + #label and label:sub(i - first, i - first)
    local text, ink
    if digit then
      text, ink = digit, (i <= full or i == full + 1 and part >= 4) and reversed or "text"
    elseif i <= full then text, ink = "█", style
    elseif i == full + 1 and part > 0 then text, ink = eighths[part], style
    else text, ink = track, track_style end
    local last = spans[#spans]
    if last and last[2] == ink then last[1] = last[1] .. text else spans[#spans + 1] = { text, ink } end
  end
  return spans
end

-- Bar spans for a table row, tree or document. opts.style colours the fill
-- (default accent), opts.ramp colours it by value, opts.done colours a full
-- bar (for example "success" for finished work), opts.track = false leaves
-- the empty part blank. Any value above zero shows at least an eighth, and
-- the bar fills its last cell only at 1. opts.inside centres the percentage
-- in the bar over a shaded track.
function ui.meter_spans(width, fraction, opts)
  opts = opts or {}
  width = math.max(0, math.floor(width or 0))
  if width == 0 then return {} end
  local f = clamp01(fraction)
  local total = width * 8
  local units = f >= 1 and total or math.floor(f * total + 0.5)
  if f > 0 and units == 0 then units = 1 end
  if f < 1 and units >= total then units = total - 1 end
  local full, part = math.floor(units / 8), units % 8
  local style = (f >= 1 and opts.done) or (opts.ramp and ui.ramp_style(f)) or opts.style or "accent"
  if opts.inside then return inside_spans(width, f, full, part, style, opts) end
  local spans = {}
  local bar = string.rep("█", full) .. (part > 0 and eighths[part] or "")
  if bar ~= "" then spans[1] = { bar, style } end
  local rest = width - full - (part > 0 and 1 or 0)
  if rest > 0 then
    spans[#spans + 1] = opts.track == false and string.rep(" ", rest)
      or { string.rep(ui.meter_track(), rest), opts.track_style or "faint" }
  end
  return spans
end

local function percent(fraction)
  return string.format("%d%%", math.floor(clamp01(fraction) * 100 + 0.5))
end

-- A labelled bar: "CPU ▕████▍     ▏ 42%". label sits left in label_width
-- cells (default: its own width), value is the right text (default the
-- percent). Brackets are dropped below 12 cells, the label below 8, so the bar
-- and value survive in narrow sidebars.
function ui.gauge_spans(width, fraction, opts)
  opts = opts or {}
  local value = opts.value
  if value == nil then value = percent(fraction) end
  value = ui.text(value)
  local label = opts.label and ui.text(opts.label) or ""
  local spans = {}
  local label_width = opts.label_width or ui.width(label)
  local value_width = opts.value_width or ui.width(value)
  if width < 8 then label_width = 0 end
  local brackets = width >= 12 and opts.brackets ~= false
  local room = width - (label_width > 0 and label_width + 1 or 0) - (value_width > 0 and value_width + 1 or 0)
    - (brackets and 2 or 0)
  if room < 1 then value_width, room = 0, room + ui.width(value) + 1 end
  if label_width > 0 then
    spans[#spans + 1] = { ui.fit_head(label, label_width) .. string.rep(" ", label_width - math.min(label_width, ui.width(label))) .. " ",
      opts.label_style or "muted" }
  end
  room = math.max(0, width - ui.measure(spans) - (value_width > 0 and value_width + 1 or 0) - (brackets and 2 or 0))
  if brackets then spans[#spans + 1] = { "▕", "faint" } end
  for _, span in ipairs(ui.meter_spans(room, fraction, { style = opts.style, ramp = opts.ramp, done = opts.done,
    track = not brackets and opts.track })) do spans[#spans + 1] = span end
  if brackets then spans[#spans + 1] = { "▏", "faint" } end
  if value_width > 0 then
    local text = ui.fit_head(value, value_width)
    spans[#spans + 1] = { " " .. string.rep(" ", value_width - ui.width(text)) .. text, opts.value_style or "title" }
  end
  return spans
end

local function single_row(opts, render)
  return ui.widget(opts, { focusable = false, draw = function(self, w, h)
    local lines = { ui.line(w, render(self, w)) }
    for i = 2, h do lines[i] = ui.line(w, {}) end
    return lines
  end })
end

-- ui.meter{ value = fraction or function, ramp, style, done, percent = true }
function ui.meter(opts)
  return single_row(opts, function(self, w)
    local f = ui.resolve(self.value, self) or 0
    if self.animate ~= false then f = ui.animate_value(self, f) end
    local label = self.percent and w >= 9 and " " .. string.format("%4s", percent(f)) or ""
    local spans = ui.meter_spans(w - ui.width(label), f, self)
    if label ~= "" then spans[#spans + 1] = { label, "title" } end
    return spans
  end)
end

-- ui.gauge{ label, value = fraction or function, detail = text or function, ramp, ... }
function ui.gauge(opts)
  return single_row(opts, function(self, w)
    local f = ui.resolve(self.value, self) or 0
    if self.animate ~= false then f = ui.animate_value(self, f) end
    return ui.gauge_spans(w, f, { label = ui.resolve(self.label, self), value = ui.resolve(self.detail, self, f),
      label_width = self.label_width, value_width = self.value_width, ramp = self.ramp, style = self.style,
      done = self.done, brackets = self.brackets })
  end)
end

-- Sparkline spans, oldest first and right-anchored: never wider than width.
-- opts.ceiling fixes the scale, opts.ramp colours each bar by its level,
-- opts.style colours the line otherwise.
local levels = { "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" }
function ui.spark_spans(samples, width, opts)
  opts = opts or {}
  width = math.max(0, math.floor(width or 0))
  samples = samples or {}
  local start = math.max(1, #samples - width + 1)
  local ceiling = opts.ceiling
  if not ceiling then
    ceiling = 0
    for i = start, #samples do if finite(samples[i]) then ceiling = math.max(ceiling, samples[i]) end end
  end
  local spans = {}
  local pad = width - (#samples - start + 1)
  if pad > 0 then spans[1] = string.rep(" ", pad) end
  for i = start, #samples do
    local v = finite(samples[i]) and math.max(0, samples[i]) or 0
    local f = ceiling > 0 and math.min(1, v / ceiling) or 0
    local level = math.ceil(f * #levels)
    if level == 0 then spans[#spans + 1] = { "·", "faint" }
    else spans[#spans + 1] = { levels[level], opts.ramp and ui.ramp_style(f) or opts.style or "accent" } end
  end
  return spans
end

-- A one-row braille line, two samples per cell, newest at the right edge.
-- Each cell takes the ramp colour of its higher sample when opts.ramp is set.
function ui.braille_spark(samples, width, opts)
  opts = opts or {}
  width = math.max(0, math.floor(width or 0))
  samples = samples or {}
  local columns = width * 2
  local first = math.max(1, #samples - columns + 1)
  local ceiling = opts.ceiling
  if not ceiling then
    ceiling = 0
    for i = first, #samples do if finite(samples[i]) then ceiling = math.max(ceiling, samples[i]) end end
  end
  local offset = columns - (#samples - first + 1)
  local bits, peak = {}, {}
  local previous
  for i = first, #samples do
    local x = offset + i - first
    local cell = math.floor(x / 2) + 1
    local v = samples[i]
    if finite(v) then
      local f = ceiling > 0 and math.max(0, math.min(1, v / ceiling)) or 0
      local y = math.floor(f * 3 + 0.5)
      local from, to = y, y
      if previous then from, to = math.min(previous, y), math.max(previous, y) end
      for dot = from, to do
        local bit = dot_bits[x % 2 + 1][dot + 1]
        local have = bits[cell] or 0
        if math.floor(have / bit) % 2 == 0 then bits[cell] = have + bit end
      end
      peak[cell] = math.max(peak[cell] or 0, f)
      previous = y
    else
      previous = nil
    end
  end
  local spans = {}
  for cell = 1, width do
    if bits[cell] then
      spans[#spans + 1] = { braille(bits[cell]), opts.ramp and ui.ramp_style(peak[cell]) or opts.style or "accent" }
    else
      spans[#spans + 1] = " "
    end
  end
  return spans
end

-- Text and plots share the same clipping and sizing inside and outside cards.
function ui.rows(render, opts)
  return ui.widget(opts, {
    draw = function(_, w, h)
      local rows, lines = render(w, h) or {}, {}
      for i = 1, h do
        local row = rows[i] or {}
        lines[i] = ui.line(w, type(row) == "string" and { row } or row)
      end
      return lines
    end,
  })
end

-- Keep tick labels on their sample, pulling the outer labels inside the plot.
function ui.chart_axis(width, count, labels, bar_gap)
  local spans, used = {}, 0
  local final = count > 1 and labels(count, width)
  local last = final and width - ui.width(final)
  for i = 1, count do
    local label, style = labels(i, width)
    if label then
      local size = ui.width(label)
      local center = bar_gap and (i - 0.5) * (width + bar_gap) / count - bar_gap / 2
        or (i - 1) * (width - 1) / math.max(1, count - 1) + 0.5
      local left = math.min(width - size, math.max(0, math.floor(center - size / 2 + 0.5)))
      if left >= used and (used == 0 or left > used) and (i == count or not last or left + size < last) then
        spans[#spans + 1] = { string.rep(" ", left - used) .. label, style or "muted" }
        used = left + size
      end
    end
  end
  return spans
end

-- Equal time bins share the available width, including any spare cells.
function ui.bar_chart(opts)
  local chart
  chart = ui.rows(function(w, h)
    local values = ui.resolve(opts.values) or {}
    local n = #values
    chart.sample_at = nil
    if n == 0 then return {} end
    local gap = math.min(ui.resolve(opts.gap, w) or 1, math.max(0, math.floor((w - n) / math.max(1, n - 1))))
    if opts.on_sample then
      chart.sample_at = function(x)
        local i = math.ceil(x * n / (w + gap))
        if x <= math.floor(i * (w + gap) / n) - gap then return i end
      end
    end
    local rows = {}
    local labels = h > 1 and opts.labels and ui.chart_axis(w, n, opts.labels, gap)
    local axis = labels and #labels > 0
    for y, bars in ipairs(ui.sparkbars(values, n, h - (axis and 1 or 0), ui.resolve(opts.ceiling))) do
      local spans, i = {}, 0
      for glyph in bars:gmatch(ui.utf8_char) do
        local first = math.floor(i * (w + gap) / n)
        i = i + 1
        local size = math.floor(i * (w + gap) / n) - first - gap
        local style = ui.resolve(opts.style, i, values[i]) or "accent"
        spans[#spans + 1] = { string.rep(glyph, size) .. (i < n and string.rep(" ", gap) or ""), style }
      end
      rows[y] = spans
    end
    if axis then rows[h] = labels end
    return rows
  end, { on_sample = opts.on_sample })
  return chart
end

function ui.stats_card(title, rows, height)
  return ui.card{ title = title, height = height, body = ui.rows(rows) }
end

function ui.chart_card(title, series, caption, opts)
  opts = opts or {}
  return ui.card{ title = title, weight = opts.weight, body = ui.column{
    ui.plot{ series = series, ceiling = opts.ceiling, min_ceiling = opts.min_ceiling, stretch = true },
    ui.rows(function()
      local values = series()[1].values
      local peak = 0
      for _, v in ipairs(values) do if v == v then peak = math.max(peak, v) end end
      return { { { caption(peak, #values, values[#values]), "muted" } } }
    end, { height = 1 }),
  } }
end

-- A seeded wall of chips. Callers provide labels, palette weights and
-- normalized readings. The widget owns timing, interpolation and drawing.
-- Integer hashing that stays exact in doubles. A chip's numbers come from its
-- place on the wall and the seed, so they never change until the seed does.
local M31 = 2147483647
local function mix(x)
  x = (x * 48271 + 12345) % M31
  x = (x * 48271 + 67891) % M31
  return (x * 69621) % M31
end
local function H(a, b, c, d)
  local h = mix(math.floor(a or 0) % M31 + 1)
  h = mix((h + math.floor(b or 0) * 7919) % M31)
  h = mix((h + math.floor(c or 0) * 104729) % M31)
  return mix((h + math.floor(d or 0) * 15485863) % M31)
end
local function U(h) return (h % 16777216) / 16777216 end
local function hash_text(s)
  local h = 5381
  for i = 1, #s do h = (h * 33 + s:byte(i)) % M31 end
  return h
end

local two_pi = 2 * math.pi

local function shape_of(seed)
  local function range(k, lo, hi) return lo + (hi - lo) * U(H(seed, k)) end
  return {
    a1 = range(1, 0.8, 2.2), a2 = range(2, 0.8, 2.2), a3 = range(3, 1, 3), a4 = range(4, 1, 3),
    p1 = range(5, 0, two_pi), p2 = range(6, 0, two_pi), p3 = range(7, 0, two_pi),
    cx = range(8, 0.38, 0.62), cy = range(9, 0.38, 0.6), sx = range(10, 0.14, 0.24), sy = range(11, 0.2, 0.34),
  }
end

-- How lit a point of the wall is: a few waves and a drifting blob.
local function field(s, u, v, phase, detail)
  local f = 0.55 * math.sin(s.a1 * u * two_pi + s.p1 + 0.9 * phase) * math.cos(s.a2 * v * two_pi + s.p2 - 0.6 * phase)
  f = f + 0.35 * math.sin((s.a3 * u + s.a4 * v) * two_pi + s.p3 + 0.5 * phase)
  local cx = s.cx + 0.08 * math.sin(0.35 * phase + s.p3)
  local cy = s.cy + 0.06 * math.cos(0.27 * phase + s.p1)
  local dx, dy = (u - cx) / s.sx, (v - cy) / s.sy
  f = f + 1.2 * math.exp(-(dx * dx + dy * dy))
  return f + detail * math.sin(17 * u + 11 * v + 2 * phase)
end

local function pick_lit(weights, roll)
  local total = 0
  for i = 1, 5 do total = total + weights[i] end
  local at = roll * total
  for i = 1, 5 do
    if at < weights[i] then return i end
    at = at - weights[i]
  end
  return 5
end

local wall = { focusable = false, transitions = false }

function ui.chip_wall(opts)
  opts.state = { clock = 0, phase = 0, weights = {} }
  return ui.widget(opts, wall)
end

function wall:reroll()
  self.seed = H(self.seed or 1, math.floor(os.clock() * 1000))
  self.shape = shape_of(self.seed)
end

local function wall_frame(self, w, h, now)
  local st, lines, sample = self.state, {}, self.sample
  if not sample or w < 4 then
    for y = 1, h do
      lines[y] = ui.line(w, y == math.floor(h / 2) and { { self.empty or "Loading…", "muted" } } or {}, { align = "center" })
    end
    return lines
  end
  local dt = st.last and math.max(0, math.min(now - st.last, 0.25)) or 0
  local moving = ui.motion_enabled() and not self.paused
  st.last = now
  local k = moving and 1 - math.exp(-dt / 0.7) or 1
  local function ease(value, target)
    if not value then return target end
    return value + (target - value) * k
  end
  for _, name in ipairs({ "speed", "detail", "intensity", "churn" }) do
    st[name] = ease(st[name], sample[name] or 0)
  end
  for i, weight in ipairs(sample.weights) do st.weights[i] = ease(st.weights[i], weight) end
  if moving then
    st.clock = st.clock + dt
    st.phase = st.phase + dt * (0.25 + 0.9 * st.speed)
  end
  local kinds, shape = self.colors, self.shape
  local scan = (st.clock * (0.05 + 0.1 * st.speed)) % 1
  local speed = 1 + st.churn
  local detail = 0.3 * st.detail
  for row = 1, h do
    local v = (row - 0.5) / h
    local spans, x, k = {}, 0, 0
    while x < w do
      local id = H(st.seed, row, k)
      k = k + 1
      local size = math.min(3 + id % 6, w - x)
      if size < 2 then break end
      local x0 = x
      local u = (x0 + size / 2) / w
      local period = 0.6 + 2.2 * U(H(id, 1))
      local offset = U(H(id, 2)) * period
      local tick = math.floor((st.clock * speed + offset) / period)
      local roll = H(id, tick, 3)
      local threshold = 0.56 - st.intensity
      local sweeping = math.abs(u - scan) < 0.03
      local lit = sweeping or field(shape, u, v, st.phase, detail) > threshold
      local kind = 6
      if lit then kind = sweeping and 3 or pick_lit(st.weights, U(roll)) end
      if x0 > 0 then spans[#spans + 1] = " " end
      if lit or U(H(roll, 5)) < 0.3 then
        local label = ""
        local fit = lit and self.fits and self.fits[math.min(8, size - 2)]
        if fit and #fit > 0 then label = fit[H(roll, 9) % #fit + 1] end
        for _, span in ipairs(ui.chip(label, kinds[kind], size)) do spans[#spans + 1] = span end
      else
        spans[#spans + 1] = string.rep(" ", size)
      end
      x = x0 + size + 1
    end
    lines[row] = ui.line(w, spans)
  end
  return lines
end

function wall:draw(w, h)
  local sample = self.data()
  self.sample, self.paused = sample, ui.resolve(self.pause, self)
  if sample and not self.seed then
    self.seed = hash_text(tostring(sample.seed or ""))
    self.shape = shape_of(self.seed)
  end
  if sample and (not self.fits or self.revision ~= sample.revision) then
    self.fits, self.revision = {}, sample.revision
    for room = 1, 8 do
      local fit = {}
      for _, label in ipairs(sample.labels or {}) do
        local width = ui.width(label)
        if width <= room and width * 2 >= room - 1 then fit[#fit + 1] = label end
      end
      self.fits[room] = fit
    end
  end
  self.lines = wall_frame(self, w, h, os.clock())
  return self.lines
end

function wall:overlay(lines, now, box)
  if not self.sample or self.paused or not ui.motion_enabled() then return false end
  local interval = 0.1
  if now >= self.state.last + interval then self.lines = wall_frame(self, box.w, box.h, now) end
  for i = 1, box.h do lines[i] = self.lines[i] end
  return self.state.last + interval
end
