local ui = ui or dofile(rex.args.ui_path)
local args = rex.args
-- The address history is the Browser backend (dot.backend), run where this
-- viewer runs; on another Rex host it arrives with the bundle (ui.command).
local backend = require("dot.backend")
local icons = args.icons ~= false
local app, message
-- A work pane running plain ssh: loopback addresses mean that machine, so
-- they open through a forward on the pane's own SSH connection.
local place = ui.host and args.work_block and ui.host.where(rex, args.work_block, nil, { discover = false })
if place and not (place.kind == "ssh" and place.ssh and not place.via) then place = nil end
local function history(op, value)
  local result, err = backend.run({ exec = function(argv, opts) return app:exec(argv, opts) end }, "browser", { op },
    { stdin = value or "", timeout = 4 })
  if not result or not result.ok then
    message = err or (result and result.stderr or "History unavailable"):gsub("%s+$", "")
    return
  end
  return rex.json.decode(result.stdout)
end

-- Typed text that looks like an address gets an Open row above the history,
-- so a bare port or host is one Enter away even when nothing matches.
local typed = ""
local function fallback(text)
  text = text:match("^%s*(.-)%s*$")
  if text == "" or text:find("%s") then return end
  local port = text:match("^:?(%d+)$")
  if port then
    local n = tonumber(port)
    if n < 1 or n > 65535 then return end
    return { fallback = true, text = port, url = "http://localhost:" .. port,
      label = "Open localhost:" .. port .. (place and " on " .. place.label or "") }
  end
  local scheme = text:match("^(%a[%w+.-]*)://")
  if scheme and scheme ~= "http" and scheme ~= "https" then return end
  local host = (text:gsub("^%a[%w+.-]*://", "")):match("^([^/:?#]+)")
  if not host or not (scheme or host:find(".", 1, true) or host == "localhost" or text:find("^[%w.-]+:%d+")) then return end
  local local_host = host == "localhost" or host:match("%.local$") or host:match("^127%.") or host:match("^192%.168%.") or host:match("^10%.")
  local url = scheme and text or ((local_host and "http://" or "https://") .. text)
  return { fallback = true, text = text, url = url, label = "Open " .. text }
end
local function loopback(url)
  local scheme, hostport, rest = url:match("^(https?)://([^/?#]+)(.*)$")
  if not scheme then return end
  local name, port = hostport:match("^%[(.-)%]:?(%d*)$")
  if not name then name, port = hostport:match("^([^:]+):?(%d*)$") end
  name = name and name:lower()
  if not name or not (name == "localhost" or name == "::1" or name:match("^127%.") or name:match("%.localhost$")) then return end
  return scheme, tonumber(port) or (scheme == "https" and 443 or 80), rest
end

-- Cancels a forward once no browser tab shows its port any more.
local function watch(spec, local_port)
  local cancel = type(rex.exec) == "table" and rex.exec.start and ui.host.control(place, "cancel", { "-L", spec })
  if not cancel then return end
  local args = { "close-tunnel", tostring(local_port) }
  for _, word in ipairs(cancel) do args[#args + 1] = word end
  rex.exec.start(backend.command({}, "browser", args), { detach = true })
end

local tunnels = {}
local function through_tunnel(url)
  if not place then return url end
  local scheme, port, rest = loopback(url)
  if not scheme then return url end
  local local_port = tunnels[port]
  if not local_port then
    local spec
    local_port, spec = ui.host.forward(place, port)
    if not local_port then return nil, "Cannot reach " .. place.label .. ":" .. port .. " · " .. tostring(spec) end
    tunnels[port] = local_port
    watch(spec, local_port)
  end
  return ("%s://localhost:%d%s"):format(scheme, local_port, rest)
end
-- TCP listeners on the work pane's machine (over its ssh connection for an ssh pane),
-- read in the background while the picker is open. System ports stay hidden unless typed.
local listen_place = ui.host and args.work_block and ui.host.where(rex, args.work_block, nil, { discover = false })
local system_ports = { [22] = true, [25] = true, [53] = true, [111] = true, [143] = true, [587] = true,
  [631] = true, [993] = true }
-- Dev servers lead; daemons and ephemeral ports (32768 and up) wait for a typed filter.
local dev_names = { "node", "python", "ruby", "deno", "bun", "java", "php", "go", "rails", "vite", "next", "uvicorn",
  "gunicorn", "flask", "jupyter", "hugo", "caddy", "nginx", "http" }
local daemons = { sshd = true, systemd = true, ["systemd-resolve"] = true, cupsd = true, rpcbind = true,
  containerd = true, dockerd = true, avahi = true }
local function dev_server(name)
  name = name:lower()
  for _, prefix in ipairs(dev_names) do
    if name:sub(1, #prefix) == prefix then return true end
  end
  return false
end
local function quiet(item)
  return system_ports[item.port] or item.port >= 32768 or daemons[item.name] ~= nil
end
local function reachable(hostname)
  hostname = hostname:gsub("^%[(.*)%]$", "%1")
  return hostname == "*" or hostname == "0.0.0.0" or hostname == "::" or hostname == "::1"
    or hostname:match("^127%.") ~= nil or hostname == "localhost"
end
-- Parse ss -H -ltnp or lsof -F0pcn output into one item per port.
local function parse_listeners(text)
  local ports, mode, name, programs = {}, nil, nil, {}
  local function add(socket, owner, pid)
    local hostname, port = (socket or ""):match("^(.*):(%d+)$")
    port = tonumber(port)
    if not port or port == 0 or not reachable(hostname) then return end
    local item = ports[port] or { port = port, names = {}, pids = {} }
    if owner and owner ~= "" then item.names[owner] = true end
    if pid then item.pids[pid] = owner end
    ports[port] = item
  end
  for line in (text .. "\n"):gmatch("(.-)\n") do
    if line == "@@ss" or line == "@@lsof" or line == "@@ps" then mode = line:sub(3)
    elseif mode == "ps" then
      local pid, argv0 = line:match("^%s*(%d+)%s+(%S+)")
      -- Process titles such as "sshd: alex [priv]" keep only the program name.
      if pid then programs[pid] = (argv0:match("([^/]+)$") or argv0):gsub(":$", "") end
    elseif mode == "ss" then
      local socket, rest = line:match("^%S+%s+%d+%s+%d+%s+(%S+)%s+%S+%s*(.*)$")
      if socket then add(socket, rest:match('"([^"]*)"'), rest:match("pid=(%d+)")) end
    elseif mode == "lsof" then
      for field in line:gmatch("[^%z]+") do
        local key, value = field:sub(1, 1), field:sub(2)
        if key == "p" then name = nil elseif key == "c" then name = value elseif key == "n" then add(value, name) end
      end
    end
  end
  local items = {}
  for port, item in pairs(ports) do
    -- Prefer the program each owner runs over its thread or process title.
    for pid, owner in pairs(item.pids) do
      local program = programs[pid]
      if program and program ~= owner then item.names[owner or ""] = nil item.names[program] = true end
    end
    local names = {}
    for owner in pairs(item.names) do names[#names + 1] = ui.display(owner) end
    table.sort(names)
    local scheme = (port == 443 or port == 8443) and "https" or "http"
    items[#items + 1] = { listening = true, port = port, name = table.concat(names, ", "),
      url = scheme .. "://localhost:" .. port }
  end
  for _, item in ipairs(items) do
    item.rank = dev_server(item.name) and 1 or item.name ~= "" and 2 or 3
  end
  table.sort(items, function(a, b)
    if a.rank ~= b.rank then return a.rank < b.rank end
    return a.port < b.port
  end)
  return items
end
local history_items, listening_items = {}, {}
local listen_error, listen_scan
-- The last scan's listening sockets; the scan skips the costly owner lookup while they match.
local listen_ports
local function with_fallback(items)
  if items then
    history_items = {}
    for _, item in ipairs(items) do
      if not item.fallback and not item.listening then history_items[#history_items + 1] = item end
    end
  end
  local merged = { fallback(typed) }
  for _, item in ipairs(listening_items) do
    if typed ~= "" or not quiet(item) then merged[#merged + 1] = item end
  end
  for _, item in ipairs(history_items) do
    if not item.fallback and not item.listening then merged[#merged + 1] = item end
  end
  return merged
end

local list = ui.grouped_list{
  icons = icons, open_on_click = true, center_empty = true, highlight_changes = true,
  -- From 120 columns, Pinned, Listening and Recent sit side by side.
  group_columns = 120,
  groups = {
    { id = "open", title = "Open", optional = true },
    { id = "pinned", title = "Pinned", empty = { title = "No pinned addresses", key = "F2", hint = "Pin selected" } },
    { id = "listening", title = "Listening", optional = true },
    { id = "recent", title = "Recent", empty = { title = "No recent addresses", hint = "Type a URL or port" } },
  },
  -- The field doubles as an address bar, so a filter with no hits can still open.
  empty = function(_, query)
    if query == "" then return { title = "No addresses yet", hint = "Type a port, URL or host" } end
    local shown = ui.fit_head(query, 24)
    return { title = "No saved address matches “" .. shown .. "”", short = "No matches", hint = "Type a port, URL or host" }
  end,
  group_of = function(item)
    return item.fallback and "open" or item.listening and "listening" or item.pinned and "pinned" or "recent"
  end,
  id_of = function(item) return (item.fallback and "open:" or item.listening and "listen:" or "") .. item.url end,
  -- The Open row always matches the text it was made from.
  search_text = function(item)
    if item.listening then return item.port .. " " .. item.name .. " " .. item.url end
    return item.fallback and typed or item.url
  end,
  format = function(item)
    if item.fallback then
      return { label = item.label, icon = icons and "↗" or nil, icon_style = "success", detail = "↵", detail_style = "key" }
    end
    if item.listening then
      -- Pad ports to five digits so process names line up; a dash marks an owner we may not see.
      -- After a failed refresh the rows stay selectable but dim, without the live dot.
      return { label = ("%-5d"):format(item.port) .. "  " .. (item.name ~= "" and item.name or "—"),
        icon = icons and (listen_error and "○" or "●") or nil, icon_style = listen_error and "faint" or "success",
        style = (listen_error or item.name == "") and "faint" or nil,
        -- The port already names the address; compact panes give its room to the process.
        detail = not (app and app.size and ui.compact(app.size.width)) and item.url or nil, detail_style = "muted" }
    end
    return {
      label = item.url, icon = icons and (item.pinned and "★" or "↗") or nil,
      icon_style = item.pinned and "warning" or "accent",
    }
  end,
}

local field = ui.search_field(list, {
  prefix = "  › ", placeholder = "URL, port or filter…", select_first = true,
})
local filter_changed = field.on_change
function field:on_change(value)
  typed = value
  -- Typing only changes which rows show; it never counts as new history.
  list:quietly(list.set_items, with_fallback(list.items))
  filter_changed(self, value)
end
app = ui.app {
  icons = icons,
  bracketed_paste = true,
  selection_value = function(self)
    if self.focus == field and field.value ~= "" then return field.value end
    local item = list:current()
    return item and item.url or field.value
  end,
  body = ui.column{ field, ui.rule{ badge = function(w)
    -- The shared route badge: listeners and loopback addresses are read where it says.
    local shown = listen_place and listen_place.kind ~= "unreachable" and listen_place or ui.host.here(rex)
    local badge = ui.host.badge(shown, w, icons) or {}
    local item = list:current()
    if item and item.listening then
      local route = (place and "SSH" or "Local") .. " · " .. item.port .. " · " .. (args.target and "New tab" or "Right pane")
      if ui.measure(badge) + ui.width(route) + 3 <= w then badge[#badge + 1] = { " · " .. route, "muted" }
      else badge = { { ui.fit_head((place and place.label or "Local") .. ":" .. item.port ..
        (args.target and " · New tab" or " · Right pane"), w), "accent" } } end
    end
    return badge
  end }, list },
  focus = field, message = function() return message end,
  counter = function() return #list.rows > 0 and list:counter() or nil end,
  keys = {
    F2 = "pin", F5 = "open",
    ["\4"] = "remove", ["[100;5u"] = "remove",
    ["\24"] = "forget", ["[120;5u"] = "forget",
  },
  hints = function()
    local item = list:current()
    local hints = (field.value == "" or app.focus == list) and { ui.source_hint } or {}
    if item then hints[#hints + 1] = { "Tab", "Results", action = "tab" } end
    if item or field.value ~= "" then hints[#hints + 1] = { "↵", "Open", "success" } end
    if item and item.listening then hints[#hints + 1] = { "Ctrl+C", "Copy URL", action = "copy" } end
    if item and not item.fallback and not item.listening then
      hints[#hints + 1] = ui.move_hint
      hints[#hints + 1] = { "F2", "Pinned", "warning", checked = not not item.pinned, action = "pin" }
    end
    hints[#hints + 1] = field.value ~= "" and { "Esc", "Clear", "special" } or ui.close_hint
    return hints
  end,
  shortcuts = ui.edit_shortcuts {
    title = "Terminal Browser",
    { section = "Addresses" },
    { "Enter", "Open a URL, domain or port (3000 opens localhost)", short = "Open address", alias = "F5" },
    { "SSH", "From a pane running ssh, localhost addresses open on that machine through an SSH forward", short = "Forward localhost" },
    { "Listening", "Servers listening on the work pane's machine, refreshed while the picker is open", short = "Live listeners" },
    { "↓ / Tab", "Choose a filtered address, then Enter to open", short = "Select address" },
    { "↑ ↓", "Move through history, or click an address to open", short = "Browse history" },
    { "Ctrl+U", "Clear the address field", short = "Clear address" },
    { section = "History" },
    { "F2", "Pin or unpin the highlighted address", short = "Pin / unpin" },
    { "Ctrl+D", "Remove the highlighted address", short = "Remove address", style = "danger" },
    { "Ctrl+X", "With no selection, clear recent addresses and keep pins", short = "Clear recents", style = "danger" },
    { "Ctrl+R", "Refresh history from other Rex tabs", short = "Refresh history" },
    { section = "Pane" },
    { "Ctrl+Space → B", "Show or hide this tab's browser", short = "Toggle browser" },
    { "Ctrl+Space → U", "Open the address picker", short = "Open picker" },
    { "Esc", "Clear the field, then dismiss the picker", short = "Clear / close" },
  },
}

-- The address field doubles as a filter. Keep editing shortcuts available
-- after moving into history, while copy and Enter still target the chosen URL.
local binding = app.binding
function app:binding(raw)
  local action = binding(self, raw)
  if action or self.focus ~= list or field.value == "" then return action end
  return ui.edit_key(field, raw)
end

local function update(op, value)
  local items = history(op, value)
  if items then list:set_items(with_fallback(items)) end
end

-- Ctrl+R re-reads history and retries the listener scan at once.
function app:on_refresh(reason)
  update("list")
  if reason ~= "initial" and listen_scan then
    if self.cancel_read then self:cancel_read() end
    listen_ports = nil -- Ctrl+R always re-reads owners
    listen_scan(self)
  end
end

local function launch(url, original)
  -- Keep paths, query parameters and fragments out of native titles.
  local site = (original or url):match("^https?://([^/?#]+)")
  local title = ui.pane_title(args.label or "🌐 Browser", site and site:gsub("^.*@", "") or "Web")
  if args.target then
    -- Never let the CLI pick a different browser when several share a Rex tab.
    local result, err = rex.exec({ "terminal-browser", "ls", "--json" }, { timeout = 4 })
    if not result or not result.ok then return nil, err or "Cannot list browsers" end
    local state = rex.json.decode(result.stdout)
    for _, browser in ipairs(state.browsers or {}) do
      if browser.pane and browser.pane.pane == args.target then
        result, err = rex.exec({ "terminal-browser", "new-tab", "--browser", browser.key, url }, { timeout = 6 })
        if not result or not result.ok then return nil, err or "Cannot open a browser tab" end
        rex.session.set_block_label{ block_id = args.target, label = title }
        rex.session.focus_block{ block_id = args.target }
        return true
      end
    end
    return nil, "Browser unavailable. Close the picker and try again."
  end

  -- Split the picker itself. Its sibling takes over this space when the picker exits.
  return rex.session.new_split{
    anchor_id = rex.block_id, direction = "horizontal", side = "after", focus = true,
    layout = { block = {
      flavor = "com.superlogical.terminal.shell", label = title,
      options = { command = { "terminal-browser", "open", url } },
    } },
  }
end

local browser_installed
local function open(text)
  local url = history("normalize", text)
  if not url then return end
  -- The browser runs on this pane's host, which may be another Rex host.
  if browser_installed == nil then
    browser_installed = ui.here():which("terminal-browser") ~= nil
  end
  if not browser_installed then
    message = "Install terminal-browser on " .. (ui.here():hostname() or "this host")
    return
  end
  local target, problem = through_tunnel(url)
  if not target then app.focus, message = field, problem return end
  local ok, err = launch(target, url)
  if not ok then message = err return end
  if history("add", url) then app.closed = true end
end

function app.source_search()
  if app.focus == field and field.value ~= "" then return end
  return {
    view = list, input = field, title = "Address history", initial_query = field.value, label = function(item) return item.url end,
    open = function(item, page)
      open(item.url)
      if message then page.edit_notice = message end
    end,
    run = function(page, query, _, done)
      ui.read_search_json(page, backend.command({}, "browser", { "search" }), { stdin = query, timeout = 4 }, done)
    end,
  }
end

-- Ctrl+P lists what the picker can do with the highlighted address.
app.actions = function()
  local item = list:current()
  local saved = item and not item.fallback and not item.listening
  local function need(ok, reason) return function() return ok end, reason end
  local some = item ~= nil
  local function open_with(command)
    return function()
      local it = list:current()
      if not it then return end
      local result, err = rex.exec({ command, it.url }, { timeout = 5 })
      if not result or not result.ok then message = err or (result and result.stderr) or "Cannot open " .. it.url end
    end
  end
  local local_name = ui.here():hostname() or "this machine"
  local actions = {
    { label = "Open", key = "Enter", action = "open", section = "Address", enabled = need(some, "Type or choose an address"),
      run = function() app:handle("open") end },
    { label = item and item.pinned and "Unpin" or "Pin", key = "F2", action = "pin", section = "Address",
      enabled = need(saved, "Only saved addresses can be pinned") },
    { label = "Copy URL", key = "Ctrl+C", action = "copy", section = "Address", enabled = need(some, "No address selected") },
    { label = "Remove from recent", key = "Ctrl+D", action = "remove", section = "History",
      enabled = need(saved, "Only saved addresses can be removed") },
    { label = "Clear recents", key = "Ctrl+X", action = "forget", section = "History" },
    { label = "External browser · " .. local_name, section = "Address", enabled = need(some, "No address selected"),
      run = open_with(ui.mac and "open" or "xdg-open") },
    { label = "Open on " .. local_name, section = "Address",
      enabled = need(place ~= nil and some, "The work pane already runs on this machine"),
      run = function()
        local it = list:current()
        if not it then return end
        -- Skip the tunnel: open the address as this machine sees it.
        local ok, err = launch(it.url)
        if not ok then message = err elseif history("add", it.url) then app.closed = true end
      end },
    { label = "Refresh", key = "Ctrl+R", action = "refresh", section = "Picker" },
  }
  return actions
end

function list:on_open(item) open(item.fallback and item.text or item.url) end

-- History written by other panes: SQLite bumps the file change counter in its
-- header (4 bytes at offset 24) on every write, so reading it costs no process.
local state_home = os.getenv("XDG_STATE_HOME")
if not state_home or state_home == "" then state_home = (os.getenv("HOME") or "") .. "/.local/state" end
local history_store = args.history_store or state_home .. "/rex/browser.sqlite3"
local function store_stamp()
  local file = io and io.open and io.open(history_store, "rb")
  if not file then return "missing" end
  file:seek("set", 24)
  local counter = file:read(4) or ""
  local size = file:seek("end") or 0
  file:close()
  return counter .. ":" .. size
end
local stamp
local function check_history(self)
  if self.source then return false end
  local now = store_stamp()
  local changed = stamp ~= nil and now ~= stamp
  stamp = now
  if changed then update("list") end
  return changed
end

-- Quiet background scan; needs an asynchronous exec so input never waits on ss or ssh.
-- The Listening heading carries a failed refresh and the dash legend, so rows keep their place.
local function listening_heading()
  for _, group in ipairs(list.groups) do
    if group.id == "listening" then
      local hidden = false
      for _, item in ipairs(listening_items) do hidden = hidden or item.name == "" end
      group.title = listen_error and ("Listening  ⚠ " .. listen_error .. " · ⌃R Retry")
        or ("Listening" .. (hidden and "  · — another user's process" or ""))
      group.optional = not listen_error
      group.empty = listen_error and { title = "No listeners read yet" } or nil
    end
  end
end

local function scan_listeners(self)
  if self.pending_read or type(rex.exec) ~= "table" or not rex.exec.start then return false end
  -- The Browser backend lists listeners on the work pane's machine.
  local where = listen_place and listen_place.kind ~= "local" and listen_place or nil
  local argv = backend.command({ exec = rex.exec, host = ui.host, where = where }, "browser", { "listening", listen_ports or "" })
  if not argv then return false end
  self:read_async(argv, { timeout = 8 }, function(result, err)
    if not result or not result.ok then
      local label = listen_place and listen_place.kind ~= "local" and ui.host.label(listen_place) or nil
      local reason = ui.readable_error((result and result.stderr ~= "" and result.stderr) or err or "no answer", label)
      if not reason:find("^Can't ") then
        -- No stderr usually means the connection hung until the read gave up.
        local silent = not result or result.code == nil or (result.stderr or "") == ""
        reason = silent and ("Can't reach " .. (label or "the work pane's machine") .. ": no answer (timed out)")
          or ("Can't read listeners" .. (label and " on " .. label or ""))
      end
      local changed = listen_error ~= reason
      listen_error = reason
      listening_heading()
      list:set_items(with_fallback())
      return changed
    end
    local stdout = result.stdout or ""
    if stdout:find("^@@same") then
      local changed = listen_error ~= nil
      listen_error = nil
      if changed then listening_heading() list:set_items(with_fallback()) end
      return changed
    end
    listen_ports = stdout:match("@@ports ([^\n]*)")
    listen_error = nil
    listening_items = parse_listeners(stdout)
    listening_heading()
    list:set_items(with_fallback())
    return true
  end)
  return false
end
listen_scan = scan_listeners
-- The history stamp every second (no process); listeners every fifth pass. Idle and hidden
-- panes back off through the scheduler.
local ticks = 0
app.auto_refresh = { every = 1, idle_every = 5, run = function(self)
  ticks = ticks + 1
  local changed = check_history(self)
  if ticks % 10 == 1 then scan_listeners(self) end
  return changed
end }
function field:on_submit(text)
  if text ~= "" then open(text) elseif list:current() then open(list:current().url) end
end

function app:on_key(action, value)
  if not action or action == "idle" then return false end
  message = nil
  local item = list:current()
  if action == "forget" then
    self:confirm("Clear recent addresses? Pinned addresses will stay.", function() update("clear") end)
  elseif item and not item.fallback and not item.listening and (action == "pin" or action == "remove") then
    update(action, item.url)
  elseif action == "down" and self.focus == field and item then
    self.focus = list
  elseif action == "up" and self.focus == list and list.index == 1 then
    self.focus = field
  elseif (self.focus == list or action == "quit") and ui.search_input(field, action, value) then
    self.focus = field
  else
    return false
  end
  return true
end

-- Follow the work pane between machines: badge, Open row, tunnels and listeners.
if ui.host and ui.host.follow and args.work_block then
  ui.host.follow(app, { block = args.work_block, on_change = function(self, where)
    listen_place = where
    place = (where.kind == "ssh" and where.ssh and not where.via) and where or nil
    tunnels, listening_items, listen_ports = {}, {}, nil
    list:set_items(with_fallback())
    -- A read still running for the old machine must not refill Listening.
    if self.cancel_read then self:cancel_read() end
    scan_listeners(self)
  end })
end

if args.url and args.url ~= "" then open(args.url) end
if not app.closed then
  app:refresh("initial")
  scan_listeners(app)
  app:run{ id = "browser-picker", app = "rex-browser" }
end
