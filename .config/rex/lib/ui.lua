local bundled = ...
local launch_bundle = type(bundled) == "table" and rex.args
local ui = { remote = not not launch_bundle }
-- The same manifest drives local loading and remote source bundling.
local modules = {
  "theme", "motion", "text", "compose", "effects", "refresh", "query", "controls",
  "preferences", "collection", "navigation", "editor", "search", "document", "files", "help",
  "selection", "agent", "notify", "panes", "split", "app", "charts", "host", "forms",
  "operation", "folders",
}
local esc = "\27"
local module_path = (debug.getinfo(1, "S").source:gsub("^@", ""))

local function display(text)
  text = text:gsub("[%z\1-\31\127]", "?")
  return (text:gsub("[\128-\255][\128-\191]*", function(char)
    local lead, next_byte = char:byte(1, 2)
    if lead < 194 or lead > 244 then return "?" end
    local size = lead < 224 and 2 or (lead < 240 and 3 or 4)
    if #char ~= size then return "?" end
    if (lead == 194 and next_byte < 160)
      or (lead == 224 and next_byte < 160) or (lead == 237 and next_byte >= 160)
      or (lead == 240 and next_byte < 144) or (lead == 244 and next_byte >= 144) then return "?" end
    return char
  end))
end

local function paint(style, text, background)
  return esc .. "[" .. style .. "m" .. text .. esc .. "[" .. (background and "0;" .. background or "0") .. "m"
end

local utf8_char = "[%z\1-\127\194-\244][\128-\191]*"

local function char_width(char)
  local a, b, c, d = char:byte(1, 4)
  local code = a
  if d then
    code = (a % 8) * 262144 + (b % 64) * 4096 + (c % 64) * 64 + d % 64
  elseif c then
    code = (a % 16) * 4096 + (b % 64) * 64 + c % 64
  elseif b then
    code = (a % 32) * 64 + b % 64
  end
  if (code >= 0x0300 and code <= 0x036f) or code == 0x200d
    or (code >= 0x1f3fb and code <= 0x1f3ff)
    or (code >= 0xfe00 and code <= 0xfe0f) then return 0 end
  if (code >= 0x1100 and code <= 0x115f)
    or (code >= 0x2e80 and code <= 0xa4cf)
    or (code >= 0xac00 and code <= 0xd7a3)
    or (code >= 0xf900 and code <= 0xfaff)
    or (code >= 0xff01 and code <= 0xff60)
    or (code >= 0x1f300 and code <= 0x1faff)
    or (code >= 0x20000 and code <= 0x3fffd) then return 2 end
  return 1
end

local function width(text)
  -- Plain ASCII is one cell per byte; skip the per-character walk.
  if not text:find("[\128-\255]") then return #text end
  local cells = 0
  for char in text:gmatch(utf8_char) do cells = cells + char_width(char) end
  return cells
end

local function fit_tail(text, max_width)
  if max_width <= 0 then return "" end
  local cells = width(text)
  if cells <= max_width then return text end
  local start = 1
  for char in text:gmatch(utf8_char) do
    cells = cells - char_width(char)
    start = start + #char
    if cells < max_width then return "…" .. text:sub(start) end
  end
  return "…"
end

local function go_to(row, column)
  return esc .. "[" .. row .. ";" .. column .. "H"
end

-- Split text at a separator (newline by default) with plain finds. Pattern
-- iterators such as gmatch copy the whole subject at each step on some Lua
-- hosts, so parse large command output with this. Empty pieces are skipped
-- unless keep_empty is set.
function ui.lines(text, separator, keep_empty)
  separator = separator or "\n"
  local out, at, size, step = {}, 1, #(text or ""), #separator
  while at <= size do
    local stop = text:find(separator, at, true)
    local piece = text:sub(at, (stop or size + 1) - 1)
    if keep_empty or piece ~= "" then out[#out + 1] = piece end
    if not stop then break end
    at = stop + step
  end
  if keep_empty and size > 0 and text:sub(-step) == separator then out[#out + 1] = "" end
  return out
end

function ui.fit_head(text, columns, pad)
  if not text:find("[\128-\255]") then
    if #text > columns then text = columns > 0 and text:sub(1, columns - 1) .. "…" or "" end
    return text .. (pad and string.rep(" ", math.max(0, columns - #text)) or "")
  end
  local parts, widths, cells = {}, {}, 0
  for char in text:gmatch(utf8_char) do
    local size = char_width(char)
    if cells + size > columns then
      while cells >= columns and #parts > 0 do
        cells = cells - table.remove(widths)
        table.remove(parts)
      end
      if cells < columns then
        parts[#parts + 1] = "…"
        cells = cells + 1
      end
      break
    end
    parts[#parts + 1] = char
    widths[#widths + 1] = size
    cells = cells + size
  end
  return table.concat(parts) .. (pad and string.rep(" ", math.max(0, columns - cells)) or "")
end

local hint_separator = " • "
local roomy_separator = "  •  "
local hint_separator_width = width(hint_separator)
local extra_gap = width(roomy_separator) - hint_separator_width
local single_row_hints = 8

-- One key notation for footers, help and the palette: ⌃X, ↵, Esc, Tab, and ⌥X only on macOS.
-- Set ui.mac to override the platform guess.
local function detect_mac()
  local getenv = os and os.getenv or function() end
  return getenv("__CF_USER_TEXT_ENCODING") ~= nil or (getenv("HOME") or ""):match("^/Users/") ~= nil
end

-- Footers format every hint on every frame, so remember each result per platform.
local key_labels = { [true] = {}, [false] = {} }
function ui.key_label(key)
  key = tostring(key or "")
  if ui.mac == nil then ui.mac = detect_mac() end
  local cache = key_labels[not not ui.mac]
  local label = cache[key]
  if label then return label end
  label = display(key):gsub("Ctrl%+", "⌃"):gsub("Control%+", "⌃")
  if ui.mac then label = label:gsub("Alt%+", "⌥"):gsub("Option%+", "⌥") end
  label = label:gsub("%f[%w]Enter%f[%W]", "↵"):gsub("%f[%w]Return%f[%W]", "↵")
    :gsub("⎋", "Esc"):gsub("%f[%w]Escape%f[%W]", "Esc")
  cache[key] = label
  return label
end

-- Core commands use priority 0. Other priorities run from 1 (essential)
-- to 3 (optional reminders), with later hints yielding first.
function ui.hint_priority(hint)
  if hint.priority then return hint.priority end
  local key = ui.key_label(hint[1])
  if key == "Esc" or key == "⌃R" then return 0 end
  if key == "F3" or key == "↵" or hint.checked ~= nil then return 1 end
  if hint.reminder then return 3 end
  return 2
end

-- Add only missing commands. Keep contextual labels such as Esc Clear filter
-- and never mutate a caller's shared hints when switching views.
function ui.with_core_hints(hints, close, refresh, details)
  for _, hint in ipairs(hints) do
    local key = ui.key_label(hint[1])
    if key:match("^Esc") then close = false end
    if key == "⌃R" or hint.action == "refresh" then refresh = false end
  end
  if not close and not refresh and not details then return hints end
  local result = {}
  for i, hint in ipairs(hints) do result[i] = hint end
  if close then result[#result + 1] = ui.close_hint end
  if refresh then result[#result + 1] = ui.refresh_hint end
  if details then result[#result + 1] = ui.details_hint end
  return result
end

function ui.toggle_mark(checked)
  return checked and "●" or "○"
end

-- A false state is still a toggle. Only nil uses the ordinary shortcut ink.
function ui.shortcut_style(checked, ink)
  if checked ~= nil then return "1;" .. (checked and ui.theme.success or ui.theme.warning) end
  return ink == "danger" and "1;" .. ui.theme.danger or ui.theme.key
end

-- Actions leads, followed by navigation, then core commands (F keys in numerical order).
local footer_order = { ["⌃P"] = 1, Tab = 2, ["/"] = 3, Type = 3, ["↵"] = 5, Esc = 6 }
local arrows = { "↑", "↓", "←", "→" }
local function footer_rank(key, number)
  if footer_order[key] then return footer_order[key] end
  for _, arrow in ipairs(arrows) do
    if key:find(arrow, 1, true) then return 4 end
  end
  return number and 7 or 8
end

-- Measure terminal cells once. Painting and mouse hits use the same column starts.
local function footer_group(hint, columns, order)
  local key = ui.key_label(hint[1])
  local number = tonumber(key:match("^F(%d+)$"))
  local label = display(hint.short or hint[2])
  if hint.action then label = ui.caption(label) end
  local prefix = ui.fit_head(key, columns)
  local styled = paint(ui.shortcut_style(hint.checked, hint[3]), prefix)
  local cells = width(prefix)
  local room = columns - cells - 1
  if room > 0 then
    label = ui.fit_head(label, room)
    cells = cells + 1 + width(label)
    styled = styled .. " " .. label
  end
  return { text = styled, width = cells, prefix = width(prefix), hint = hint, order = order, number = number,
    rank = footer_rank(key, number), priority = ui.hint_priority(hint) }
end

local function footer_columns(groups, across, columns, last_limit, dense)
  -- Right-align shortcuts in each column so captions share a left edge.
  local prefixes, widths, starts = {}, {}, { 1 }
  for i, group in ipairs(groups) do
    local col = (i - 1) % across + 1
    prefixes[col] = math.max(prefixes[col] or 0, group.prefix)
  end
  for i, group in ipairs(groups) do
    local col = (i - 1) % across + 1
    group.indent = prefixes[col] - group.prefix
    widths[col] = math.max(widths[col] or 0, group.indent + group.width)
  end
  for col = 2, across do starts[col] = starts[col - 1] + widths[col - 1] + hint_separator_width end
  local roomy = dense and across > 1
  for i, group in ipairs(groups) do
    local col = (i - 1) % across + 1
    local limit = i == #groups and last_limit or columns
    local spare = limit - (starts[col] + group.indent + group.width - 1)
    if spare < 0 then return end
    if spare < extra_gap * (col - 1) then roomy = false end
  end
  if roomy then
    for col = 2, across do starts[col] = starts[col] + extra_gap * (col - 1) end
  end
  return starts, roomy and roomy_separator or hint_separator
end

local function footer_grid(groups, columns, last_limit, max_rows, dense)
  local n = #groups
  -- Within the fewest readable rows, try the most even split first (e.g. 6 + 6).
  for rows = 1, math.min(n, max_rows) do
    local most = rows == 1 and n or math.floor((n - 1) / (rows - 1))
    for across = math.ceil(n / rows), most do
      local starts, separator = footer_columns(groups, across, columns, last_limit, dense)
      if starts then return across, starts, separator end
    end
  end
end

-- Route clicks through the same binding as the key, including field-specific
-- overrides. A hint with its own action always takes precedence.
local footer_keys = { ["↵"] = "\r", Tab = "\t", ["↓"] = "[B", ["↑"] = "[A" }
local function footer_hit(options, hint, row, first, last)
  if not options.hits then return end
  local label = ui.key_label(hint[1])
  local action = hint.action or (label == "Esc" and "quit" or nil)
  local key = footer_keys[label] or label:match("^F%d+$")
  local letter = label:match("^⌃(%u)$")
  if letter then key = string.char(letter:byte() - 64) end
  if action or key then
    options.hits[#options.hits + 1] = { row = row, first = first, last = last,
      action = action, key = key or hint[1] }
  end
end

local function footer_hints(hints, columns, options, count_width, max_rows, spare_rows)
  local dense = #hints > single_row_hints
  local groups = {}
  if options.order then
    -- A curated bar uses the same compact names at every width.
    local by_key = {}
    for _, hint in ipairs(hints) do
      if not hint.menu_only then by_key[ui.key_label(hint[1])] = hint end
    end
    for i, key in ipairs(options.order) do
      local hint = by_key[ui.key_label(key)]
      if hint then groups[#groups + 1] = footer_group(hint, columns, i) end
    end
    max_rows = spare_rows or max_rows
  else
    for i, hint in ipairs(hints) do
      if not hint.menu_only then groups[#groups + 1] = footer_group(hint, columns, i) end
    end
    table.sort(groups, function(a, b)
      if a.rank ~= b.rank then return a.rank < b.rank end
      if a.rank == 7 and a.number ~= b.number then return a.number < b.number end
      return a.order < b.order
    end)
  end
  local limit = math.max(0, columns - count_width - (count_width > 0 and 1 or 0))
  local actions = groups[1] and groups[1].hint.action == "palette" and groups[1].hint
  local reserve = actions and 0 or 2
  local across, starts, gap, more
  while #groups > 0 do
    across, starts, gap = footer_grid(groups, columns, limit - (more and reserve or 0), max_rows, dense)
    if across then break end
    -- A core command may have a whole row but still collide with the counter.
    -- Keep its clickable key when its label alone would force it off the bar.
    local last = groups[#groups]
    if last.priority == 0 and last.width > limit then
      local cells = width(ui.key_label(last.hint[1]))
      if cells <= limit then
        groups[#groups] = footer_group(last.hint, cells, last.order)
        across, starts, gap = footer_grid(groups, columns, limit, max_rows, dense)
        if across then break end
      end
    end
    -- Drop the least important hint first, the later one on a tie, keeping Actions to the end
    -- and stateful controls ahead of plain hints of the same priority.
    local drop
    for i = #groups, 1, -1 do
      local group, best = groups[i], drop and groups[drop]
      if group.hint.action ~= "palette" and (not best or group.priority > best.priority
        or (group.priority == best.priority and best.hint.checked ~= nil and group.hint.checked == nil)) then
        drop = i
      end
    end
    drop = drop or #groups
    if groups[drop].priority <= 1 and spare_rows and spare_rows > max_rows then
      -- Essential hints may take the rows held back for short panes before any is dropped.
      max_rows, spare_rows = spare_rows, nil
    elseif groups[drop].hint.checked ~= nil and groups[#groups].hint.checked ~= nil then
      -- Fit the final toggle next to the counter before dropping it.
      if last.width > limit and limit >= width(ui.key_label(last.hint[1])) + 2 then
        groups[#groups] = footer_group(last.hint, limit, last.order)
      end
      across, starts, gap = footer_grid(groups, columns, limit, max_rows, dense)
      if across then more = false break end
      table.remove(groups, drop)
      more = true
    else
      table.remove(groups, drop)
      more = true
    end
  end
  local lines, used = {}, 0
  local separator = paint(ui.theme.muted, gap or hint_separator)
  local gap_width = width(gap or hint_separator)
  for i, group in ipairs(groups) do
    local col = (i - 1) % across + 1
    if col == 1 then lines[#lines + 1], used = "", 0 end
    local row, x = #lines, starts[col]
    if col > 1 then
      lines[row] = lines[row] .. string.rep(" ", x - used - 1 - gap_width) .. separator
    end
    x = x + group.indent
    lines[row] = lines[row] .. string.rep(" ", group.indent) .. group.text
    used = x + group.width - 1
    footer_hit(options, group.hint, row, x, used)
  end
  if #lines == 0 then
    if actions and columns >= 2 then
      footer_hit(options, actions, 1, 1, 2)
      return { paint(ui.theme.key, ui.key_label(actions[1])) }
    end
    return { more and limit > 0 and paint(ui.theme.muted, "…") or "" }
  end
  if more and not actions then lines[#lines] = lines[#lines] .. paint(ui.theme.muted, " …") end
  return lines
end

ui.display = display
ui.paint = paint
ui.width = width
ui.fit_tail = fit_tail
ui.go_to = go_to
ui.utf8_char = utf8_char

local month_start = { 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334, 365 }
local function days_before_year(year)
  local y = year - 1
  return 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400)
end

-- os.time interprets date tables in the viewer's zone. Count days from the
-- epoch and subtract the source offset before asking os.date for local time.
local function instant(value)
  if type(value) == "number" then
    local seconds = math.floor(value)
    return seconds, value - seconds
  end
  if type(value) ~= "string" then return end
  local y, m, d, h, min, s, fraction, zone = value:match(
    "^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)([.%d]*)([Zz+%-].*)$")
  if not y or (fraction ~= "" and not fraction:match("^%.%d+$")) then return end
  local offset = 0
  if zone ~= "Z" and zone ~= "z" then
    local sign, hours, minutes = zone:match("^([+%-])(%d%d):?(%d%d)$")
    if not sign or tonumber(hours) > 23 or tonumber(minutes) > 59 then return end
    offset = (tonumber(hours) * 3600 + tonumber(minutes) * 60) * (sign == "-" and -1 or 1)
  end
  y, m, d, h, min, s = tonumber(y), tonumber(m), tonumber(d), tonumber(h), tonumber(min), tonumber(s)
  if m < 1 or m > 12 or h > 23 or min > 59 or s > 59 then return end
  local leap = y % 4 == 0 and (y % 100 ~= 0 or y % 400 == 0)
  if d < 1 or d > month_start[m + 1] - month_start[m] + (leap and m == 2 and 1 or 0) then return end
  local days = days_before_year(y) - days_before_year(1970) + month_start[m] + d - 1
  if leap and m > 2 then days = days + 1 end
  return days * 86400 + h * 3600 + min * 60 + s - offset, tonumber(fraction) or 0, fraction
end

-- Absolute times use the viewer's zone at the instant, including its DST rule.
function ui.local_time(value, format)
  local seconds = instant(value)
  if seconds then return os.date(format or "%Y-%m-%d %H:%M:%S %Z", seconds) end
end

-- Return the display text and the next whole Unix second when it can change.
function ui.timestamp(value, options)
  local opts = options or {}
  local seconds, fraction, digits = instant(value)
  if not seconds then return ui.text(value) end
  local age = ((opts.now or os.time()) - seconds) - fraction
  if age >= 0 and (age < 86400 or opts.days) then
    local unit = age < 3600 and 60 or age < 86400 and 3600 or 86400
    local count = math.floor(age / unit)
    local label = count == 0 and "just now" or count .. (unit == 60 and "m ago" or unit == 3600 and "h ago" or "d ago")
    return label, seconds + (count + 1) * unit + math.ceil(fraction)
  end
  local width = opts.width or math.huge
  local due = age < 0 and seconds + math.ceil(fraction) or nil
  if width < 19 then return ui.local_time(seconds, width < 10 and "%y-%m-%d" or "%Y-%m-%d"), due end
  local text = ui.local_time(seconds)
  if width < #text then return text:sub(1, 19), due end
  if opts.precise then
    if not digits and fraction ~= 0 then
      digits = (".%09d"):format(math.floor(fraction * 1e9)):gsub("%.?0+$", "")
    end
    if digits and #text + #digits <= width then text = text:sub(1, 19) .. digits .. text:sub(20) end
  end
  return text, due
end

-- Return how long ago a value was, such as 12m, 1h 05m or 2d 4h, the next
-- whole Unix second when that changes, and the age in seconds. A time ahead of this clock, as from a
-- host whose clock runs fast, reads <1m. Values without a time return nil.
function ui.elapsed(value, options)
  local seconds, fraction = instant(value)
  if not seconds then return end
  local start = seconds + math.ceil(fraction)
  local age = math.max(0, (options and options.now or os.time()) - seconds - fraction)
  local minutes = math.floor(age / 60)
  if minutes < 1 then return "<1m", start + 60, age end
  if minutes < 1440 then
    local label = minutes < 60 and minutes .. "m" or ("%dh %02dm"):format(math.floor(minutes / 60), minutes % 60)
    return label, start + (minutes + 1) * 60, age
  end
  local hours = math.floor(minutes / 60)
  return ("%dd %dh"):format(math.floor(hours / 24), hours % 24), start + (hours + 1) * 3600, age
end

-- dot.* (lib/dot): OS access and tool modules. A bundled viewer carries their
-- sources; locally they load from beside this file.
local lib_dir = module_path:match("^(.*)/") or "."
if type(bundled) == "table" and type(bundled.__dot) == "table" then
  for name, loader in pairs(bundled.__dot) do package.preload[name] = loader end
elseif not package.path:find(lib_dir .. "/?.lua", 1, true) then
  package.path = lib_dir .. "/?.lua;" .. package.path
end
ui.sys = require("dot.sys")
-- This machine through dot.sys (Rex's backend inside Rex).
function ui.here() return ui.sys.at() end

local module_dir = (module_path:match("^(.*)/") or ".") .. "/ui/"
for _, name in ipairs(modules) do
  local load_module = type(bundled) == "table" and bundled[name] or assert(loadfile(module_dir .. name .. ".lua"))
  load_module(ui)
end
-- Phone-size panes (breakpoint xs, under 60 columns by default). Viewers keep one line
-- per row there and move secondary details behind Enter; see "Compact panes"
-- in lib/ui/README.md.
-- Without an argument it asks about the pane the app last drew, so widgets in
-- a narrow column of a wide pane keep their desktop layout.
function ui.compact(w)
  return (ui.breakpoint(w or ui.pane_width or 80, 24, ui.pane_compact_max)) == "xs"
end

ui.actions_hint = { "Ctrl+P", "Actions", "key", action = "palette", priority = 0 }
ui.views_hint = { "Tab", "Views", "key", priority = 1, action = "tab", navigation = true }
ui.details_hint = { "↵", "Details ↓", "key" }
ui.details_hint = { "Ctrl+D", "Details", "key", action = "details" }
ui.refresh_hint = { "Ctrl+R", "Refresh", "key", action = "refresh" }
ui.move_hint = { "↑↓", "Move", "key", priority = 1, navigation = true }
ui.tree_hint = { "←→", "Tree", "key", reminder = true, navigation = true }
ui.close_hint = { "Esc", "Close", "key", action = "quit" }

-- Plan the footer first so the caller can size its scrollable viewport.
function ui.footer(columns, options)
  local count_width = options.count_width or 0
  local hints = options.hints or {}
  local toggles = options.toggles or {}
  if #toggles > 0 or options.palette then
    local ordered = options.palette and { type(options.palette) == "table" and options.palette or ui.actions_hint } or {}
    for _, hint in ipairs(toggles) do ordered[#ordered + 1] = hint end
    for _, hint in ipairs(hints) do
      if not options.palette or hint.action ~= "palette" then ordered[#ordered + 1] = hint end
    end
    hints = ordered
  end
  local available = columns - count_width - (count_width > 0 and 1 or 0)
  local actions_first = hints[1] and hints[1].action == "palette"
  local actions_key = actions_first and ui.key_label(hints[1][1])
  -- Two footer rows at most; only essential hints may take a third.
  local max_rows = options.wrap and math.min(2, options.max_lines or 3) or 1
  local spare_rows = options.wrap and math.min(3, options.max_lines or 3) or 1
  if actions_first and columns < 2 then return { "" } end
  if actions_first and available < 2 and not (options.wrap and #hints > 1) then
    footer_hit(options, hints[1], 1, 1, 2)
    return { paint(ui.theme.key, actions_key) }
  end
  if options.message then
    local fit_message = options.fit_message or fit_tail
    -- A message is text in the warning color, or { text = ..., style = role }.
    local styled = type(options.message) == "table"
    local text = display(styled and options.message.text or options.message)
    local tone = ui.theme[styled and options.message.style or "warning"] or ui.theme.warning
    if options.wrap then
      local actions = actions_first and { hints[1] } or {}
      for _, hint in ipairs(hints) do
        if hint.checked ~= nil then actions[#actions + 1] = hint end
      end
      if #actions > (actions_first and 1 or 0) then
        local lines = footer_hints(actions, columns, options, 0, math.max(1, max_rows - 1))
        lines[#lines + 1] = paint(tone, fit_message(text, available))
        return lines
      end
    end
    local prefix = ""
    if actions_first then
      prefix = paint(ui.theme.key, actions_key)
      local labelled = width(text) + 12 <= available or (options.wrap and width(text) + 4 > available and columns >= 10)
      footer_hit(options, hints[1], 1, 1, labelled and 10 or 2)
      if width(text) + 12 <= available then
        prefix, available = prefix .. " Actions  ", available - 12
      elseif options.wrap and width(text) + 4 > available then
        return { prefix .. (columns >= 10 and " Actions" or ""), paint(tone, fit_message(text, available)) }
      elseif available >= 5 then
        prefix, available = prefix .. "  ", available - 4
      else
        return { ui.line(columns, { { actions_key, "key" } }) }
      end
    end
    return { prefix .. paint(tone, fit_message(text, available)) }
  end
  return footer_hints(hints, columns, options, count_width, max_rows, spare_rows)
end

-- The sweep shares the divider's cells, leaving the footer and caret in place.
-- An eased six-cell head crosses the whole width; a spinner at the right end
-- marks a read still running.
function ui.divider(columns, phase, spinner)
  local inset = columns >= 3 and 1 or 0
  local size = columns - inset * 2
  local margin = string.rep(" ", inset)
  local function track(n) return n > 0 and paint(ui.theme.divider, string.rep("─", n)) or "" end
  local tail = ""
  if spinner and size >= 6 then
    size = size - 2
    tail = " " .. paint(ui.theme.accent, spinner)
  end
  if not phase or phase >= 1 then return margin .. track(size) .. tail .. margin end
  local trail = math.min(6, size)
  local head = 1 + math.floor(ui.ease.in_out_cubic(math.max(0, phase)) * (size + trail - 1))
  local first, last = math.max(1, head - trail + 1), math.min(head, size)
  if first > last then return margin .. track(size) .. tail .. margin end
  local codes = ui.ramp({ "focus", "accent", "info", "muted" }, trail)
  local parts = { margin, track(first - 1) }
  for i = first, last do
    local age = head - i
    parts[#parts + 1] = paint(codes[age + 1], age < 3 and "━" or "─")
  end
  return table.concat(parts) .. track(size - last) .. tail .. margin
end

function ui.place_footer(frame, rows, columns, footer, counter, divider)
  local divider_row = rows - #footer
  if divider then frame[divider_row] = ui.divider(columns) end
  for index, text in ipairs(footer) do
    frame[divider_row + index] = text
  end
  if #footer > 0 and counter and counter ~= "" then
    local used = width((frame[rows]:gsub("\27%[[%d;]*m", "")))
    counter = fit_tail(display(counter), columns - used)
    local padding = string.rep(" ", math.max(0, columns - used - width(counter)))
    frame[rows] = frame[rows] .. padding .. paint(ui.theme.muted, counter)
  end
end

-- Keep cursor movement and clearing consistent across views, and redraw only changed rows.
function ui.frame_delta(frame, drawn, rows, cursor_row, cursor_col, columns)
  local changes = {}
  drawn.widths = drawn.widths or {}
  for row = 1, rows do
    local content = frame[row] or ""
    if content ~= drawn[row] then
      -- Overwrite in place. Only erase to the right when a shorter row leaves
      -- stale cells. In particular, never erase the last cell of a full row.
      local cells = width((content:gsub("\27%[[%d;]*m", "")))
      local previous = drawn.widths[row] or columns
      local update = go_to(row, 1)
      if not previous then update = update .. esc .. "[2K" end
      update = update .. content
      if previous and cells < previous and (not columns or cells < columns) then update = update .. esc .. "[K" end
      changes[#changes + 1] = update
      drawn[row] = content
      drawn.widths[row] = cells
    end
  end
  -- A native caret moves independently of the row text, including on blank cells.
  local cursor = cursor_row and go_to(cursor_row, cursor_col)
  if cursor and (#changes > 0 or drawn.cursor ~= cursor) then
    changes[#changes + 1] = cursor .. esc .. "[?25h"
  elseif not cursor and drawn.cursor ~= false then
    changes[#changes + 1] = esc .. "[?25l"
  end
  drawn.cursor = cursor or false
  return table.concat(changes)
end

function ui.render(frame, drawn, rows, cursor_row, cursor_col, columns)
  local update = ui.frame_delta(frame, drawn, rows, cursor_row, cursor_col, columns)
  if update ~= "" then
    io.write(update)
    io.flush()
  end
end

local function read_file(path)
  local file = assert(io.open(path, "r"))
  local source = file:read("*a")
  file:close()
  return source
end

local function stty(...)
  return require("dot.tools.tty").stty(ui.here(), ...)
end

-- Set how long a read waits for input, in tenths of a second. 0 polls.
function ui.input_wait(tenths)
  if type(rex) ~= "table" or not rex.exec then return end
  return stty("min", "0", "time", tostring(tenths))
end

function ui.full_screen(status, options, run)
  assert(status.id:match("^[%w_.+/-]+$") and status.app:match("^[%w_.+-]+$"), "Invalid program status")
  local saved = assert(stty("-g")):gsub("%s+$", "")
  -- Some stty implementations leave IEXTEN on in raw mode, swallowing Ctrl+V as literal-next.
  assert(stty("raw", "-iexten", "-echo", "min", "0", "time", tostring(ui.idle_tenths or 1)))
  io.write(esc .. "[?1049h")
  if options.kitty_keys then io.write(esc .. "[>1u") end
  if options.bracketed_paste then io.write(esc .. "[?2004h") end
  -- Request motion only while a mouse button is down, for drag selection.
  io.write(esc .. "[?25l" .. esc .. "[?7l" .. esc .. "[?1002h" .. esc .. "[?1006h")
  io.write(esc .. "]7501;id=" .. status.id .. ":state=idle:app=" .. status.app .. "\7")
  io.flush()
  local ok, err = pcall(run)
  io.write(esc .. "]7501;state=clear:id=" .. status.id .. "\7")
  if options.bracketed_paste then io.write(esc .. "[?2004l") end
  io.write(esc .. "[0m" .. esc .. "[?1006l" .. esc .. "[?1002l" .. esc .. "[?7h" .. esc .. "[?25h")
  if options.kitty_keys then io.write(esc .. "[<u") end
  io.write(esc .. "[?1049l")
  io.flush()
  stty(saved)
  if not ok then error(err, 0) end
end

function ui.input(keys, options)
  local pending, paste, matched, partial, partial_at
  local finish = esc .. "[201~"
  -- A polling tty returns at once, so give a split sequence a moment to arrive.
  local function more()
    local byte = io.read(1)
    if byte or not options.patient or not rex.sleep then return byte end
    rex.sleep(0.03)
    return io.read(1)
  end
  -- Finish an escape sequence. A sequence still missing bytes is kept for the
  -- next call instead of letting its tail arrive as typed text.
  local function sequence_key(sequence)
    for _ = 1, 32 do
      local byte = more()
      if not byte then
        if sequence == "O" then return "accelerator", "o" end
        partial, partial_at = sequence, os.clock()
        return options.idle
      end
      if byte == esc then
        pending = byte
        return
      end
      sequence = sequence .. byte
      if byte:match("[@-~]") then
        if options.bracketed_paste and sequence == "[200~" then
          paste, matched = {}, 0
          return options.idle
        end
        if sequence == "[27u" then return "quit" end
        -- CSI-u and xterm modifyOtherKeys both encode Alt as modifier 3.
        local code = tonumber(sequence:match("^%[(%d+);3u$") or sequence:match("^%[27;3;(%d+)~$"))
        if code and code < 128 then
          local char = string.char(code)
          if char:match("[A-Za-z0-9]") then return "accelerator", char:lower() end
        end
        local button, column, row, event = sequence:match("^%[<(%d+);(%d+);(%d+)([Mm])$")
        if event == "m" then
          if button == "0" or button == "4" then return "release", tonumber(row), tonumber(column) end
          return
        end
        if button == "0" then return "click", tonumber(row), tonumber(column) end
        if button == "4" then return "shift_click", tonumber(row), tonumber(column) end
        if button == "32" then return "drag", tonumber(row), tonumber(column) end
        if button == "64" then return "wheel_up", tonumber(row), tonumber(column) end
        if button == "65" then return "wheel_down", tonumber(row), tonumber(column) end
        return keys[sequence]
      end
    end
  end
  return function()
    if partial then
      local sequence = partial
      partial = nil
      -- A tail that never arrives is dropped after half a second.
      if os.clock() - partial_at <= 0.5 then return sequence_key(sequence) end
    end
    if paste then
      -- A paste may span several terminal reads. Never interpret its contents as shortcuts.
      while true do
        local byte = io.read(1)
        if not byte then return options.idle end
        paste[#paste + 1] = byte
        matched = byte == finish:sub(matched + 1, matched + 1) and matched + 1 or (byte == esc and 1 or 0)
        if matched == #finish then
          local text = table.concat(paste, "", 1, #paste - #finish)
          paste = nil
          return "insert", text
        end
      end
    end
    local first = pending or io.read(1)
    pending = nil
    if not first then return options.idle end
    if first == esc then
      local sequence = more()
      if sequence ~= "[" and sequence ~= "O" then
        if sequence and sequence:match("^[A-Za-z0-9]$") then return "accelerator", sequence:lower() end
        pending = sequence
        return "quit"
      end
      return sequence_key(sequence)
    end

    if keys[first] then return keys[first] end
    if not options.text then return end
    local lead = first:byte()
    if lead >= 32 and lead < 127 then return "text", first end
    if options.text ~= "utf8" or lead < 194 or lead > 244 then return end
    local remaining = lead < 224 and 1 or (lead < 240 and 2 or 3)
    local chars = { first }
    for index = 1, remaining do
      local byte = more()
      if not byte or not byte:match("[\128-\191]") then
        pending = byte
        return
      end
      chars[index + 1] = byte
    end
    return "text", table.concat(chars)
  end
end

function ui.wrap_text(text, columns)
  local lines = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do
    local chars, cells = {}, 0
    for char in display(line:gsub("\t", "    ")):gmatch(utf8_char) do
      local size = char_width(char)
      if cells > 0 and cells + size > columns then
        lines[#lines + 1] = table.concat(chars)
        chars, cells = {}, 0
      end
      chars[#chars + 1] = size > columns and "…" or char
      cells = cells + math.min(size, columns)
    end
    lines[#lines + 1] = table.concat(chars)
  end
  return lines
end

function ui.wrap_words(text, width)
  local lines, line = {}, ""
  for word in text:gmatch("%S+") do
    if line ~= "" and ui.width(line) + 1 + ui.width(word) > width then
      lines[#lines + 1], line = line, ""
    end
    if ui.width(word) <= width then
      line = line .. (line ~= "" and " " or "") .. word
    else
      local chunks = ui.wrap_text(word, width)
      line = table.remove(chunks)
      for _, chunk in ipairs(chunks) do
        lines[#lines + 1] = chunk
      end
    end
  end
  lines[#lines + 1] = line
  return lines
end

-- Rex sends the entire split as one control message. Compress before splitting
-- into argv words. Base64 keeps the result ASCII through both JSON and rex do.
local pack = [[
import base64, sys, zlib
sys.stdout.buffer.write(base64.b64encode(zlib.compress(sys.stdin.buffer.read())))
]]

local bootstrap = [[local parts = {}
for i = 1, rex.args.parts do parts[i] = rex.args["part" .. i]:sub(2, -2) end
local result, err = rex.exec({ "python3", "-I", "-S", "-c", [=[
import base64, sys, zlib
sys.stdout.buffer.write(zlib.decompress(base64.b64decode(sys.stdin.buffer.read(), validate=True)))
]=] }, { stdin = table.concat(parts), timeout = 30 })
if not result or not result.ok then
  error("Cannot unpack Rex viewer: " .. tostring(err or (result and result.stderr) or "python3 failed"), 0)
end
local bundle = assert(rex.json.decode(result.stdout))
rex.args = bundle
local ui = assert(loadstring(bundle.toolkit, "@rex-ui"))()
ui.plugin_files = bundle.files
rex.args = bundle.options
return assert(loadstring(bundle.viewer, "@viewer.lua"))(ui)]]

local function bundled_command(toolkit, viewer, options, files)
  local bundle = assert(rex.json.encode{ toolkit = toolkit, viewer = viewer, options = options, files = files })
  local result = ui.here():run({ "python3", "-I", "-S", "-c", pack }, { stdin = bundle, timeout = 30 })
  if not result.ok then error("Cannot pack Rex viewer: " .. result.stderr, 0) end
  local payload = result.stdout
  -- Keep the first positional argument path-free for Rex's script detection.
  local size = 65536
  local count = math.ceil(#payload / size)
  local command = { "rex", "do", "-e", bootstrap, "parts=" .. count }
  for i = 1, count do
    -- The markers keep even an all-digit part a string.
    command[#command + 1] = "part" .. i .. "=~" .. payload:sub((i - 1) * size + 1, i * size) .. "~"
  end
  return command
end

-- A plugin is its viewer plus every Lua and Python file beside it, except the
-- client-side init.lua. names overrides the automatic list.
local function plugin_files(viewer, names)
  local dir = viewer:match("^(.*/)") or "./"
  if not names then
    names = {}
    for _, name in ipairs(ui.here():list(dir) or {}) do
      if (name:match("%.lua$") or name:match("%.py$")) and not name:match("^%.") and name ~= "init.lua"
        and dir .. name ~= viewer then
        names[#names + 1] = name
      end
    end
  end
  local files = {}
  for _, name in ipairs(names) do files[name] = read_file(dir .. name) end
  -- The bundled viewer loads dot.* from these copies (package.preload).
  for _, module in ipairs(ui.sys.modules) do
    local relative = module:gsub("%.", "/") .. ".lua"
    files[relative] = read_file(lib_dir .. "/" .. relative)
  end
  -- The Python backend folder, run there as python3 <cache>/backend (docs/backend.md).
  -- Plugins may be subpackages (rexbackend/<plugin>/), so packages are walked.
  local function readable(path)
    local handle = io.open(path, "rb")
    if handle then handle:close() end
    return handle ~= nil
  end
  local backend = lib_dir .. "/../backend"
  local function add(sub)
    for _, name in ipairs(ui.here():list(backend .. "/" .. sub) or {}) do
      if name:match("%.py$") then
        files["backend/" .. sub .. name] = read_file(backend .. "/" .. sub .. name)
      elseif name:match("^[%a_][%w_]*$") and name ~= "__pycache__" and name ~= "tests"
        and readable(backend .. "/" .. sub .. name .. "/__init__.py") then
        add(sub .. name .. "/")
      end
    end
  end
  add("")
  return files
end

-- remote: the split runs on the terminal's Rex host, which may lack these
-- files. Bundle the toolkit, the viewer and the plugin's other files.
-- opts.files lists plugin files by name instead of taking the whole directory.
function ui.command(viewer, args, remote, opts)
  args = args or {}
  if remote then
    local chunks = { "return (function(...)", read_file(module_path), "end)({" }
    for _, name in ipairs(modules) do
      chunks[#chunks + 1] = name .. " = function(...)\n" .. read_file(module_dir .. name .. ".lua") .. "\nend,"
    end
    chunks[#chunks + 1] = "__dot = {"
    for _, module in ipairs(ui.sys.modules) do
      chunks[#chunks + 1] = ("[%q] = function(...)\n"):format(module)
        .. read_file(lib_dir .. "/" .. module:gsub("%.", "/") .. ".lua") .. "\nend,"
    end
    chunks[#chunks + 1] = "},"
    chunks[#chunks + 1] = "})"
    return bundled_command(table.concat(chunks, "\n"), "local ui = ...\n" .. read_file(viewer), args,
      plugin_files(viewer, opts and opts.files))
  end
  local params = { ui_path = module_path, plugin_dir = viewer:match("^(.*/)") }
  for k, v in pairs(args) do params[k] = v end
  return { "rex", "do", viewer, "--args", assert(rex.json.encode(params)) }
end

-- The directory holding the plugin's files on this host. A bundled viewer
-- writes its files once into a cache directory named by their content, so
-- loadfile, dofile and helper processes (lua, python3) work as they do locally.
local plugin_cache
function ui.plugin_dir()
  if not ui.plugin_files then
    if rex.args and rex.args.plugin_dir then return rex.args.plugin_dir end
    -- The first caller defined in a file outside the toolkit, past tail calls.
    for level = 2, 12 do
      local info = debug.getinfo(level, "S")
      if not info then break end
      local source = info.source or ""
      if source:sub(1, 1) == "@" and not source:find("/lib/ui", 1, true) then
        return source:sub(2):match("^(.*/)") or "./"
      end
    end
    return "./"
  end
  if plugin_cache then return plugin_cache end
  local names = {}
  for name in pairs(ui.plugin_files) do names[#names + 1] = name end
  table.sort(names)
  local hash = 7
  for _, name in ipairs(names) do
    for _, text in ipairs({ name, ui.plugin_files[name] }) do
      for i = 1, #text do hash = (hash * 31 + text:byte(i)) % 2147483629 end
    end
  end
  local home = os.getenv("HOME") or "/tmp"
  local dir = (os.getenv("XDG_CACHE_HOME") or home .. "/.cache") .. ("/rex/plugins/%08x/"):format(hash)
  local here = ui.here()
  for _, name in ipairs(names) do
    local sub = (dir .. name):match("^(.*)/[^/]+$")
    if not here:mkdir(sub, { parents = true }) then error("Cannot write plugin files to " .. dir, 0) end
  end
  for _, name in ipairs(names) do
    local path = dir .. name
    local existing = io.open(path, "r")
    local same = existing and existing:read("*a") == ui.plugin_files[name]
    if existing then existing:close() end
    if not same then
      local file = assert(io.open(path, "w"))
      file:write(ui.plugin_files[name])
      file:close()
    end
  end
  plugin_cache = dir
  return dir
end

-- A bundled viewer runs the backend from its cache copy.
if launch_bundle then
  require("dot.backend").locate = function() return ui.plugin_dir() .. "backend" end
end

function ui.relaunch(options, viewer, host)
  local parent = (host or rex).args
  options.work_block = parent.work_block or parent.source_block or options.work_block
  if launch_bundle then
    return bundled_command(launch_bundle.toolkit, launch_bundle.viewer, options, launch_bundle.files)
  end
  viewer = viewer or debug.getinfo(2, "S").source:gsub("^@", "")
  return ui.command(viewer, options)
end

-- Capture the actual entry file while dofile is on the stack. A child view
-- may tail-call :run() from a helper. Never watch a browsing directory, the
-- server configuration or a remote bundle's cache.
if not ui.remote and rex and rex.args and os.getenv("REX_HOT_RELOAD") ~= "0" then
  local entry, host = nil, rex
  for level = 2, 12 do
    local info = debug.getinfo(level, "S")
    if not info then break end
    local source = (info.source or ""):gsub("^@", "")
    if info.what == "main" and source:match("%.lua$") then
      entry = source
      break
    end
  end
  function ui.watch_viewer(viewer, previous)
    viewer = viewer or entry
    if viewer and rex == host then
      return assert(loadfile(module_dir .. "reload.lua"))(ui, module_path, modules, viewer, previous)
    end
  end
end

return ui
