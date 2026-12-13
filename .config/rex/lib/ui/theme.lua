local ui = ...
local esc = "\27["
-- Rex resolves these ANSI slots in the displaying terminal, including over SSH.
ui.palette = {}
for i, name in ipairs({ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" }) do
  ui.palette[name], ui.palette["bright_" .. name] = i - 1, i + 7
end
local defaults = {
  text = "39",
  bright = "bright_white",
  muted = "bright_black",
  title = { bold = true },
  -- Underline is reserved for accelerators and links.
  heading = { bold = true },
  table_heading = { bold = true, fg = "bright_black" },
  help_section = { bold = true },
  faint = { dim = true, fg = "bright_black" },
  -- Panels, cards and dialogs. 16-colour terminals get no fill and rely on a border.
  raised = { bg256 = 236 },
  selection_inactive = { bg = "black", bg256 = 235 },
  border = { dim = true, fg = "bright_black" },
  border_focus = "cyan",
  -- Footer and help key ink. Only destructive keys use danger instead.
  key = { bold = true, fg = "cyan" },
  -- Sequential load ramp, low to high.
  chart_1 = { dim = true, fg = "cyan" },
  chart_2 = "cyan",
  chart_3 = "yellow",
  chart_4 = "red",
  -- Categorical series.
  series_1 = "cyan",
  series_2 = "magenta",
  series_3 = "yellow",
  series_4 = "green",
  series_5 = "blue",
  series_6 = "bright_red",
  accent = "cyan",
  accelerator = { bold = true, underline = true, fg = "bright_yellow", bg = "black" },
  focus = { bold = true, fg = "bright_cyan" },
  success = "green",
  warning = "yellow",
  danger = "red",
  info = "blue",
  special = "magenta",
  active = { bold = true, underline = true, fg = "cyan" },
  match = { bold = true, underline = true, fg = "bright_yellow" },
  selected = { bold = true, fg = "bright_white" },
  selected_muted = "white",
  selection = { bg = "bright_black" },
  tab_text = "black",
  tab_background = { bg = "bright_cyan" },
  search = { reverse = true, fg = "cyan" },
  cursor = { reverse = true },
  text_selection = { fg = "black", bg = "bright_cyan" },
  divider = { dim = true, fg = "bright_black" },
  button = { bold = true, reverse = true, fg = "cyan" },
}
local function color(value, background)
  local slot = ui.palette[value]
  if slot then return tostring((slot < 8 and 30 or 90) + slot % 8 + (background and 10 or 0)) end
  if type(value) == "number" then
    assert(value >= 0 and value <= 255 and value % 1 == 0, "Expected palette index 0..255")
    return (background and "48;5;" or "38;5;") .. value
  end
  assert(type(value) == "string" and value:match("^#%x%x%x%x%x%x$"), "Expected a palette name, index or #RRGGBB")
  return (background and "48;2;" or "38;2;")
    .. table.concat(
      { tonumber(value:sub(2, 3), 16), tonumber(value:sub(4, 5), 16), tonumber(value:sub(6), 16) },
      ";"
    )
end

-- 16, 256 or 24 (truecolor). REX_COLOR_DEPTH overrides the terminal's own report.
local depth
function ui.color_depth()
  if depth then return depth end
  local getenv = os and os.getenv or function() end
  local forced = tonumber(getenv("REX_COLOR_DEPTH") or "")
  local colorterm, term = (getenv("COLORTERM") or ""):lower(), (getenv("TERM") or ""):lower()
  if forced == 16 or forced == 256 or forced == 24 then depth = forced
  elseif colorterm == "truecolor" or colorterm == "24bit" or term:find("direct", 1, true) then depth = 24
  elseif term:find("256color", 1, true) then depth = 256
  else depth = 16 end
  return depth
end

-- Pick the richest variant the terminal supports: fg24, then fg256, then fg.
local function tier(spec, key)
  local d = ui.color_depth()
  if d == 24 and spec[key .. "24"] ~= nil then return spec[key .. "24"] end
  if d ~= 16 and spec[key .. "256"] ~= nil then return spec[key .. "256"] end
  return spec[key]
end

-- Only trusted style codes reach SGR. Widget data is always plain text.
function ui.style(spec)
  if type(spec) == "table" then
    local codes = {}
    if spec.bold then codes[#codes + 1] = "1" end
    if spec.dim then codes[#codes + 1] = "2" end
    if spec.underline then codes[#codes + 1] = "4" end
    if spec.reverse then codes[#codes + 1] = "7" end
    local fg, bg = tier(spec, "fg"), tier(spec, "bg")
    if fg then codes[#codes + 1] = color(fg) end
    if bg then codes[#codes + 1] = color(bg, true) end
    return table.concat(codes, ";")
  end
  spec = tostring(spec or "text")
  if ui.palette[spec] or spec:sub(1, 1) == "#" then return color(spec) end
  if spec:match("^%d[%d;]*$") then return spec end
  assert(ui.theme[spec], "Unknown style " .. spec)
  return ui.theme[spec]
end

local status_backgrounds = { "tab_background", "selection" }
local status_inks = { "tab_text", "selected" }
local status_fills = {}

-- Pass 16, 256 or 24 to force a colour tier (nil detects it again), then rebuild the theme.
function ui.set_color_depth(value, overrides)
  assert(value == nil or value == 16 or value == 256 or value == 24, "Expected a colour depth of 16, 256 or 24")
  depth = value
  ui.set_theme(overrides or ui.theme_overrides)
end

function ui.set_theme(overrides)
  ui.theme_overrides = overrides
  local theme = {}
  for key, spec in pairs(defaults) do theme[key] = ui.style(spec) end
  for key, spec in pairs(overrides or {}) do
    theme[key] = ui.style(spec)
  end
  ui.theme = theme
  for i, role in ipairs(status_backgrounds) do
    local spec = (overrides or {})[role] or defaults[role]
    status_fills[i] = type(spec) == "table" and spec.bg or nil
  end
  ui.selection = { background = theme.selection, marker = theme.focus, text = theme.selected,
    edge = status_fills[2] and color(status_fills[2]) or theme.muted }
  ui.table_heading_style = theme.table_heading
end
ui.set_theme()

function ui.text(value)
  if value == nil then return "" end
  return ui.display(tostring(value))
end

-- An opaque span keeps its own background inside a filled row.
local function unpack_span(span)
  if type(span) == "table" then return ui.text(span[1]), span[2], span.opaque end
  return ui.text(span)
end

function ui.measure(spans)
  local n = 0
  for _, span in ipairs(spans) do
    local text = unpack_span(span)
    n = n + ui.width(text)
  end
  return n
end

-- The solid join takes its ink from the preceding fill and its background
-- from the following fill. Later fields use a thin chevron on the terminal.
function ui.statusline(columns, segments, icons, divider)
  local fields, remaining = {}, columns
  for _, segment in ipairs(segments) do
    local label = ui.text(segment.text)
    if label ~= "" then
      local join = #fields > 0 and 1 or 0
      local room = remaining - join
      local size = ui.width(label)
      if room <= 0 or (join > 0 and room < math.min(6, size)) then break end
      local fit = segment.tail and ui.fit_tail or ui.fit_head
      label = fit(label, room)
      fields[#fields + 1] = { label = label, icon = segment.icon, style = segment.style }
      remaining = room - ui.width(label)
      if size > room then break end
    end
  end
  local cap = status_fills[#fields] and remaining > 0
  if cap then remaining = remaining - 1 end
  local left_cap = divider and #fields > 0 and remaining > 0
  if left_cap then remaining = remaining - 1 end
  for _, field in ipairs(fields) do
    local icon = icons ~= false and ui.text(field.icon) or ""
    if icon ~= "" and remaining >= ui.width(icon) + 1 then
      field.label = icon .. " " .. field.label
      remaining = remaining - ui.width(icon) - 1
    end
  end
  local out = {}
  for i, field in ipairs(fields) do
    local fill = status_fills[i]
    if remaining >= 2 then
      field.label = " " .. field.label .. " "
      remaining = remaining - 2
    end
    local ink = ui.style(status_inks[i] or field.style)
    if status_backgrounds[i] then ink = ink .. ";" .. ui.theme[status_backgrounds[i]] end
    out[#out + 1] = ui.paint(ink, field.label)
    if i < #fields or cap then
      local join = icons == false and "›" or fill and "" or ""
      local edge = fill and ui.style{ fg = fill } or ui.theme.muted
      if i < #fields and status_backgrounds[i + 1] then edge = edge .. ";" .. ui.theme[status_backgrounds[i + 1]] end
      out[#out + 1] = ui.paint(edge, join)
    end
  end
  if divider then
    local rule = ui.line(remaining, { string.rep("─", remaining) }, { style = divider })
    local tip = left_cap and ui.paint(status_fills[1] and color(status_fills[1]) or ui.theme.muted,
      icons == false and "‹" or "") or ""
    return rule .. tip .. table.concat(out)
  end
  return table.concat(out) .. string.rep(" ", math.max(0, remaining))
end

function ui.align_offset(align, spare)
  if spare <= 0 then return 0 end
  if align == "right" then return spare end
  if align == "center" then return math.floor(spare / 2) end
  return 0
end

-- Clip before adding SGR. Pad to the entire rectangle so adjacent widgets align.
function ui.line(columns, spans, options)
  if columns <= 0 then return "" end
  local opts = options or {}
  local base = opts.background and ui.style(opts.background)
  local out, used = {}, 0
  for _, span in ipairs(spans) do
    if used >= columns then break end
    local text, style, opaque = unpack_span(span)
    local fitted = ui.fit_head(text, columns - used)
    if fitted ~= "" then
      local code = ui.style(style or opts.style)
      -- Muted ink and the row fill share the same terminal slot.
      if base == ui.theme.selection and (code == ui.theme.muted or code == ui.theme.divider) then
        code = ui.theme.selected_muted
      end
      if opts.bold and code:match("^%d+") ~= "1" then code = "1;" .. code end
      out[#out + 1] = ui.paint(code .. (base and not opaque and ";" .. base or ""), fitted)
      used = used + ui.width(fitted)
    end
    if fitted ~= text then break end
  end
  local left = ui.align_offset(opts.align, columns - used)
  local function pad(n)
    local spaces = string.rep(" ", n)
    return base and n > 0 and esc .. base .. "m" .. spaces .. esc .. "0m" or spaces
  end
  return pad(left) .. table.concat(out) .. pad(columns - used - left)
end

function ui.resolve(value, ...)
  if type(value) == "function" then return value(...) end
  return value
end

function ui.widget(options, methods) return setmetatable(options or {}, { __index = methods }) end
