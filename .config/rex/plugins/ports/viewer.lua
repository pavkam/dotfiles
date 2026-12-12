local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local session = assert(rex.session_id, "Open Ports from a Rex tab")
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

local edit_keys = { ["\7"] = "cancel", ["[103;5u"] = "cancel" }
local browse_keys = { j = "down", k = "up", g = "first", G = "last", ["?"] = "help", q = "quit" }

local map_hint = { "↵", "Map", "success" }
local unmap_hint = { "↵", "Unmap", "warning" }
local switch_hint = { "Tab", "Switch", "accent" }
local filter_hint = { "/", "Filter", "special" }
local clear_hint = { "⌃U", "Clear", "special" }
local cancel_hint = { "⌃G", "Cancel", "special" }
local shortcuts = {
  title = "Ports",
  { section = "View" },
  { "Tab", "Switch between listeners and mappings" },
  { "/", "Filter the current list" },
  { "Ctrl+U", "Clear the filter" },
  { "s", "Sort by the next column" },
  { "S", "Reverse the sort order" },
  { "Ctrl+R", "Refresh both lists" },
  { section = "Mappings" },
  { "Enter", "Map the selected TCP listener", alias = "m" },
  { "Enter", "Remove the selected mapping", alias = "u" },
  { "Ctrl+G", "Cancel the prompt" },
  { section = "Navigation" },
  { "↑ ↓", "Move selection", alias = "k j" },
  { "PgUp PgDn", "Move one page" },
  { "Home End", "Jump to the first or last row", alias = "g G" },
  { "Click", "Select a row, switch tabs or sort a column" },
  { "Wheel", "Move three rows" },
  { section = "Pane" },
  { "Ctrl+Space → o", "Toggle Ports in this tab" },
  { "F1", "Show or hide shortcuts", alias = "?" },
  { "Esc", "Close Ports", alias = "q Ctrl+Q Ctrl+C" },
}

local data, problems = { {}, {} }, {}
local active, scanned = 1, 0
local filtering, form, message, pending
local function notify(text, color) message = { text, color, os.time() + 6 } end

local function endpoint_label(value) return value ~= "" and value or "—" end

local listener_columns = {
  {
    title = "Protocol",
    key = "protocol",
    width = 8,
    style = function(row) return row.protocol == "TCP" and "accent" or "special" end,
    format = function(value, _, size)
      if size < 6 or not icons then return value end
      return (value == "TCP" and glyph.tcp or glyph.udp) .. "  " .. value
    end,
  },
  { title = "Address", key = "address", min = 5, weight = 2, tail = true },
  {
    title = "Process",
    key = "name",
    min = 6,
    min_columns = 32,
    style = function(_, _, on) return not on and "muted" or nil end,
  },
}
local mapping_columns = {
  { title = "Listen", key = "listen", min = 6, tail = true, format = endpoint_label, style = "accent" },
  { title = "Target", key = "connect", min = 6, tail = true, format = endpoint_label },
  {
    title = "State",
    key = "state",
    width = 8,
    style = function(row) return row.state == "active" and "success" or "warning" end,
  },
}
local grid = ui.table {
  columns = listener_columns,
  wheel_select = true,
  search_text = function(row) return row.search end,
}
local search = ui.field {
  prefix = "/ ",
  hidden = true,
  placeholder = "Filter",
  accept = function(_, value) return #value <= 90 end,
  on_change = function(_, value) grid:filter(value) end,
}
local tabs = ui.selector { items = {} }
local names = icons and { glyph.ports .. "  Listeners", glyph.map .. "  Mappings" } or { "Listeners", "Mappings" }

local function rebuild(id)
  grid:set_items(data[active])
  if id then grid:select_id(id) end
end

local function clear_filter()
  filtering = false
  search:set("")
  grid:filter("")
end

local function switch(tab)
  if active == tab then return end
  active, tabs.index = tab, tab
  clear_filter()
  grid.columns = active == 1 and listener_columns or mapping_columns
  grid.sorted, grid.desc = nil, nil
  rebuild()
  grid:select(1)
end
function tabs:on_change(_, index) switch(index) end

local function refresh()
  for index, scan in ipairs({ scan_listeners, scan_mappings }) do
    local entries, err = scan()
    if entries then data[index] = entries end
    problems[index] = err
  end
  scanned = os.time()
  if pending then
    for _, row in ipairs(data[2]) do
      if
        pending.before[row.id] ~= "active"
        and row.connect == pending.target
        and row.state == "active"
        and (pending.port == 0 or row.listen == "127.0.0.1:" .. pending.port)
      then
        pending = nil
        switch(2)
        notify("Mapped " .. row.listen .. " → " .. row.connect, "success")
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
      notify(result and result.ok and "Mapping ended" or reason, "warning")
    end
  end
  rebuild()
end

local port_field = ui.field {
  prefix = "Port ", placeholder = "auto",
  accept = function(_, value) return #value <= 5 and value:match("^%d*$") end,
}
local function submit()
  local row = form.row
  if form.kind == "unmap" then
    local result, err = rex.exec({ "rex", "forward", "close", "-s", session, row.id }, { timeout = 3 })
    if result and result.ok then
      notify("Closed " .. row.listen, "success")
    else
      notify(failure(result, err), "warning")
    end
  else
    local port = tonumber(port_field.value) or 0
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
      notify("That listener closed", "warning")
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
      for _, mapping in ipairs(mappings) do
        before[mapping.id] = mapping.state
      end
      pending = { job = job, target = row.target, port = port, before = before }
      message = nil
    else
      notify(failure(nil, err), "warning")
    end
  end
  form, scanned = nil, 0
end

local function start_form()
  local row = grid:current()
  if not row then return end
  if active == 2 then
    form = { kind = "unmap", row = row }
  elseif row.protocol == "UDP" then
    notify("Rex maps TCP listeners", "warning")
  elseif pending then
    notify("Waiting for the current mapping", "warning")
  else
    port_field:set("")
    form = { kind = "map", row = row }
  end
end

local rule = ui.rule()
local detail = ui.status {}
local prompt = ui.label { style = "focus" }
local header = ui.row { height = 1, gap = 1, tabs, search }
local app = ui.app {
  bracketed_paste = true,
  body = ui.column { header, rule, grid, detail, prompt, port_field },
  shortcuts = ui.edit_shortcuts(shortcuts),
  focus = grid,
  fit_message = ui.fit_head,
}

function app:on_tick(now)
  local changed = false
  if now - scanned >= 2 then
    refresh()
    changed = true
  end
  if message and now >= message[3] then
    message = nil
    changed = true
  end
  return changed
end

function app:before_frame(w, h)
  local row = grid:current()
  local info = problems[active] and { problems[active], "warning" }
    or message
    or pending and { "Mapping " .. pending.target .. "…", "accent" }
  local mapping = form and form.kind == "map"
  self.keys = (filtering or form) and not self.help_top and edit_keys or browse_keys
  self.counter = not form and grid:counter() or nil
  self.message = nil
  grid.empty = problems[active] and "View unavailable"
    or active == 1 and "No listening ports"
    or "No mappings in this session"

  search.hidden = not filtering or w < 8
  self.focus = mapping and port_field or (not form and not search.hidden) and search or grid
  listener_columns[1].width = w < 24 and 3 or 8
  listener_columns[1].title = w < 24 and "Net" or "Protocol"
  search.width = math.min(26, math.max(4, math.floor(w / 3)))
  local available = w - (search.hidden and 0 or search.width + 1)
  tabs.items = available < ui.width(names[1]) + ui.width(names[2]) + 3 and { "Listen", "Map" } or names
  if form then
    self.hints = { mapping and map_hint or { "↵", "Close mapping", "danger" }, cancel_hint, ui.close_hint }
    self.message = form.error
    detail.left = mapping and { { ui.fit_tail("127.0.0.1 on this host → " .. form.row.target, w), "muted" } }
      or nil
    if not mapping then prompt.text = "Close " .. form.row.listen .. " → " .. form.row.connect .. "?" end
  else
    self.hints = {
      ui.keys_hint,
      ui.move_hint,
      active == 1 and map_hint or unmap_hint,
      switch_hint,
      filtering and clear_hint or filter_hint,
      ui.close_hint,
    }
    detail.left = info and { info } or row and { { row.detail, "muted" } } or nil
    if info and h < 7 then self.message = info[1] end
  end
end

function app:on_layout(_, height)
  header.hidden = height < 2
  rule.hidden = height < 5 or (form and height < 6)
  detail.hidden = height < 4 or not detail.left
  prompt.hidden = not form or form.kind ~= "unmap"
  port_field.hidden = not form or form.kind ~= "map"
end

function app:on_key(key, value, col)
  if not key or key == "idle" or key == "quit" then return false end
  if form then
    if key == "cancel" then
      form = nil
    elseif key == "open" then
      submit()
      if scanned == 0 then refresh() end
    elseif form.kind == "map" then
      if key == "click" then return false end
      if port_field:handle(key, value, col) then form.error = nil end
    end
    return true
  end
  if key == "tab" or key == "backtab" then
    switch(3 - active)
  elseif key == "refresh" then
    message = nil
    refresh()
  elseif key == "open" then
    start_form()
  elseif filtering and key == "clear" then
    clear_filter()
  elseif filtering and key ~= "click" and key ~= "wheel_up" and key ~= "wheel_down" then
    if key == "up" or key == "down" or key == "page_up" or key == "page_down" then
      return grid:handle(key, value, col)
    end
    return search:handle(key, value, col)
  elseif key == "text" and value == "/" then
    filtering = true
  elseif key == "text" and ((value == "m" and active == 1) or (value == "u" and active == 2)) then
    start_form()
  else
    return false
  end
  return true
end

app:run { id = "ports-view", app = "rex-ports" }
