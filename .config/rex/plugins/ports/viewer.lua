local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local paint, fit, width = ui.paint, ui.fit_head, ui.width
local session = assert(rex.session_id, "Open Ports from a Rex tab")
local terminal = "com.superlogical.terminal"
local esc = "\27"
local csi = esc .. "["
local icons = rex.args.icons ~= false
local glyph = {
  ports = "",
  map = "",
  tcp = "󰈀",
  udp = "󰖩",
}

local function clean(value)
  local text = ui.display((tostring(value or ""):gsub("[\r\n\t]", " ")))
  return (text:match("^%s*(.-)%s*$"))
end

local function endpoint(host, port)
  if host:find(":", 1, true) then host = "[" .. host .. "]" end
  return host .. ":" .. port
end

local function add_listener(listeners, protocol, socket, family, owners)
  local host, port = (socket or ""):match("^(.*):(%d+)$")
  port = tonumber(port)
  if not host or port == 0 or host:find("->", 1, true) then return end
  if protocol ~= "TCP" and protocol ~= "UDP" then return end
  host = host:gsub("^%[(.*)%]$", "%1")
  if host == "*" then host = family == "IPv6" and "::" or "0.0.0.0" end
  local target = host == "0.0.0.0" and "127.0.0.1" or host == "::" and "::1" or host
  local address = endpoint(host, port)
  local id = protocol .. " " .. address
  local row = listeners[id] or {
    id = id, protocol = protocol, address = address, port = port,
    target = endpoint(target, port), owners = {},
  }
  for pid, name in pairs(owners) do row.owners[pid] = name end
  listeners[id] = row
end

local function parse_lsof(output, listeners)
  local pid, name, family, protocol
  for raw in output:gmatch("[^%z]+") do
    local field = raw:gsub("^\n", "")
    local key, value = field:sub(1, 1), field:sub(2)
    if key == "p" then pid, name, family, protocol = value, nil, nil, nil end
    if key == "c" then name = clean(value) end
    if key == "f" then family, protocol = nil, nil end
    if key == "t" then family = value end
    if key == "P" then protocol = value end
    if key == "n" and pid then
      add_listener(listeners, protocol, value, family, { [pid] = name or "" })
    end
  end
end

local function parse_ss(output, listeners)
  for line in output:gmatch("[^\n]+") do
    local protocol, address, processes = line:match("^(%S+)%s+%S+%s+%d+%s+%d+%s+(%S+)%s+%S+%s*(.*)$")
    if protocol then
      local owners = {}
      for name, pid in processes:gmatch('"([^"]*)",pid=(%d+)') do owners[pid] = clean(name) end
      add_listener(listeners, protocol:upper(), address, "IPv6", owners)
    end
  end
end

local lsof = { command = { "lsof", "-nP", "-w", "+c", "0", "-iTCP", "-sTCP:LISTEN", "-iUDP", "-F0pcnPt" },
  parse = parse_lsof }
local ss = { command = { "ss", "-H", "-lntup" }, parse = parse_ss }
local system = rex.exec{ "uname", "-s" }
local readers = system and system.stdout:match("^Linux") and { ss, lsof } or { lsof, ss }

local function scan_listeners()
  for _, reader in ipairs(readers) do
    local result = rex.exec(reader.command, { timeout = 2 })
    local empty = result and reader == lsof and result.code == 1 and result.stdout == "" and result.stderr == ""
    if result and (result.ok or empty) then
      local listeners = {}
      reader.parse(result.stdout, listeners)
      local rows = {}
      for _, row in pairs(listeners) do
        local names, processes, seen = {}, {}, {}
        for pid, name in pairs(row.owners) do
          if name == "" then name = "PID " .. pid end
          if not seen[name] then names[#names + 1], seen[name] = name, true end
          processes[#processes + 1] = name .. " (" .. pid .. ")"
        end
        table.sort(names)
        table.sort(processes)
        row.name = #names > 0 and table.concat(names, ", ") or "Unknown process"
        row.detail = #processes > 0 and table.concat(processes, "  ·  ") or row.name
        row.search = (row.id .. " " .. row.detail):lower()
        rows[#rows + 1] = row
      end
      table.sort(rows, function(a, b)
        if a.port ~= b.port then return a.port < b.port end
        return a.id < b.id
      end)
      return rows
    end
  end
  return nil, "Can't read host listeners. Check lsof or ss."
end

local function failure(result, err)
  return clean(result and result.stderr ~= "" and result.stderr or err or "Rex command failed")
end

local function scan_mappings()
  local result, err = rex.exec({ "rex", "forward", "ls", "-s", session, "--json" }, { timeout = 2 })
  if not result or not result.ok then return nil, failure(result, err) end
  local data, decode_err = rex.json.decode(result.stdout)
  if not data then return nil, failure(nil, decode_err) end
  local rows = {}
  for _, forward in ipairs(data.forwards or {}) do
    local listen, connect = clean(forward.listen), clean(forward.connect)
    local direction = forward.direction == "local" and "Client → host" or "Host → client"
    local state = clean(forward.state)
    local flow = (listen ~= "" and listen or "—") .. " → " .. (connect ~= "" and connect or "—")
    rows[#rows + 1] = {
      id = forward.block_id, state = state, listen = listen, connect = connect,
      search = (flow .. " " .. state .. " " .. direction .. " " .. clean(forward.client_label)):lower(),
      detail = direction .. "  ·  " .. state .. "  ·  " .. (forward.connections or 0) .. " connections",
    }
  end
  return rows
end

local function tty(command, argument)
  local argv = { "sh", "-c", command }
  if argument then argv[4], argv[5] = "stty", argument end
  local result, err = rex.exec(argv)
  if not result or not result.ok then return nil, failure(result, err) end
  return (result.stdout:gsub("%s+$", ""))
end

local keys = {
  ["\3"] = "quit", ["\17"] = "quit", ["[99;5u"] = "quit", ["[113;5u"] = "quit",
  ["\18"] = "refresh", ["[114;5u"] = "refresh",
  ["\r"] = "enter", ["\n"] = "enter", ["[13u"] = "enter",
  ["\t"] = "tab", ["[9u"] = "tab", ["[Z"] = "tab",
  ["\127"] = "backspace", ["\8"] = "backspace", ["[127u"] = "backspace",
  ["[27u"] = "escape",
  ["[A"] = "up", ["OA"] = "up", ["[B"] = "down", ["OB"] = "down",
  ["[5~"] = "page_up", ["[6~"] = "page_down",
  ["[1;9A"] = "page_up", ["[1;9B"] = "page_down",
  ["[H"] = "home", ["OH"] = "home", ["[1~"] = "home",
  ["[F"] = "end", ["OF"] = "end", ["[4~"] = "end",
  ["OP"] = "help", ["[P"] = "help", ["[11~"] = "help", ["[57364u"] = "help",
}

local map_hint = { "↵", "Map", 32 }
local unmap_hint = { "↵", "Unmap", 33 }
local switch_hint = { "Tab", "Switch", 36 }
local close_hint = { "q", "Close", 31 }
local filter_hint = { "/", "Filter", 35 }
local clear_hint = { "⎋", "Clear", 35 }
local cancel_hint = { "⎋", "Cancel", 35 }
local guide_hints = { { "F1/⎋", "Back", 35 }, { "↑↓", "Scroll", 36 } }
local shortcuts = {
  { "↑ / ↓ · j / k", "Move selection" },
  { "PgUp / PgDn", "Move by a page" },
  { "Home / End · g / G", "Jump to the first or last row" },
  { "Click / Wheel", "Select or scroll" },
  { "Tab", "Switch between Listeners and Mappings" },
  { "/ · Esc", "Filter the list or clear the filter" },
  { "Enter", "Map the selected TCP listener or remove the selected mapping" },
  { "Ctrl+R", "Refresh listeners and mappings" },
  { "q / Ctrl+Q / Ctrl+C", "Close Ports" },
  { "F1 / ?", "Toggle this shortcut guide" },
}

local pending_byte
local function read_key()
  local byte = pending_byte or io.read(1)
  pending_byte = nil
  if not byte then return end
  if byte ~= esc then
    if keys[byte] then return keys[byte] end
    if byte:match("^[ -~]$") then return "text", byte end
    return
  end
  local sequence = io.read(1)
  if sequence ~= "[" and sequence ~= "O" then
    pending_byte = sequence
    return "escape"
  end
  for _ = 1, 32 do
    byte = io.read(1)
    if not byte then return end
    sequence = sequence .. byte
    if byte:match("[@-~]") then
      local button, col, row = sequence:match("^%[<(%d+);(%d+);(%d+)M$")
      if button == "0" then return "click", tonumber(row), tonumber(col) end
      if button == "64" then return "wheel_up" end
      if button == "65" then return "wheel_down" end
      return keys[sequence]
    end
  end
end

local function view()
  local data = { {}, {} }
  local problems = {}
  local active, selected, top, visible = 1, 1, 1, 0
  local shown, previous_frame = {}, {}
  local filter, form, message, pending
  local rows, columns, checked, scanned = 24, 80, 0, 0
  local first_tab_end, second_tab_start, second_tab_end = 1, 1, 1
  local first_data_row = 3
  local help_top, help_count

  local function notify(text, color)
    message = { text, color, os.time() + 6 }
  end

  local function rebuild(id)
    id = id or (shown[selected] and shown[selected].id)
    shown = {}
    local term = filter and filter:lower()
    local found
    for _, row in ipairs(data[active]) do
      if not term or row.search:find(term, 1, true) then
        shown[#shown + 1] = row
        if row.id == id then found = #shown end
      end
    end
    selected = found or math.max(1, math.min(selected, #shown))
  end

  local function switch(tab)
    if active == tab then return end
    active, selected, top, filter, shown = tab, 1, 1, nil, {}
    rebuild()
  end

  local function refresh()
    for index, scan in ipairs({ scan_listeners, scan_mappings }) do
      local entries, err = scan()
      if entries then data[index] = entries end
      problems[index] = err
    end
    scanned = os.time()
    if pending then
      for _, row in ipairs(data[2]) do
        if pending.before[row.id] ~= "active" and row.connect == pending.target and row.state == "active"
          and (pending.port == 0 or row.listen == "127.0.0.1:" .. pending.port) then
          pending = nil
          switch(2)
          notify("Mapped " .. row.listen .. " → " .. row.connect, "32")
          rebuild(row.id)
          return
        end
      end
      if not pending.job:running() then
        local result, err = pending.job:wait()
        local reason = failure(result, err)
        if reason:find("address already in use", 1, true) then
          reason = "Port " .. pending.port .. ": address already in use"
        end
        pending = nil
        notify(result and result.ok and "Mapping ended" or reason, "33")
      end
    end
    rebuild()
  end

  local function submit()
    local row = form.row
    if form.kind == "unmap" then
      local result, err = rex.exec({ "rex", "forward", "close", "-s", session, row.id }, { timeout = 3 })
      if result and result.ok then
        notify("Closed " .. row.listen, "32")
      else
        notify(failure(result, err), "33")
      end
    else
      local port = tonumber(form.port) or 0
      if port > 65535 then
        form.error = "Enter a port from 0 to 65535"
        return
      end
    local listeners, scan_error = scan_listeners()
    if not listeners then
      form.error = scan_error
        return
      end
    data[1], problems[1] = listeners, nil
    rebuild(row.id)
      local still_listening = false
    for _, listener in ipairs(listeners) do
        if listener.id == row.id then
          still_listening = true
          break
        end
      end
      if not still_listening then
        form = nil
        notify("That listener closed", "33")
        return
      end
      local spec = "127.0.0.1:" .. port .. ":" .. row.target
      local mappings, mapping_error = scan_mappings()
      if not mappings then
        form.error = mapping_error
        return
      end
      local job, err = rex.exec.start({ "rex", "forward", "new", "-s", session, "-L", spec }, { detach = true })
      if job then
        local before = {}
        for _, mapping in ipairs(mappings) do before[mapping.id] = mapping.state end
        pending = { job = job, target = row.target, port = port, before = before }
        message = nil
      else
        notify(failure(nil, err), "33")
      end
    end
    form, scanned = nil, 0
  end

  local function start_form()
    local row = shown[selected]
    if not row then return end
    if active == 2 then
      form = { kind = "unmap", row = row }
    elseif row.protocol == "UDP" then
      notify("Rex maps TCP listeners", "33")
    elseif pending then
      notify("Waiting for the current mapping", "33")
    else
      form = { kind = "map", row = row, port = "" }
    end
  end

  local function draw_tabs(frame)
    local tab_width, search = columns
    if filter and columns >= 12 then
      search = " / " .. ui.fit_tail(filter, math.min(24, math.floor(columns / 3) - 3)) .. " "
      tab_width = columns - width(search) - 1
    end
    local listeners = icons and glyph.ports .. "  Listeners" or "Listeners"
    local mappings = icons and glyph.map .. "  Mappings" or "Mappings"
    local first = fit(listeners, tab_width)
    local first_width = width(first)
    local second = fit(mappings, tab_width - first_width - 3)
    first_tab_end, second_tab_start = first_width, first_width + 4
    second_tab_end = second_tab_start + width(second) - 1
    frame[1] = paint(active == 1 and "1;4;36" or "90", first)
    if second ~= "" then
      frame[1] = frame[1] .. "   " .. paint(active == 2 and "1;4;36" or "90", second)
    end
    if search then
      frame[1] = frame[1] .. ui.go_to(1, columns - width(search) + 1) .. paint("7;36", search)
    end
  end

  local function draw_table(frame)
    local gutter = columns >= 12 and (icons and 5 or 2) or 0
    local gap = columns >= 35 and 2 or columns >= 5 and 1 or 0
    local space = columns - gutter - 2 * gap
    local left, middle
    if active == 1 then
      left = math.min(8, math.max(1, math.floor(space / 3)))
      local remaining = space - left
      local process_width = math.min(7, math.floor(remaining / 3))
      middle = math.min(46, remaining - process_width, math.max(15, math.floor(remaining * 0.6)))
    else
      local state_width = math.min(8, math.floor(space / 3))
      left = math.min(48, math.floor((space - state_width) / 2))
      middle = math.min(48, space - state_width - left)
    end
    local widths = { left, middle, space - left - middle }
    local stops = { gutter + 1, gutter + left + gap + 1, gutter + left + middle + 2 * gap + 1 }
    local icon_column = 3
    local spacing = string.rep(" ", gap)

    local function table_line(row, cells, colors, on, icon)
      local parts = {}
      local selection = ui.selection
      local background = on and selection.background or nil
      if gutter > 0 and on then
        parts[#parts + 1] = paint(selection.marker, "❯ ", background)
      end
      if gutter > 2 and icon then
        parts[#parts + 1] = ui.go_to(row, icon_column) .. paint(colors[1], fit(icon, gutter - 2, on), background)
      end
      local protocol_heading = active == 1 and gutter > 2 and row == first_data_row - 1
      for index, cell_width in ipairs(widths) do
        local start = stops[index]
        if index == 1 and protocol_heading then
          cell_width = cell_width + start - icon_column
          start = icon_column
        end
        local value = fit(cells[index], cell_width, on)
        if on and index < #widths then value = value .. spacing end
        if value ~= "" then
          parts[#parts + 1] = ui.go_to(row, start) .. paint(colors[index], value, background)
        end
      end
      parts[#parts + 1] = csi .. "0m"
      return table.concat(parts)
    end

    if first_data_row >= 3 then
      local headings = active == 1 and { "Protocol", "Address", "Process" } or { "Listen", "Target", "State" }
      local header_row = first_data_row - 1
      local style = ui.table_heading_style
      frame[header_row] = table_line(header_row, headings, { style, style, style })
    end
    if #shown == 0 and visible >= 1 then
      local empty = problems[active] and "View unavailable"
        or filter and "No matches"
        or active == 1 and "No listening ports" or "No mappings in this session"
      frame[first_data_row] = paint("90", fit(string.rep(" ", gutter) .. empty, columns))
    end

    for index = top, math.min(#shown, top + visible - 1) do
      local entry = shown[index]
      local on = index == selected
      local cells, colors, icon
      if active == 1 then
        local tcp = entry.protocol == "TCP"
        cells = { entry.protocol, ui.fit_tail(entry.address, middle), entry.name }
        colors = { tcp and "36" or "35", on and ui.selection.text or "39", on and "97" or "90" }
        icon = tcp and glyph.tcp or glyph.udp
      else
        local listen = ui.fit_tail(entry.listen ~= "" and entry.listen or "—", left)
        local connect = ui.fit_tail(entry.connect ~= "" and entry.connect or "—", middle)
        cells = { listen, connect, entry.state }
        colors = { on and ui.selection.text or "36", on and "97" or "39", entry.state == "active" and "32" or "33" }
        icon = glyph.map
      end
      local row = first_data_row + index - top
      frame[row] = table_line(row, cells, colors, on, icon)
    end
  end

  local function draw()
    local frame, details = {}, {}
    local guide = help_top and ui.shortcuts(columns, shortcuts)
    help_count = guide and #guide or 0
    local header_rows = 1
    if not guide then
      if rows >= 5 then
        header_rows = 3
        frame[2] = ui.divider(columns)
      elseif rows >= 4 then
        header_rows = 2
      end
    end
    first_data_row = header_rows + 1
    local room = rows - header_rows
    local total = guide and help_count or #shown
    local action_hint = active == 1 and map_hint or unmap_hint
    local hints = guide and guide_hints
      or { ui.keys_hint, ui.move_hint, action_hint, switch_hint, filter and clear_hint or filter_hint, close_hint }
    local counter_width = not guide and form and 0 or 2 * #tostring(total) + 1
    local footer_message
    if not guide then
      local info = problems[active] and { problems[active], "33" } or message
        or pending and { "Mapping " .. pending.target .. "…", "36" }
      local row = shown[selected]
      if form then
        local unmap = form.kind == "unmap"
        local prompt = unmap and ("Close " .. form.row.listen .. " → " .. form.row.connect .. "?")
          or "Port " .. (form.port == "" and "auto" or form.port .. "▏")
        hints = { unmap and { "↵", "Close mapping", 31 } or map_hint, cancel_hint }
        if room >= 2 then
          if not unmap and room >= 5 then
            details[1] = { "127.0.0.1 on this host → " .. form.row.target, "2" }
          end
          details[#details + 1] = { prompt, "1;36" }
          footer_message = form.error
        else
          footer_message = form.error or prompt
        end
      elseif info then
        if room >= 4 then details[1] = info else footer_message = info[1] end
      elseif row and room >= 5 then
        details[1] = { row.detail, "2" }
      end
    end

    local footer = room >= 1 and ui.footer(columns, {
      hints = hints, count_width = counter_width, wrap = room >= 5,
      message = footer_message, fit_message = fit,
    }) or {}
    local divider = #footer > 0 and room >= #footer + #details + 2
    local body_end = rows - #footer - (divider and 1 or 0)
    visible = math.max(0, body_end - header_rows - #details)
    if guide then
      frame[1] = paint("1;36", fit("Ports / Shortcuts", columns))
      help_top = math.max(1, math.min(help_top, help_count - math.max(1, visible) + 1))
      for index = help_top, math.min(help_count, help_top + visible - 1) do
        frame[index - help_top + first_data_row] = guide[index]
      end
    else
      if selected < top then top = selected end
      if selected >= top + visible then top = selected - visible + 1 end
      top = math.max(1, math.min(top, #shown - visible + 1))
      draw_tabs(frame)
      draw_table(frame)
    end
    for index, detail in ipairs(details) do
      frame[body_end - #details + index] = paint(detail[2], fit(detail[1], columns))
    end
    local position = guide and help_top or (#shown == 0 and 0 or selected)
    local counter = counter_width > 0 and position .. "/" .. total or nil
    ui.place_footer(frame, rows, columns, footer, counter, divider)
    ui.render(frame, previous_frame, rows)
  end

  local steps = { up = -1, down = 1, wheel_up = -3, wheel_down = 3 }
  local browse_keys = { j = "down", k = "up", g = "home", G = "end", ["?"] = "help", q = "quit" }
  local function navigate(index, total, action)
    local step = steps[action]
    if action == "page_up" then step = -math.max(1, visible) end
    if action == "page_down" then step = math.max(1, visible) end
    if action == "home" then return 1 end
    if action == "end" then return math.max(1, total) end
    if step then return math.max(1, math.min(index + step, total)) end
    return index
  end
  local dirty = true
  while true do
    local now = os.time()
    if scanned == 0 or now - scanned >= 2 then
      refresh()
      dirty = true
    end
    if message and now >= message[3] then message, dirty = nil, true end
    if now ~= checked then
      local size = rex.block.call(terminal, "size")
      if size and size.rows > 0 and size.columns > 0 and (size.rows ~= rows or size.columns ~= columns) then
        rows, columns, previous_frame, dirty = size.rows, size.columns, {}, true
      end
      checked = now
    end
    if dirty then
      draw()
      dirty = false
    end

    local action, value, col = read_key()
    if action == "text" and (help_top or not (form or filter)) then
      action = browse_keys[value] or action
    end
    if action == "quit" then return end
    if action then dirty = true end
    if (action == "help" and not form) or (help_top and action == "escape") then
      help_top = not help_top and 1 or nil
    elseif help_top then
      help_top = navigate(help_top, help_count, action)
    elseif form then
      if action == "escape" then
        form = nil
      elseif action == "enter" then
        submit()
      elseif form.kind == "map" and action == "backspace" then
        form.port, form.error = form.port:sub(1, -2), nil
      elseif form.kind == "map" and action == "text" and value:match("%d") and #form.port < 5 then
        form.port, form.error = form.port .. value, nil
      end
    elseif action == "enter" then
      start_form()
    elseif action == "tab" then
      switch(3 - active)
    elseif action == "refresh" then
      message, scanned = nil, 0
    elseif action == "click" and value == 1 then
      if col <= first_tab_end then switch(1) end
      if col >= second_tab_start and col <= second_tab_end then switch(2) end
    elseif action == "click" and value >= first_data_row and value < first_data_row + visible then
      local clicked = top + value - first_data_row
      if shown[clicked] then selected = clicked end
    elseif action == "text" and filter then
      if #filter < 90 then
        filter = filter .. value
        rebuild()
      end
    elseif action == "backspace" and filter then
      filter = filter:sub(1, -2)
      rebuild()
    elseif action == "escape" and filter then
      filter = nil
      rebuild()
    elseif action == "text" then
      if value == "/" then filter = "" end
      if (value == "m" and active == 1) or (value == "u" and active == 2) then start_form() end
    else
      selected = navigate(selected, #shown, action)
    end
  end
end

local saved = assert(tty("stty -g < /dev/tty"))
assert(tty("stty raw -echo min 0 time 1 < /dev/tty"))
io.write(csi .. "?1049h" .. csi .. ">1u" .. csi .. "?25l" .. csi .. "?7l" .. csi .. "?1000h" .. csi .. "?1006h")
io.write(esc .. "]7501;id=ports-view:state=idle:app=rex-ports\7")
io.flush()
local ok, err = pcall(view)
io.write(csi .. "0m" .. csi .. "?1006l" .. csi .. "?1000l" .. csi .. "?7h" .. csi .. "?25h" .. csi .. "<u" .. csi .. "?1049l")
io.flush()
tty('stty "$1" < /dev/tty', saved)
if not ok then error(err, 0) end
