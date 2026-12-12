local ui = ...
local esc = "\27["
local defaults = {
  text = "39",
  muted = "90",
  title = "1",
  heading = "1;4",
  help_section = "1;33",
  accent = "36",
  focus = "1;96",
  success = "32",
  warning = "33",
  danger = "31",
  info = "34",
  special = "35",
  active = "1;4;36",
  match = "1;4;93",
  selected = "1;97",
  selection = "100",
  search = "7;36",
  cursor = "7",
  text_selection = "30;106",
  divider = "2;90",
  button = "1;7;36",
}
local function color(value, background)
  if type(value) == "number" then
    assert(value >= 0 and value <= 255 and value % 1 == 0, "Expected palette index 0..255")
    return (background and "48;5;" or "38;5;") .. value
  end
  assert(type(value) == "string" and value:match("^#%x%x%x%x%x%x$"), "Expected #RRGGBB")
  return (background and "48;2;" or "38;2;")
    .. table.concat(
      { tonumber(value:sub(2, 3), 16), tonumber(value:sub(4, 5), 16), tonumber(value:sub(6), 16) },
      ";"
    )
end

-- Only trusted style codes reach SGR. Widget data is always plain text.
function ui.style(spec)
  if type(spec) == "table" then
    local codes = {}
    if spec.bold then codes[#codes + 1] = "1" end
    if spec.dim then codes[#codes + 1] = "2" end
    if spec.underline then codes[#codes + 1] = "4" end
    if spec.reverse then codes[#codes + 1] = "7" end
    if spec.fg then codes[#codes + 1] = color(spec.fg) end
    if spec.bg then codes[#codes + 1] = color(spec.bg, true) end
    return table.concat(codes, ";")
  end
  spec = tostring(spec or "text")
  if spec:sub(1, 1) == "#" then return color(spec) end
  if spec:match("^%d[%d;]*$") then return spec end
  assert(ui.theme[spec], "Unknown style " .. spec)
  return ui.theme[spec]
end

function ui.set_theme(overrides)
  local theme = {}
  for key, code in pairs(defaults) do
    theme[key] = code
  end
  for key, spec in pairs(overrides or {}) do
    theme[key] = ui.style(spec)
  end
  ui.theme = theme
  ui.selection = { background = theme.selection, marker = theme.focus, text = theme.selected }
  ui.table_heading_style = theme.heading
end
ui.set_theme()

function ui.text(value)
  if value == nil then return "" end
  return ui.display(tostring(value))
end

-- A span is {text, style}. Plain strings are also accepted.
local function unpack_span(span)
  if type(span) == "table" then return ui.text(span[1]), span[2] end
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

-- Clip before adding SGR. Pad to the entire rectangle so adjacent widgets align.
function ui.line(columns, spans, options)
  if columns <= 0 then return "" end
  local opts = options or {}
  local base = opts.background and ui.style(opts.background)
  local out, used = {}, 0
  for _, span in ipairs(spans) do
    if used >= columns then break end
    local text, style = unpack_span(span)
    local fitted = ui.fit_head(text, columns - used)
    if fitted ~= "" then
      local code = ui.style(style or opts.style)
      out[#out + 1] = ui.paint(code .. (base and ";" .. base or ""), fitted)
      used = used + ui.width(fitted)
    end
    if fitted ~= text then break end
  end
  local left = opts.align == "right" and columns - used
    or opts.align == "center" and math.floor((columns - used) / 2)
    or 0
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
