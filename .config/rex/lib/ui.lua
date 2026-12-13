local bundled = ...
local launch_bundle = type(bundled) == "table" and rex.args
local ui = { remote = not not launch_bundle }
-- The same manifest drives local loading and remote source bundling.
local modules = { "theme", "controls", "collection", "navigation", "editor", "search", "document", "files", "help", "selection", "app", "charts" }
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

function ui.fit_head(text, columns, pad)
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

local function footer_hints(hints, columns, count_width, can_wrap)
  local groups, full_width = {}, 0
  for index, hint in ipairs(hints) do
    local key = paint("1;" .. ui.style(hint[3]), display(hint[1]))
    local key_width = width(display(hint[1]))
    local label = " " .. display(hint[2])
    groups[index] = { text = key .. label, width = key_width + width(label), key = key, key_width = key_width }
    full_width = full_width + groups[index].width + (index == 1 and 0 or 2)
  end

  local next_group = 1
  local function pack(limit, last_group)
    local parts, lengths, used = {}, {}, 0
    while next_group <= last_group do
      local group = groups[next_group]
      local text, length = group.text, group.width
      if #parts == 0 and length > limit then text, length = group.key, group.key_width end
      local spacing = #parts > 0 and 2 or 0
      if used + spacing + length > limit then break end
      parts[#parts + 1], lengths[#lengths + 1] = text, spacing + length
      used, next_group = used + spacing + length, next_group + 1
    end
    return parts, lengths, used
  end

  local lines, final_limit = {}, math.max(0, columns - count_width - (count_width > 0 and 1 or 0))
  if can_wrap and full_width > final_limit and #groups > 1 then
    local first = pack(columns, #groups - 1)
    if #first > 0 then lines[1] = table.concat(first, "  ") end
  end
  local last, lengths, used = pack(final_limit, #groups)
  if next_group <= #groups and final_limit > 0 then
    while #last > 1 and used + 2 > final_limit do
      used = used - table.remove(lengths)
      table.remove(last)
    end
  end
  local last_line = table.concat(last, "  ")
  if next_group <= #groups and used + (#last > 0 and 2 or 1) <= final_limit then
    last_line = last_line .. (#last > 0 and " " or "") .. paint(ui.theme.muted, "…")
  end
  lines[#lines + 1] = last_line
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

-- os.time interprets a date table in the host's local timezone. Count UTC days
-- from the epoch so the same timestamp also works across DST, SSH and midnight.
local function utc_timestamp(value)
  local y, m, d, h, min, s, fraction = value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)(.-)Z$")
  if not y or (fraction ~= "" and not fraction:match("^%.%d+$")) then return end
  y, m, d, h, min, s = tonumber(y), tonumber(m), tonumber(d), tonumber(h), tonumber(min), tonumber(s)
  if m < 1 or m > 12 or h > 23 or min > 59 or s > 59 then return end
  local leap = y % 4 == 0 and (y % 100 ~= 0 or y % 400 == 0)
  if d < 1 or d > month_start[m + 1] - month_start[m] + (leap and m == 2 and 1 or 0) then return end
  local days = days_before_year(y) - days_before_year(1970) + month_start[m] + d - 1
  if leap and m > 2 then days = days + 1 end
  return days * 86400 + h * 3600 + min * 60 + s, tonumber(fraction) or 0
end

-- Return the display text and the next whole Unix second when it can change.
function ui.timestamp(value, options)
  local opts = options or {}
  local seconds, fraction
  if type(value) == "number" then
    seconds = math.floor(value)
    fraction = value - seconds
  elseif type(value) == "string" then
    seconds, fraction = utc_timestamp(value)
  end
  if not seconds then return ui.text(value) end
  local age = ((opts.now or os.time()) - seconds) - fraction
  if age >= 0 and age < 86400 then
    local unit = age < 3600 and 60 or 3600
    local count = math.floor(age / unit)
    local label = count == 0 and "just now" or count .. (unit == 60 and "m ago" or "h ago")
    return label, seconds + (count + 1) * unit + math.ceil(fraction)
  end
  local text
  if type(value) == "string" then
    text = value:sub(1, 10) .. " " .. value:sub(12, opts.precise and -2 or 19)
  else
    text = os.date("!%Y-%m-%d %H:%M:%S", seconds)
    if opts.precise and fraction ~= 0 then
      local digits = ("%09d"):format(math.floor(fraction * 1e9))
      text = text .. ("." .. digits):gsub("%.?0+$", "")
    end
  end
  local width = opts.width
  if not width or width >= #text + 4 then text = text .. " UTC"
  elseif width >= 23 then text = text:sub(1, 19) .. " UTC"
  elseif width >= 19 then text = text:sub(1, 19)
  elseif width >= 10 then text = text:sub(1, 10)
  else text = text:sub(3, 10) end
  return text, age < 0 and seconds + math.ceil(fraction) or nil
end

local module_dir = (module_path:match("^(.*)/") or ".") .. "/ui/"
for _, name in ipairs(modules) do
  local load_module = type(bundled) == "table" and bundled[name] or assert(loadfile(module_dir .. name .. ".lua"))
  load_module(ui)
end
ui.move_hint = { "↑↓", "Move", "accent" }
ui.tree_hint = { "←→", "Tree", "accent" }
ui.keys_hint = { "F1", "Keys", "special" }
ui.close_hint = { "⎋", "Close", "danger" }
ui.guide_hints = { { "F1 / Esc", "Back", "special" }, { "↑↓", "Scroll", "accent" } }

-- Plan the footer first so the caller can size its scrollable viewport.
function ui.footer(columns, options)
  local count_width = options.count_width or 0
  local hints = options.hints or {}
  if options.help and hints[1] ~= ui.keys_hint then
    local ordered = { ui.keys_hint }
    for _, hint in ipairs(hints) do
      if hint[1] ~= "F1" then ordered[#ordered + 1] = hint end
    end
    hints = ordered
  end
  local available = columns - count_width - (count_width > 0 and 1 or 0)
  local help = hints[1] and hints[1][1]:sub(1, 2) == "F1"
  if help and columns < 2 then return { "" } end
  if help and available < 2 and not (options.wrap and #hints > 1) then
    return { paint(ui.theme.special, "F1") }
  end
  if options.message then
    local fit_message = options.fit_message or fit_tail
    local text = display(options.message)
    local prefix = ""
    if help then
      prefix = paint("1;" .. ui.theme.special, "F1")
      if width(text) + 9 <= available then
        prefix, available = prefix .. " Keys  ", available - 9
      elseif options.wrap and width(text) + 4 > available then
        return { prefix .. (columns >= 7 and " Keys" or ""), paint(ui.theme.warning, fit_message(text, available)) }
      elseif available >= 5 then
        prefix, available = prefix .. "  ", available - 4
      else
        return { ui.line(columns, { { "F1", "special" } }) }
      end
    end
    return { prefix .. paint(ui.theme.warning, fit_message(text, available)) }
  end
  return footer_hints(hints, columns, count_width, options.wrap)
end

-- The sweep shares the divider's cells, leaving the footer and caret in place.
function ui.divider(columns, phase)
  local inset = columns >= 3 and 1 or 0
  local size = columns - inset * 2
  local margin = string.rep(" ", inset)
  local function track(n) return n > 0 and paint(ui.theme.divider, string.rep("─", n)) or "" end
  if not phase or phase >= 1 then return margin .. track(size) .. margin end
  local span = math.min(size, 14)
  local head = 1 + math.floor(math.max(0, phase) * (span + 4))
  local first, last = math.max(1, head - 4), math.min(head, span)
  local parts = { margin, track(first - 1) }
  for i = first, last do
    local age = head - i
    local color = age == 0 and "focus" or age <= 2 and "accent" or "info"
    parts[#parts + 1] = paint(ui.theme[color], age < 4 and "━" or "─")
  end
  return table.concat(parts) .. track(size - last) .. margin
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
  local result, err = rex.exec{ "sh", "-c", 'stty "$@" < /dev/tty', "stty", ... }
  if not result then return nil, err end
  if not result.ok then return nil, result.stderr end
  return result.stdout
end

function ui.full_screen(status, options, run)
  assert(status.id:match("^[%w_.+/-]+$") and status.app:match("^[%w_.+-]+$"), "Invalid program status")
  local saved = assert(stty("-g")):gsub("%s+$", "")
  -- Some stty implementations leave IEXTEN on in raw mode, swallowing Ctrl+V as literal-next.
  assert(stty("raw", "-iexten", "-echo", "min", "0", "time", "1"))
  io.write(esc .. "[?1049h")
  if options.kitty_keys then io.write(esc .. "[>1u") end
  if options.bracketed_paste then io.write(esc .. "[?2004h") end
  io.write(esc .. "[?25l" .. esc .. "[?7l" .. esc .. "[?1002h" .. esc .. "[?1006h")
  io.write(esc .. "]7501;id=" .. status.id .. ":state=idle:app=" .. status.app .. "\7")
  io.flush()
  local ok, err = pcall(run)
  if options.bracketed_paste then io.write(esc .. "[?2004l") end
  io.write(esc .. "[0m" .. esc .. "[?1006l" .. esc .. "[?1002l" .. esc .. "[?7h" .. esc .. "[?25h")
  if options.kitty_keys then io.write(esc .. "[<u") end
  io.write(esc .. "[?1049l")
  io.flush()
  stty(saved)
  if not ok then error(err, 0) end
end

function ui.input(keys, options)
  local pending, paste, matched
  local finish = esc .. "[201~"
  return function()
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
      local sequence = io.read(1)
      if sequence ~= "[" and sequence ~= "O" then
        pending = sequence
        return "quit"
      end
      for _ = 1, 32 do
        local byte = io.read(1)
        if not byte then return end
        sequence = sequence .. byte
        if byte:match("[@-~]") then
          if options.bracketed_paste and sequence == "[200~" then
            paste, matched = {}, 0
            return options.idle
          end
          if sequence == "[27u" then return "quit" end
          local button, column, row, event = sequence:match("^%[<(%d+);(%d+);(%d+)([Mm])$")
          if event == "m" then
            if button == "0" then return "release", tonumber(row), tonumber(column) end
            return
          end
          if button == "0" then return "click", tonumber(row), tonumber(column) end
          if button == "32" then return "drag", tonumber(row), tonumber(column) end
          if button == "64" then return "wheel_up", tonumber(row), tonumber(column) end
          if button == "65" then return "wheel_down", tonumber(row), tonumber(column) end
          return keys[sequence]
        end
      end
      return
    end

    if keys[first] then return keys[first] end
    if not options.text then return end
    local lead = first:byte()
    if lead >= 32 and lead < 127 then return "text", first end
    if options.text ~= "utf8" or lead < 194 or lead > 244 then return end
    local remaining = lead < 224 and 1 or (lead < 240 and 2 or 3)
    local chars = { first }
    for index = 1, remaining do
      local byte = io.read(1)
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

local bootstrap = [[local parts = {}
for i = 1, rex.args.parts do parts[i] = rex.args["part" .. i]:sub(2, -2) end
local bundle = assert(rex.json.decode(table.concat(parts)))
rex.args = bundle
local ui = assert(loadstring(bundle.toolkit, "@rex-ui"))()
rex.args = bundle.options
return assert(loadstring(bundle.viewer, "@viewer.lua"))(ui)]]

local function bundled_command(toolkit, viewer, options)
  local payload = assert(rex.json.encode{ toolkit = toolkit, viewer = viewer, options = options })
  -- Keep the first positional argument path-free for Rex's script detection.
  local command = { "rex", "do", "-e", bootstrap, "" }
  local start, count = 1, 0
  while start <= #payload do
    local stop = math.min(start + 65535, #payload)
    -- Each argument must be valid UTF-8 when Rex parses it.
    while stop < #payload and payload:byte(stop + 1) >= 128 and payload:byte(stop + 1) < 192 do stop = stop - 1 end
    count = count + 1
    -- The markers preserve whitespace and keep numeric or JSON-like chunks as strings.
    command[#command + 1] = "part" .. count .. "=~" .. payload:sub(start, stop) .. "~"
    start = stop + 1
  end
  command[5] = "parts=" .. count
  return command
end

function ui.command(viewer, args, remote)
  args = args or {}
  if remote then
    -- The split runs on the terminal's host. Bundle the UI when only the client has these files.
    local chunks = { "return (function(...)", read_file(module_path), "end)({" }
    for _, name in ipairs(modules) do
      chunks[#chunks + 1] = name .. " = function(...)\n" .. read_file(module_dir .. name .. ".lua") .. "\nend,"
    end
    chunks[#chunks + 1] = "})"
    return bundled_command(table.concat(chunks, "\n"), "local ui = ...\n" .. read_file(viewer), args)
  end
  local params = { ui_path = module_path }
  for k, v in pairs(args) do params[k] = v end
  return { "rex", "do", viewer, "--args", assert(rex.json.encode(params)) }
end

-- Run the calling viewer again with a fresh set of options on the same host.
function ui.relaunch(options)
  options.work_block = rex.args.work_block or rex.args.source_block or options.work_block
  if launch_bundle then return bundled_command(launch_bundle.toolkit, launch_bundle.viewer, options) end
  local viewer = debug.getinfo(2, "S").source:gsub("^@", "")
  return ui.command(viewer, options)
end

return ui
