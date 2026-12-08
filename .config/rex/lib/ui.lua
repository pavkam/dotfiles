local ui = {}
local esc = "\27"
local clear_line = esc .. "[2K"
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
    local key = paint("1;" .. hint[3], hint[1])
    local key_width = width(hint[1])
    local label = " " .. hint[2]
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
    while #last > 0 and used + 2 > final_limit do
      used = used - table.remove(lengths)
      table.remove(last)
    end
  end
  local last_line = table.concat(last, "  ")
  if next_group <= #groups and final_limit > 0 then
    last_line = last_line .. (#last > 0 and " " or "") .. paint("90", "…")
  end
  lines[#lines + 1] = last_line
  return lines
end

local function wrap_words(text, columns)
  local lines, line, cells = {}, "", 0
  for word in text:gmatch("%S+") do
    local word_width = width(word)
    if cells > 0 and cells + 1 + word_width > columns then
      lines[#lines + 1] = line
      line, cells = "", 0
    end
    local separator = cells > 0 and " " or ""
    line = line .. separator .. fit_tail(word, columns)
    cells = cells + #separator + math.min(word_width, columns)
  end
  if line ~= "" then lines[#lines + 1] = line end
  return lines
end

function ui.shortcuts(columns, shortcuts)
  local lines, key_column = {}, 0
  for _, shortcut in ipairs(shortcuts) do key_column = math.max(key_column, width(shortcut[1])) end
  local aligned = columns >= key_column + 24
  for _, shortcut in ipairs(shortcuts) do
    local key, description = shortcut[1], shortcut[2]
    if aligned then
      local detail = wrap_words(description, columns - key_column - 2)
      lines[#lines + 1] = paint("1;36", key) .. string.rep(" ", key_column + 2 - width(key)) .. detail[1]
      for i = 2, #detail do
        lines[#lines + 1] = string.rep(" ", key_column + 2) .. detail[i]
      end
    else
      for _, line in ipairs(wrap_words(key, columns)) do
        lines[#lines + 1] = paint("1;36", line)
      end
      local indent = columns >= 4 and "  " or ""
      for _, line in ipairs(wrap_words(description, columns - #indent)) do
        lines[#lines + 1] = indent .. line
      end
    end
  end
  return lines
end

ui.display = display
ui.paint = paint
ui.width = width
ui.fit_tail = fit_tail
ui.go_to = go_to
ui.utf8_char = utf8_char

ui.selection = { background = "100", marker = "1;96", text = "1;97" }
ui.table_heading_style = "1;4"
ui.move_hint = { "↑↓", "Move", 36 }
ui.tree_hint = { "←→", "Tree", 36 }
ui.keys_hint = { "F1", "Keys", 35 }
ui.close_hint = { "⎋", "Close", 31 }
ui.guide_hints = { { "F1", "Back", 35 }, { "↑↓", "Scroll", 36 }, ui.close_hint }

-- Plan the footer first so the caller can size its scrollable viewport.
function ui.footer(columns, options)
  local count_width = options.count_width or 0
  if options.message then
    local available = columns - count_width - (count_width > 0 and 1 or 0)
    local fit_message = options.fit_message or fit_tail
    return { paint("33", fit_message(display(options.message), available)) }
  end
  return footer_hints(options.hints, columns, count_width, options.wrap)
end

function ui.divider(columns)
  local inset = columns >= 3 and 1 or 0
  return string.rep(" ", inset) .. paint("2;90", string.rep("─", columns - inset * 2))
end

function ui.place_footer(frame, rows, columns, footer, counter, divider)
  local divider_row = rows - #footer
  if divider then frame[divider_row] = ui.divider(columns) end
  for index, text in ipairs(footer) do
    frame[divider_row + index] = text
  end
  if #footer > 0 and counter then
    counter = fit_tail(counter, columns)
    frame[rows] = frame[rows] .. go_to(rows, columns - width(counter) + 1) .. paint("90", counter)
  end
end

-- Keep cursor movement and clearing consistent across views, and redraw only changed rows.
function ui.render(frame, drawn, rows)
  local changes = {}
  for row = 1, rows do
    local content = frame[row] or ""
    if content ~= drawn[row] then
      changes[#changes + 1] = go_to(row, 1) .. clear_line .. content
      drawn[row] = content
    end
  end
  if #changes > 0 then
    io.write(table.concat(changes))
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
  local saved = assert(stty("-g")):gsub("%s+$", "")
  assert(stty("raw", "-echo", "min", "0", "time", "1"))
  io.write(esc .. "[?1049h")
  if options.kitty_keys then io.write(esc .. "[>1u") end
  io.write(esc .. "[?25l" .. esc .. "[?7l" .. esc .. "[?1000h" .. esc .. "[?1006h")
  io.write(esc .. "]7501;id=" .. status.id .. ":state=idle:app=" .. status.app .. "\7")
  io.flush()
  local ok, err = pcall(run)
  io.write(esc .. "[0m" .. esc .. "[?1006l" .. esc .. "[?1000l" .. esc .. "[?7h" .. esc .. "[?25h")
  if options.kitty_keys then io.write(esc .. "[<u") end
  io.write(esc .. "[?1049l")
  io.flush()
  stty(saved)
  if not ok then error(err, 0) end
end

function ui.input(keys, options)
  local pending
  return function()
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
          if sequence == "[27u" then return "quit" end
          local button, column, row = sequence:match("^%[<(%d+);(%d+);(%d+)M$")
          if button == "0" then return "click", tonumber(row), tonumber(column) end
          if button == "64" then return "wheel_up" end
          if button == "65" then return "wheel_down" end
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

function ui.command(viewer, args, remote)
  if remote then
    -- The split runs on the terminal's host. Bundle the UI when only the client has these files.
    local source = "local ui = (function()\n" .. read_file(module_path) .. "\nend)()\n" .. read_file(viewer)
    return { "rex", "do", "-e", source, "--args", rex.json.encode(args) }
  end
  args.ui_path = module_path
  return { "rex", "do", viewer, "--args", rex.json.encode(args) }
end

return ui
