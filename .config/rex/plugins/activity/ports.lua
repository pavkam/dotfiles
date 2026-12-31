local ui, rex, tabs, navigate_tabs, options = ...
local session = assert(rex.session_id, "Open Ports from a Rex tab")
local forward = dofile(ui.plugin_dir() .. "forward.lua")
local route = rex.args.forward
local icons = rex.args.icons ~= false
local glyph = {
  map = "",
  tcp = "󰈀",
  udp = "󰖩",
  process = "",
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
  for _, raw in ipairs(ui.lines(output, "\0")) do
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
  for _, line in ipairs(ui.lines(output)) do
    local protocol, address, processes = line:match("^(%S+)%s+%S+%s+%d+%s+%d+%s+(%S+)%s+%S+%s*(.*)$")
    if protocol then
      local owners = {}
      for name, pid in processes:gmatch('"([^"]*)",pid=(%d+)') do owners[pid] = clean(name) end
      add_listener(listeners, protocol:upper(), address, "IPv6", owners)
    end
  end
end

-- Sockets of other users show no owner without root. Mark them as hidden
-- instead of naming an unknown process on every row, and list the user's
-- own listeners first.
local function listener_rows(listeners)
  local rows = {}
  for _, row in pairs(listeners) do
    local names, processes, seen, identities = {}, {}, {}, {}
    for pid, name in pairs(row.owners) do
      if name == "" then name = "PID " .. pid end
      if not seen[name] then names[#names + 1], seen[name] = name, true end
      local label = name .. " (" .. pid .. ")"
      processes[#processes + 1] = label
      if ui.program_kind(name) then identities[label] = ui.identity(label, name, icons) end
    end
    table.sort(names)
    table.sort(processes)
    row.owned = #names > 0
    row.name = row.owned and table.concat(names, ", ") or "—"
    for i, name in ipairs(names) do names[i] = ui.process_name(name, icons) end
    row.display_name = row.owned and table.concat(names, ", ") or nil
    row.search = (row.id .. " " .. table.concat(processes, "  ·  ")):lower()
    for i, label in ipairs(processes) do processes[i] = identities[label] or label end
    row.detail = row.owned and table.concat(processes, "  ·  ") or nil
    if not next(identities) then row.process_icon = glyph.process end
    rows[#rows + 1] = row
  end
  table.sort(rows, function(a, b)
    if a.owned ~= b.owned then return a.owned end
    if a.port ~= b.port then return a.port < b.port end
    return a.id < b.id
  end)
  return rows
end

local function failure(result, err)
  return clean(result and result.stderr ~= "" and result.stderr or err or "Rex command failed")
end

local function port_of(address) return tonumber(address:match(":(%d+)$")) end
local function canonical(address) return (address:gsub("^localhost:", "127.0.0.1:")) end

local function mapping_rows(text)
  local data, decode_err = rex.json.decode(text)
  if not data then return nil, failure(nil, decode_err) end
  local rows = {}
  for _, forward in ipairs(data.forwards or {}) do
    local listen, connect = clean(forward.listen), clean(forward.connect)
    local remote = forward.direction == "remote"
    rows[#rows + 1] = {
      id = forward.block_id, state = clean(forward.state), listen = listen, connect = connect, remote = remote,
      target = remote and listen or connect, port = port_of(remote and connect or listen),
      connections = forward.connections or 0, client = clean(forward.client_label), client_id = forward.client,
    }
  end
  return rows
end

local function scan_mappings(exec)
  local result, err = exec({ "rex", "forward", "ls", "-s", session, "--json" }, { timeout = 2 })
  if not result or not result.ok then return nil, failure(result, err) end
  return mapping_rows(result.stdout)
end

-- One background pass reads the listeners and Rex's forwards, so input never
-- waits on ss, lsof or the rex CLI: the backend's "activity ports" with the
-- system name, the session and "remote" to leave out this session's forwards.
local backend = require("dot.backend")
local function ports_args(where_flag) return { "ports", options.shared.system or "", session, where_flag or "" } end

local function scan_sections(text)
  local out, at, name = {}, 1, nil
  while true do
    local s = text:find("@@", at, true)
    while s and s > 1 and text:sub(s - 1, s - 1) ~= "\n" do s = text:find("@@", s + 2, true) end
    local e = s and text:find("\n", s + 2, true)
    if name then out[name] = text:sub(at, s and s - 1 or nil) end
    if not e then return out end
    name, at = text:sub(s + 2, e - 1), e + 1
  end
end

-- Listeners from a scan's sections, or nil and the reason.
local function listeners_of(parts)
  if not (parts.ss or parts.lsof) then return nil, "Can't read host listeners. Check lsof or ss." end
  local found = {}
  if parts.ss then parse_ss(parts.ss, found) else parse_lsof(parts.lsof, found) end
  return listener_rows(found)
end

-- This machine's listeners at once, for mapping and search.
local function scan_listeners(exec)
  local result = exec(backend.command({}, "activity", ports_args("remote")), { timeout = 4, stdin = "" })
  if not result or not result.ok then return nil, "Can't read host listeners. Check lsof or ss." end
  return listeners_of(scan_sections(result.stdout or ""))
end

-- A mapping belongs to a TCP endpoint, never just to a matching port number.
-- Keep separate rows for additional forwards and targets without a live listener.
local function combine(listeners, mappings)
  local rows, targets, groups = {}, {}, {}
  for _, listener in ipairs(listeners) do
    if listener.protocol == "TCP" then
      targets[listener.address] = listener
      targets[listener.target] = targets[listener.target] or listener
    end
  end
  local function add(listener, mapping)
    local row = {}
    if listener then
      for k, v in pairs(listener) do row[k] = v end
      row.listener_id = listener.id
    else
      row.protocol = port_of(mapping.target) and "TCP" or "Unix"
      row.address = mapping.target ~= "" and mapping.target or "—"
      row.name = mapping.remote and "Reverse mapping" or "Mapping only"
      row.search = row.address .. " " .. row.name
    end
    if mapping then
      row.mapping, row.mapped = mapping, mapping.port
      row.id = "forward:" .. mapping.id
      local direction = mapping.remote and "Host → client" or "Client → host"
      local client = route and forward.on_client(route, mapping) and route.client or mapping.client
      if route and client ~= "" then
        local server = clean(route.server)
        client = clean(client)
        direction = mapping.remote and server .. " → " .. client or client .. " → " .. server
      end
      row.segments = {
        { text = direction, icon = glyph.map },
        { text = mapping.listen .. " → " .. mapping.connect },
        { text = mapping.state, style = mapping.state == "active" and "success" or "warning" },
        { text = mapping.connections .. (mapping.connections == 1 and " connection" or " connections") },
      }
      if not route then row.segments[#row.segments + 1] = { text = mapping.client } end
      for _, segment in ipairs(row.segments) do row.search = row.search .. " " .. segment.text end
    end
    row.segments = row.segments or {}
    if row.detail then row.segments[#row.segments + 1] = { text = row.detail, icon = row.process_icon }
    elseif listener and not listener.owned and not mapping then
      row.segments[#row.segments + 1] = { text = "Owner hidden: another user's process (needs sudo)", style = "muted" }
    end
    rows[#rows + 1] = row
  end
  for _, mapping in ipairs(mappings) do
    local listener = targets[canonical(mapping.target)]
    if listener then
      local group = groups[listener] or {}
      group[#group + 1] = mapping
      groups[listener] = group
    end
  end
  for _, listener in ipairs(listeners) do
    local group = groups[listener]
    if group then
      for _, mapping in ipairs(group) do add(listener, mapping) end
    else
      add(listener)
    end
  end
  for _, mapping in ipairs(mappings) do
    if not targets[canonical(mapping.target)] then add(nil, mapping) end
  end
  return rows
end

local keys = {
  F4 = "edit_mapping", F2 = "save_mapping", F7 = "toggle_mine",
  ["\7"] = "cancel", ["[103;5u"] = "cancel",
  ["\20"] = "sort_next", ["[116;5u"] = "sort_next",
  ["\2"] = "sort_reverse", ["[98;5u"] = "sort_reverse",
  ["\4"] = "unmap", ["[100;5u"] = "unmap", ["[57349u"] = "delete",
}
local shortcuts = {
  title = "Ports",
  { section = "Mapped port" },
  { "F4", "Edit the selected TCP listener’s mapped port", short = "Edit mapping", alias = "Enter" },
  { "F2", "Save the mapped port", short = "Save mapping", alias = "Enter" },
  { "0", "Let Rex choose a free port. A blank new mapping also uses auto.", short = "Auto port" },
  { "Backspace", "Unmap" },
  { "Delete", "Ask before removing the selected mapping when the filter is empty", short = "Unmap" },
  { "Ctrl+D", "Remove a mapping after confirmation, even while filtering", short = "Unmap" },
  { "Esc", "Cancel the edit or confirmation", short = "Cancel", alias = "Ctrl+G" },
  { section = "Navigation" },
  { "↑ ↓", "Move selection" },
  { "PgUp PgDn", "Move one page" },
  { "Home End", "Jump to the first or last row", short = "First / last" },
  { "Click", "Select a row or sort a column", short = "Select / sort" },
  { "Double-click", "Edit the mapped port on a TCP row", short = "Edit mapping" },
  { "Wheel", "Move three rows" },
  { "Ctrl+T", "Sort by the next column", short = "Next sort column" },
  { "Ctrl+B", "Reverse the sort order", short = "Reverse sort" },
  { "Ctrl+R", "Refresh listeners and mappings", short = "Refresh ports" },
  { "F7", "Show only your own listeners and Rex mappings", short = "Mine only" },
  { section = "Owners" },
  { "—", "The listener belongs to another user. Its owner needs sudo to read, so it is hidden.", short = "Owner hidden" },
  { section = "Pane" },
  { "Tab Shift+Tab", "Switch tabs" },
  { "Ctrl+Space → A", "Toggle Activity" },
  { "Esc", "Close Activity" },
}

local listeners, mappings, scanned = {}, {}, false
local form, pending, problem, app
local function notify(text, kind)
  if app then app:notify(text, kind) end
end
local protocol = {
  title = "Protocol", key = "protocol", width = 8,
  style = function(row) return row.protocol == "TCP" and "accent" or "special" end,
  format = function(value, _, size)
    if not icons or value == "Unix" then return value end
    local mark = value == "TCP" and glyph.tcp or glyph.udp
    -- A narrow column shows the icon alone rather than both.
    if size < 6 then return mark end
    return mark .. "  " .. value
  end,
}
-- Fit the address to keep the mapped port close to the listener.
local address = { title = "Address", key = "address", min = 5, tail = true, fit = 42 }
local mapped = {
  title = "Mapped port", width = 12, align = "right",
  value = function(row) return row.mapped or 0 end,
  format = function(_, row, size)
    if form and form.remove and form.row == row then return { { "Close?", "danger" } } end
    if pending and pending.row == row.id then return { { "…", "warning" } } end
    if not row.mapping then return { { "—", "muted" } } end
    local prefix = icons and size >= 9 and glyph.map .. "  " or ""
    local value = row.mapped and tostring(row.mapped) or "Socket"
    return { { prefix .. value, row.mapping.state == "active" and "success" or "warning" } }
  end,
}
local process_column = {
  title = "Process", key = "name", min = 7, min_columns = 42, align = "right",
  format = function(value, row) return row.display_name or value end,
  style = function(row, _, selected)
    if not row.owned and not row.mapping then return selected and "selected_muted" or "muted" end
    return not selected and "bright" or nil
  end,
}
local full_columns = { protocol, address, mapped, process_column }
local lean_columns = { protocol, address, process_column }
local grid = ui.table {
  columns = full_columns,
  row_bold = function(row) return row.mapping ~= nil end,
  -- New or changed listeners and mappings glow once (rows keyed by string IDs).
  highlight_changes = true,
  wheel_select = true, center_empty = true,
  search_text = function(row) return row.search end,
}
local port_field = ui.field {
  placeholder = "auto", style = "focus",
  accept = function(_, value) return #value <= 5 and value:match("^%d*$") end,
  on_change = function() if form then form.error = nil end end,
}

local function same_mapping(old, current)
  return old.id == current.id and old.listen == current.listen and old.connect == current.connect
    and old.remote == current.remote
end

local function still_open(forwards, mapping)
  for _, current in ipairs(forwards) do
    if same_mapping(mapping, current) then return true end
  end
  return false
end

local function close_mapping(exec, mapping)
  local result, err = exec({ "rex", "forward", "close", "-s", session, mapping.id }, { timeout = 3 })
  if result and result.ok then return true end
  -- It may have closed although the reply was lost.
  local forwards = scan_mappings(exec)
  if forwards and not still_open(forwards, mapping) then return true end
  return false, failure(result, err)
end

local function active_ids(forwards)
  local ids = {}
  for _, mapping in ipairs(forwards) do ids[mapping.id] = mapping.state == "active" or nil end
  return ids
end

-- A forward to the target that was not there before. Another pane or computer
-- can open one too, so alone this never proves whose it is.
local function find_new(forwards, change, known, port)
  for _, current in ipairs(forwards) do
    if not known[current.id] and not (change.old and change.old.id == current.id)
      and not current.remote and current.state == "active"
      and current.connect == change.target and current.listen:match("^127%.0%.0%.1:%d+$")
      and forward.on_client(route, current) and (port == 0 or current.port == port) then return current end
  end
end

-- Forwards known before a request whose outcome was never seen, by target. The
-- next try looks for what that request opened, instead of opening another.
local unconfirmed = {}

local function refused(change, reason)
  if reason:find("address already in use", 1, true) then
    reason = "Port " .. change.port .. ": address already in use"
  end
  return nil, reason
end

-- The forward that a process of this machine opened. Rex knows the process
-- behind each local client, so this needs no output of the forward: nobody
-- reads that for as long as it lives, and a full pipe would stop it.
local function forward_of(job, forwards)
  local listed, clients = rex.call("client.list", {}), {}
  for _, client in ipairs(listed and listed.clients or {}) do
    local peer = client.principal
    if peer and peer.transport == "unix" and peer.pid == job.pid then clients[client.client_id] = true end
  end
  for _, current in ipairs(job.pid and forwards or {}) do
    if clients[current.client_id] and current.state == "active" then return current end
  end
end

-- Ask for a forward and wait until Rex lists it. Returns the mapping, the list
-- and whether it is certainly the one asked for. false when the viewer closed
-- first, or nil and a reason.
local function open_mapping(exec, change, known)
  local port, job, doubt = change.port, nil, nil
  if ui.remote or route then
    local argv, reason = forward.request(rex, route, change.target, port)
    if not argv then return nil, reason end
    unconfirmed[change.target] = unconfirmed[change.target] or known
    local result, err = exec(argv, { timeout = 12, detach = true })
    local response = result and result.ok and rex.json.decode(result.stdout)
    local receipt = response and response.result
    if receipt and (receipt.error or receipt.port) then unconfirmed[change.target] = nil end
    if receipt and receipt.error then return refused(change, receipt.error) end
    -- Only one program can listen on a port there, so a confirmed one is ours.
    if receipt and receipt.port then port = receipt.port
    else doubt = "No port confirmed by the viewing Mac: " .. failure(result, err) end
  else
    local reason
    job, reason = rex.exec.start({ "rex", "forward", "new", "-s", session, "-L",
      "127.0.0.1:" .. port .. ":" .. change.target }, { detach = true })
    if not job then return nil, failure(nil, reason) end
  end
  -- About 8 s, as long as the viewing Mac waits for its own port.
  local likely, listed
  for attempt = 1, 16 do
    local ended = job and not job:running()
    local forwards = scan_mappings(exec)
    local found
    if forwards and job then
      found = forward_of(job, forwards)
      likely, listed = find_new(forwards, change, known, port), forwards
    elseif forwards then found = find_new(forwards, change, known, port) end
    if found then
      unconfirmed[change.target] = nil
      return found, forwards, not doubt
    end
    if ended then
      local result, err = job:wait()
      return refused(change, result and result.ok and "Mapping ended" or failure(result, err))
    end
    -- The forward outlives the viewer. Only a replacement has more to do.
    if app.closed and not change.old then return false end
    if attempt < 16 then exec({ "sleep", "0.5" }, { timeout = 2 }) end
  end
  -- It runs and a forward like it is listed, but Rex did not name its process.
  if likely then return likely, listed, false end
  -- Nothing may open later that was reported as failed.
  if job then job:kill() end
  return nil, doubt or "Forward missing from this session"
end

-- One change of a mapping, checked against fresh lists right before it runs.
local function change_mapping(exec, change)
  local forwards, err = scan_mappings(exec)
  if not forwards then return nil, err end
  local old = change.old
  if old and not still_open(forwards, old) then return nil, "Mapping changed or closed" end
  if change.remove then
    local ok, reason = close_mapping(exec, old)
    if not ok then return nil, reason end
    return { closed = old, forwards = forwards }
  end
  local found, certain
  local lost = unconfirmed[change.target]
  if lost then
    found = find_new(forwards, change, lost, change.port)
    if found then unconfirmed[change.target] = nil end
  end
  if not found then
    local live, scan_error = scan_listeners(exec)
    if not live then return nil, scan_error end
    local listening = false
    for _, listener in ipairs(live) do
      if listener.id == change.listener_id then listening = true break end
    end
    if not listening then return nil, "That listener closed" end
    local where, moved = ui.host.verify(exec, app, change.host_id)
    if not where then return nil, "Not mapped: " .. moved end
    -- What is listed now is not what this change opens.
    forwards, err = scan_mappings(exec)
    if not forwards then return nil, err end
    -- The lookups took a moment. If this page closed meanwhile, open nothing.
    if app.closed then return false end
    found, forwards, certain = open_mapping(exec, change, active_ids(forwards))
    if not found then return found, forwards end
  end
  local done = { mapping = found, forwards = forwards }
  local replaced = old and old.id ~= found.id and still_open(forwards, old)
  if not certain then
    -- Without proof the user's mapping stays, and nothing else is closed.
    done.warning = found.listen .. " is mapped, but maybe by another pane."
      .. (replaced and " The old mapping stays open." or "")
  elseif replaced then
    -- Rex has no in-place port change. Only retire the original after the
    -- replacement is live, and only if the original still has both endpoints.
    local ok, reason = close_mapping(exec, old)
    if ok then done.closed = old
    else done.warning = "New port active. Old mapping still open: " .. reason end
  end
  return done
end

local mine_only = false
local function visible_rows(live, forwards)
  local rows = combine(live or listeners, forwards or mappings)
  if not mine_only then return rows end
  local kept = {}
  for _, row in ipairs(rows) do
    if row.owned or row.mapping then kept[#kept + 1] = row end
  end
  return kept
end

-- The machine the work pane is on, when that is not this host. Listeners
-- are read there; mapping them through Rex is not offered yet. A place that is
-- pending or lost counts too: it gets no command, never this host's.
local function remote(where)
  return where and where.kind ~= "local" and where or nil
end

-- Prefer ss on the other machine; the backend falls back to lsof.
local function scan_request(where)
  return backend.request({ host = ui.host, where = where }, "activity",
    where and { "ports", "Linux", "", "remote" } or ports_args(), { timeout = where and 8 or 4, stdin = "" })
end

-- One scan of a machine, shared by every reader of its ports. One part can
-- fail alone, and then the last good answer of that part stays up.
local function scan_key(where) return { "activity", "ports", session, where and where.id or "local" } end

local function read_ports(exec, where)
  local result, err = scan_request(where)(exec)
  if not result or not result.ok then
    if not where then return nil, failure(result, err) end
    local _, message = ui.host.classify(result, err)
    return nil, (ui.host.label(where) or "Remote host") .. ": " .. (message or failure(result, err))
  end
  local parts = scan_sections(result.stdout or "")
  local found = {}
  found.listeners, found.listener_error = listeners_of(parts)
  if parts.forwards then
    found.mappings, found.mapping_error = mapping_rows(parts.forwards)
  else
    found.mapping_error = clean(parts.forwarderror ~= "" and parts.forwarderror or "Rex command failed")
  end
  return found
end

local held
local function show_scan(found, result)
  -- The rows stay in place under an open form.
  if form then held = { found, result } return end
  if result.error and remote(app.where) then
    -- Never keep another machine's stale listeners: name it and the reason.
    listeners, mappings = {}, {}
  elseif found and not result.error then
    listeners, mappings = found.listeners or listeners, found.mappings or mappings
  end
  scanned, problem = true, result.error or found and (found.listener_error or found.mapping_error)
  grid:set_items(visible_rows())
end

-- Reads nothing until the first lookup of the host has answered.
local function follow_scan()
  if app.where and app.where.kind == "pending" then return end
  local where = remote(app.where)
  -- Every 2 s while in use, less often once idle or hidden.
  -- The same machine can be reached by a new ssh process since the last read.
  app:observe("scan", { key = scan_key(where), every = 2, idle_after = 15,
    fetch = function(exec) return read_ports(exec, remote(app.where)) end }, show_scan)
end

-- Store lists that a write or a search has just read on this machine.
local function store_scan(live, forwards)
  ui.queries(app.host):set(scan_key(), function(old)
    return { listeners = live or old and old.listeners, mappings = forwards }
  end)
end

local function finish()
  grid:edit_cell()
  form = nil
  if held then
    local found, result = held[1], held[2]
    held = nil
    show_scan(found, result)
  end
end

local function can_edit(row)
  if remote(app.where) then return false end
  return row.listener_id and row.protocol == "TCP" and (not row.mapping or
    (not row.mapping.remote and row.mapping.listen:match("^127%.0%.0%.1:%d+$")))
end

local function start_form(remove)
  local row = grid:current()
  if not row then return end
  if pending then return notify("Waiting for the current mapping", "warning") end
  local old = row.mapping
  if remove and not old then return end
  local where = remote(app.where)
  if where then return notify("Mapping ports on " .. (ui.host.label(where) or "that host") .. " is not supported yet", "warning") end
  if row.protocol == "UDP" then return notify("Rex maps TCP listeners", "warning") end
  if not can_edit(row) then remove = true end
  notify(nil)
  form = { row = row, remove = remove }
  if not remove then
    port_field:set(old and tostring(old.port) or "")
    if old then port_field:handle("select_all") end
    grid:edit_cell(3, port_field)
  end
end

local changes = nil

local function change_ended(done)
  pending = nil
  if not done then return end
  local open, current = {}, done.mapping
  for _, mapping in ipairs(done.forwards) do
    if not done.closed or mapping.id ~= done.closed.id then open[#open + 1] = mapping end
  end
  store_scan(nil, open)
  -- When the pane has moved on, the rows are those of another machine.
  if current and not remote(app.where) then grid:select_id("forward:" .. current.id) end
  if done.warning then notify(done.warning, "warning")
  elseif current then notify("Mapped " .. current.listen .. " → " .. current.connect, "success")
  else notify("Closed " .. done.closed.listen, "success") end
end

local function submit(app)
  local row = form.row
  local old = row.mapping
  local port = tonumber(port_field.value) or 0
  if not form.remove then
    if port > 65535 then form.error = "Enter a port from 0 to 65535" return end
    if old and port_field.value == "" then
      grid:edit_cell()
      form.remove = true
      return
    end
    if old and port == old.port and old.state == "active" and forward.on_client(route, old) then
      return finish()
    end
  end
  local target = old and old.connect or row.target
  if route and not form.remove then target = canonical(target) end
  changes = changes or app:mutation{
    scope = "mapping", run = change_mapping, invalidates = { scan_key() }, on_success = change_ended,
    on_error = function(err)
      notify(err, "warning")
      change_ended()
    end,
  }
  -- The change keeps the row it was asked for, wherever the selection goes.
  pending = { row = row.id, listener_id = row.listener_id, old = old, remove = form.remove, target = target,
    port = port, host_id = (app.where or ui.host.here(rex)).id }
  finish()
  changes:run(pending)
end

local mine_box = tabs and ui.checkbox {
  label = "Mine only", short = "Mine", shortcut = "F7", action = "toggle_mine",
  on_change = function(_, checked)
    mine_only = checked
    -- Showing fewer rows is not a change in the data: no glow.
    grid:quietly(grid.set_items, visible_rows())
    if app.source then app.source:schedule() end
  end,
}
if tabs and options.tab_options then
  options.shared.prefs:bind(mine_box)
  mine_only = mine_box.checked
  options.tab_options.ports = { mine_box }
  local scanning = ui.spinner and ui.spinner("braille")
  options.tab_badges.ports = function(available)
    -- No count before the first scan answers: a zero would be a guess.
    if not scanned then
      return { { (scanning and scanning:frame(os.clock()) .. " " or "") .. "Scanning…", "muted" } }
    end
    local hidden = 0
    for _, row in ipairs(listeners) do if not row.owned then hidden = hidden + 1 end end
    local total = #listeners
    local choices = {
      { { total .. (total == 1 and " listener" or " listeners"), "accent" },
        { hidden > 0 and " · " .. hidden .. " owners hidden" or "", "text" } },
      { { total .. " listeners", "accent" }, { hidden > 0 and " · " .. hidden .. " hidden" or "", "text" } },
      { { tostring(total), "accent" } },
    }
    -- Lead with the shared route badge (Local, SSH → host, Rex → host).
    local where = app and (remote(app.where) or ui.host.here(rex))
    local host = where and ui.host.badge(where, math.max(0, available - 8), icons) or {}
    if ui.measure(host) == 0 then host = {} end
    local room = available - (#host > 0 and ui.measure(host) + 3 or 0)
    for _, spans in ipairs(choices) do
      if ui.measure(spans) <= room then
        if #host == 0 then return spans end
        local out = {}
        for _, span in ipairs(host) do out[#out + 1] = span end
        out[#out + 1] = { " · ", "muted" }
        for _, span in ipairs(spans) do out[#out + 1] = span end
        return out
      end
    end
    if #host > 0 then return host end
  end
end

local detail = ui.status{ icons = icons }
local grid_body = ui.column{ tabs, grid, detail }
local compact_body = ui.column{ tabs, port_field, detail }
app = ui.app {
  body = grid_body,
  icons = icons, keys = keys, focus = grid,
  selection_value = function()
    if grid.cell_editor then return grid.cell_editor.field.value end
    local row = grid:current()
    if row and not form then return row.address ~= "—" and row.address or row.mapping and row.mapping.listen end
  end,
  search = function() if not form or not form.remove then return grid end end,
  shortcuts = ui.edit_shortcuts(shortcuts), fit_message = ui.fit_head,
  on_refresh = function(_, reason) if reason == "manual" then notify(nil) end end,
  option_strip = mine_box and tabs or nil,
}

-- What the latest search read, for opening one of its rows.
local searched
grid.source_search = {
  title = "Listeners and mappings", open_label = function(row)
    if not can_edit(row) then return "Show" end
    return row.mapping and "Edit" or "Map"
  end,
  label = function(row) return row.protocol .. "  " .. row.address .. "  " .. row.name end,
  copy = function(row) return row.address end,
  run = function(page, query, _, done)
    searched = nil
    -- A remote pane searches the listeners of its latest scan.
    if remote(app.where) then return done(ui.match_items(visible_rows(listeners, {}), query, grid.search_text)) end
    return page:read_async(function(exec)
      local live, err = scan_listeners(exec)
      if not live then return nil, err end
      local forwards, reason = scan_mappings(exec)
      if not forwards then return nil, reason end
      return { live = live, forwards = forwards }
    end, nil, function(scan, err)
      if not scan then return done(nil, err) end
      searched = scan
      local rows = visible_rows(scan.live, scan.forwards)
      return done(ui.match_items(rows, query, grid.search_text))
    end, true)
  end,
  open = function(row, page)
    -- The search has just scanned. The list may not have, or not this row yet.
    if searched then store_scan(searched.live, searched.forwards) end
    if problem then page.edit_notice = problem return end
    local found = false
    for _, item in ipairs(grid.items) do if item.id == row.id then found = true break end end
    if not found then
      page.edit_notice = "Port is no longer available"
      return
    end
    grid:filter("")
    grid:select_id(row.id)
    page:end_source()
    if can_edit(grid:current()) then start_form(false) end
  end,
}


function app:before_frame(w, h)
  grid.source_search.title = remote(self.where) and "Cached remote listeners" or "Listeners and mappings"
  local row = self:current_item(grid)
  -- The mapped column needs 18 cells alongside protocol and address. Keep
  -- the same edit field and caret when a resize takes that column off screen.
  local compact = form and not form.remove and w < 18
  self.body, self.focus = compact and compact_body or grid_body, compact and port_field or grid
  port_field.prefix = compact and w >= 10 and "Port " or ""
  protocol.width, protocol.title = ui.compact(w) and 4 or 8, ui.compact(w) and "Net" or "Protocol"
  mapped.width, mapped.title = ui.compact(w) and 6 or 12, ui.compact(w) and "Mapped" or "Mapped port"
  -- Compact panes drop an all-dash Mapped column so the process stays in view.
  local any_mapped = form ~= nil or pending ~= nil
  for _, item in ipairs(grid.items or {}) do if item.mapping then any_mapped = true break end end
  local columns = ui.compact(w) and not any_mapped and lean_columns or full_columns
  if grid.columns ~= columns then
    local sorted = grid.sorted and grid.columns[grid.sorted]
    grid.columns, grid.sorted = columns, nil
    for i, col in ipairs(columns) do if col == sorted then grid.sorted = i end end
  end
  process_column.min_columns = columns == lean_columns and 28 or 42
  grid.empty = problem and { title = "Ports unavailable", key = "Ctrl+R", hint = "Retry" }
    or { title = "No listening ports", key = "Ctrl+R", hint = "Refresh" }
  self.counter = grid:counter()
  self.message, detail.left, detail.segments = nil, nil, nil
  self.palette_enabled = not form
  self.footer_order = not form and options.shared.footer_order or nil
  if form then
    self.hints = { form.remove and { "↵", "Unmap", "danger" } or { "F2", "Save", "success" },
      { "Esc", "Cancel", "special" } }
    local text = form.remove and "Close " .. row.mapping.listen .. " → " .. row.mapping.connect .. "?"
      or (clean(route and route.client or "Local") .. " port → " .. row.target .. "  ·  0 for automatic")
    detail.left = { { compact and ui.fit_tail(row.target, w) or text, form.remove and "warning" or "muted" } }
    self.message = form.error or (form.remove and h < 6 and text or nil)
  else
    local info = problem and { problem, "warning" }
      or pending and { (pending.remove and "Closing " or "Mapping ") .. pending.target .. "…", "accent" }
    self.hints = { ui.views_hint, ui.move_hint }
    if row and row.protocol ~= "UDP" then
      local editable = can_edit(row)
      if editable then
        self.hints[#self.hints + 1] = { "↵", row.mapping and "Edit" or "Map", "success", action = "edit_mapping" }
      end
      if row.mapping then
        self.hints[#self.hints + 1] = { "⌃D", "Unmap", "warning", action = "unmap" }
      end
    end
    self.hints[#self.hints + 1] = ui.refresh_hint
    self.hints[#self.hints + 1] = ui.close_hint
    if info then detail.left = { info }
    elseif row then detail.segments = row.segments end
    if info and h < 7 then self.message = info[1] end
  end
end

function app:on_layout(_, height)
  detail.hidden = height - (tabs.hidden and 0 or tabs.height) < (self.body == compact_body and 2 or 3) or not (detail.left or detail.segments)
end

function app:on_key(key, y, x)
  if not key or key == "idle" or key == "close" then return false end
  if form then
    if key == "cancel" or key == "quit" then finish()
    elseif key == "open" or (key == "save_mapping" and not form.remove) then submit(self)
    elseif not form.remove then return key == "refresh" or key == "tab" or key == "backtab" or key == "accelerator" end
    return true
  end
  if navigate_tabs(key, y, x) then return true end
  if key == "open" or key == "edit_mapping" then start_form(false)
  elseif key == "backspace" or key == "delete" or key == "unmap" then
    start_form(true)
    if key == "backspace" and form then submit(self) end
  else return false end
  return true
end

-- Follow the work pane onto the machine it is on.
local work_block = rex.args.source_block or rex.args.work_block
-- Start from the machine the Processes tab already resolved, if any.
if options.shared and options.shared.where then app.where = options.shared.where() end
if work_block and ui.host and ui.host.follow then
  -- Every 2 s while in use, every 10 s once idle or hidden.
  ui.host.follow(app, { rex = rex, block = work_block, pending = true, interval = 2, idle_every = 10, hidden_every = 10,
    idle_after = 15, on_change = function(self, _, before)
      -- Another machine: its listeners are unknown until its first scan answers.
      -- What is open here belongs to the old one.
      if form then
        finish()
        notify("The work pane is on another host now", "warning")
      end
      options.shared.leave_search(self, before)
      listeners, mappings, scanned, held = {}, {}, false, nil
      grid:set_items({})
      follow_scan()
    end })
end

follow_scan()
return app
