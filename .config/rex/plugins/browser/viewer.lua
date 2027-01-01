local ui = ui or dofile(rex.args.ui_path)
local args = rex.args
-- The address history is the Browser backend (dot.backend), run where this
-- viewer runs; on another Rex host it arrives with the bundle (ui.command).
local backend = require("dot.backend")
local icons = args.icons ~= false
local G = ui.glyphs -- every symbol comes from the toolkit's table, never as a character in a string
local app
local history_key = { "browser", "history" }

-- Where localhost addresses lead. Only a pane that is known to run on this
-- machine, or no work pane at all, means this machine. A plain ssh pane gets a
-- forward on its own SSH connection. Anything else is out of reach.
local function on_this_machine(where) return not args.work_block or (where and where.kind == "local") end
local function forwards(where) return where and where.kind == "ssh" and where.ssh and not where.via end
local function place_suffix(where)
  if on_this_machine(where) or not ui.host.known(where) then return "" end
  return " on " .. ui.host.label(where)
end
local function place_name(where) return ui.host.label(where) or "the work pane's machine" end
local function out_of_reach(where)
  if on_this_machine(where) or forwards(where) then return end
  if not where or where.kind == "pending" then return "Still looking for the work pane's host" end
  if where.kind == "unreachable" then return "The work pane is gone" end
  return "localhost is on " .. place_name(where) .. ", which this browser can't reach"
end

-- The second result is true when the command was cut off, so nobody knows what it
-- did. Without a result it never started.
local function command_error(result, err, failure)
  local text = (result and result.stderr or ""):gsub("%s+$", "")
  local cut_off = result ~= nil and (result.timed_out or (result.code or -1) < 0)
  return text ~= "" and text or err or failure, cut_off
end
local function history(exec, op, value)
  local result, err = backend.run({ exec = exec }, "browser", { op }, { stdin = value or "", timeout = 4 })
  if not result or not result.ok then return nil, (command_error(result, err, "History unavailable")) end
  local ok, answer = pcall(rex.json.decode, result.stdout)
  if ok and answer ~= nil then return answer end
  return nil, "History unavailable"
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
      label = "Open localhost:" .. port .. place_suffix(app.where) }
  end
  local scheme = text:match("^(%a[%w+.-]*)://")
  if scheme and scheme ~= "http" and scheme ~= "https" then return end
  local host = (text:gsub("^%a[%w+.-]*://", "")):match("^([^/:?#]+)")
  if not host or not (scheme or host:find(".", 1, true) or host == "localhost" or text:find("^[%w.-]+:%d+")) then return end
  local local_host = host == "localhost" or host:match("%.local$") or host:match("^127%.") or host:match("^192%.168%.") or host:match("^10%.")
  local url = scheme and text or ((local_host and "http://" or "https://") .. text)
  return { fallback = true, text = text, url = url, label = "Open " .. text }
end
local function split_url(url)
  local scheme, site, rest = url:match("^(https?)://([^/?#]+)(.*)$")
  return scheme, tonumber(site:match(":(%d+)$")) or (scheme == "https" and 443 or 80), rest
end

-- TCP listeners on the work pane's machine (over its ssh connection for an ssh pane),
-- read in the background while the picker is open. System ports stay hidden unless typed.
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
local history_items, listening_items = nil, {} -- no history until it was read once
local history_error, listen_error
local function merged_items()
  local merged = { fallback(typed) }
  for _, item in ipairs(listening_items) do
    if typed ~= "" or not quiet(item) then merged[#merged + 1] = item end
  end
  for _, item in ipairs(history_items or {}) do merged[#merged + 1] = item end
  return merged
end

local function history_loading() return not history_items and not history_error end
-- What a list without rows says. A failed read is not an empty history.
local unread = { title = "History unavailable", key = "Ctrl+R", hint = "Retry" }
local function unless_unread(state)
  return function() return history_items and state or unread end
end

local list = ui.grouped_list{
  icons = icons, open_on_click = true, center_empty = true, highlight_changes = true,
  -- From 120 columns, Pinned, Listening and Recent sit side by side.
  group_columns = 120,
  groups = {
    { id = "open", title = "Open", optional = true },
    { id = "pinned", title = "Pinned", loading = history_loading,
      empty = unless_unread{ title = "No pinned addresses", key = "F2", hint = "Pin selected" } },
    { id = "listening", title = "Listening", optional = true },
    { id = "recent", title = "Recent", loading = history_loading,
      empty = unless_unread{ title = "No recent addresses", hint = "Type a URL or port" } },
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
      return { label = item.label, icon = icons and tostring(G.jump) or nil, icon_style = "success", detail = tostring(G.key_enter), detail_style = "key" }
    end
    if item.listening then
      -- Pad ports to five digits so process names line up; a dash marks an owner we may not see.
      -- After a failed refresh the rows stay selectable but dim, without the live dot.
      return { label = ("%-5d"):format(item.port) .. "  " .. (item.name ~= "" and item.name or "—"),
        icon = icons and tostring(listen_error and G.idle or G.running) or nil, icon_style = listen_error and "faint" or "success",
        style = (listen_error or item.name == "") and "faint" or nil,
        -- The port already names the address; compact panes give its room to the process.
        detail = not (app and app.size and ui.compact(app.size.width)) and item.url or nil, detail_style = "muted" }
    end
    return {
      label = item.url, icon = icons and tostring(item.pinned and G.pinned or G.jump) or nil,
      icon_style = item.pinned and "warning" or "accent",
    }
  end,
}

local field = ui.search_field(list, {
  prefix = "  " .. G.prompt:pad(), placeholder = "URL, port or filter…", select_first = true,
})
local filter_changed = field.on_change
local start_address -- waits for the first known host
function field:on_change(value)
  typed, start_address = value, nil
  -- Typing only changes which rows show; it never counts as new history.
  list:quietly(list.set_items, merged_items())
  filter_changed(self, value)
end

-- A page that opened although its address could not be saved. It holds for that
-- address on that host, while the field and the selection stay as they are.
local unsaved
local function selected_url()
  local item = list:current()
  return item and item.url
end
local function host_id() return app.where and app.where.id end
local function unsaved_visit()
  if unsaved and (unsaved.where_id ~= host_id() or unsaved.typed ~= field.value
      or unsaved.selected ~= selected_url()) then unsaved = nil end
  return unsaved
end
-- The key comes first, so a narrow pane cuts the reason and not what to do.
local function saves_it(why) return "Enter saves it" + G.sep + "Page opened, but not saved in the history" + G.sep + why end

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
    local shown = app.where or ui.host.here()
    local badge = ui.host.badge(shown, w, icons) or {}
    local item = list:current()
    if item and item.listening then
      local here = on_this_machine(app.where)
      local route = (here and "Local" or forwards(app.where) and "SSH" or "Out of reach") + G.sep + tostring(item.port)
        + G.sep + (args.target and "New tab" or "Right pane")
      if ui.measure(badge) + ui.width(route) + 3 <= w then badge[#badge + 1] = { " " .. (G.sep + route), "muted" }
      else badge = { { ui.fit_head(((here and "Local" or place_name(app.where)) .. ":" .. item.port)
        + G.sep + (args.target and "New tab" or "Right pane"), w), "accent" } } end
    end
    return badge
  end }, list },
  focus = field,
  message = function()
    if unsaved_visit() then return saves_it(unsaved.why) end
    return history_error and history_error + G.sep + (G.key_ctrl + "R to retry")
  end,
  -- A reload would forget a page that is already open, and open it twice.
  can_reload = function() return not ui.saving(app) and not unsaved_visit() and not start_address end,
  counter = function() return #list.rows > 0 and list:counter() or nil end,
  -- Actions names this machine, so it is asked for before they open.
  before_frame = function() ui.host.machine_name() end,
  keys = {
    F2 = "pin", F5 = "open",
    ["\4"] = "remove", ["[100;5u"] = "remove",
    ["\24"] = "forget", ["[120;5u"] = "forget",
  },
  hints = function()
    local item = list:current()
    local hints = (field.value == "" or app.focus == list) and { ui.source_hint } or {}
    if item then hints[#hints + 1] = { "Tab", "Results", action = "tab" } end
    if item or field.value ~= "" then hints[#hints + 1] = { tostring(G.key_enter), "Open", "success" } end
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
    { G.arrow_down .. " / Tab", "Choose a filtered address, then Enter to open", short = "Select address" },
    { G.arrow_up .. " " .. G.arrow_down, "Move through history, or click an address to open", short = "Browse history" },
    { "Ctrl+U", "Clear the address field", short = "Clear address" },
    { section = "History" },
    { "F2", "Pin or unpin the highlighted address", short = "Pin / unpin" },
    { "Ctrl+D", "Remove the highlighted address", short = "Remove address", style = "danger" },
    { "Ctrl+X", "With no selection, clear recent addresses and keep pins", short = "Clear recents", style = "danger" },
    { "Ctrl+R", "Refresh history from other Rex tabs", short = "Refresh history" },
    { section = "Pane" },
    { "Ctrl+Space" + G.arrow_right + "B", "Show or hide this tab's browser", short = "Toggle browser" },
    { "Ctrl+Space" + G.arrow_right + "U", "Open the address picker", short = "Open picker" },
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

-- Every change of the history names the wanted state, one after the other.
local wanted = {} -- pins that were asked for and have not ended
local change
local function settled()
  if not change.pending then wanted = {} end
end
change = app:mutation{
  scope = "browser history", invalidates = { history_key },
  run = function(exec, input) return history(exec, input.op, input.url) end,
  on_success = function(items, input)
    settled()
    ui.queries(app.host):set(history_key, items)
    if input.op ~= "pin" and input.op ~= "unpin" then return end
    for _, item in ipairs(items) do if item.url == input.url then return end end
    app.edit_notice = "That address is no longer in the history"
  end,
  on_error = function(err)
    settled()
    app.edit_notice = err
  end,
}
local function toggle_pin(item)
  local pinned = wanted[item.url]
  if pinned == nil then pinned = item.pinned end
  wanted[item.url] = not pinned
  change:run{ op = pinned and "unpin" or "pin", url = item.url }
end

-- Ctrl+R also reads the owners of the listeners again.
local read_owners = false
local refresh = app.refresh
function app:refresh(reason)
  if reason == nil or reason == "manual" then read_owners = true end
  return refresh(self, reason)
end

-- Opening ----------------------------------------------------------------------

-- A forward goes once no browser tab shows its port any more. A process of its
-- own looks after that, and outlives the picker.
local unwatched = {}
local function watch_forwards()
  for _, forward in ipairs(unwatched) do
    local argv = { "close-tunnel", tostring(forward.port) }
    for _, word in ipairs(forward.cancel) do argv[#argv + 1] = word end
    if type(rex.exec) == "table" and rex.exec.start then
      rex.exec.start(backend.command({}, "browser", argv), { detach = true })
    end
  end
  unwatched = {}
end
local function drop_forward(exec, forward)
  if not forward then return end
  local result = exec(forward.cancel, { timeout = 5 })
  if not result or not result.ok then unwatched[#unwatched + 1] = forward end
end
-- where was just verified. The forward keeps the command that ends it, so it is
-- ended on the same host wherever the pane goes.
local function make_forward(exec, where, port)
  local local_port, detail, asked = ui.host.forward(where, port, { exec = exec })
  local spec, forward = local_port and detail or asked, nil
  if spec then
    forward = { port = spec:match("^127%.0%.0%.1:(%d+):"),
      cancel = ui.host.control(where, "cancel", { "-L", spec }, exec) }
  end
  if local_port then return forward end
  -- Without an answer the forward can exist all the same.
  unwatched[#unwatched + 1] = forward
  return nil, ("Can't reach " .. place_name(where) .. ":" .. port) + G.sep + tostring(detail)
end

-- Never let the CLI pick a different browser when several share a Rex tab.
local function find_browser(exec)
  local result, err = exec({ "terminal-browser", "ls", "--json" }, { timeout = 4 })
  if not result or not result.ok then return nil, (command_error(result, err, "Can't list the browsers")) end
  local ok, state = pcall(rex.json.decode, result.stdout)
  for _, browser in ipairs(ok and type(state) == "table" and state.browsers or {}) do
    if browser.pane and browser.pane.pane == args.target then return browser.key end
  end
  return nil, "Browser unavailable. Close the picker and try again"
end
local function page_title(url)
  -- Keep paths, query parameters and fragments out of native titles.
  local site = url:match("^https?://([^/?#]+)")
  return ui.pane_title(args.label or (G.globe + "Browser"), site and site:gsub("^.*@", "") or "Web")
end
local no_answer = "No answer from the browser, the page may be open already"
-- True, or nil with the reason and whether the page may be open all the same.
local function launch(exec, visit, browser, address)
  local result, err
  if visit.external then
    result, err = exec({ ui.mac and "open" or "xdg-open", address }, { timeout = 5 })
  elseif args.target then
    result, err = exec({ "terminal-browser", "new-tab", "--browser", browser, address }, { timeout = 6 })
  else
    -- Split the picker itself. Its sibling takes over this space when the picker exits.
    local ok, pane, why = pcall(ui.open_pane, rex,
      { position = "right", label = page_title(visit.url), command = { "terminal-browser", "open", address } })
    if ok and pane then return true end
    return nil, tostring(not ok and pane or why or "Can't open a browser pane")
  end
  if result and result.ok then return true end
  local reason, silent = command_error(result, err, "Can't open the page")
  if silent then return nil, no_answer, true end
  return nil, reason
end

-- Opens visit.text, then saves the address. Until the page is asked for, Esc
-- stops it and leaves nothing behind. From there on it runs to its end.
local function open_page(exec, visit)
  if not visit.opened then
    local found, err = history(exec, "address", visit.text)
    if not found then return nil, err end
    local url = found.url
    visit.url = url
    local browser, address, forward = nil, url, nil
    if not visit.external then
      -- The browser runs on this pane's host, which may be another Rex host.
      if not ui.here():which("terminal-browser") then
        return nil, "Install terminal-browser on this machine"
      end
      if args.target then
        browser, err = find_browser(exec)
        if not browser then return nil, err end
      end
    end
    if found.this_machine and args.work_block and not visit.here then
      local function agreed()
        local problem = out_of_reach(visit.where)
        if problem then return nil, problem end
        local where, why = ui.host.verify(exec, app, visit.where.id)
        if not where then return nil, why .. ". Nothing was opened" end
        problem = out_of_reach(where)
        if problem then return nil, problem end
        return where
      end
      local where
      where, err = agreed()
      if not where then return nil, err end
      if forwards(where) then
        -- The forward would end while the page is still open there.
        if visit.external then return nil, "localhost is on " .. place_name(where) .. ". Enter opens it from there" end
        if visit.stop then return false end
        local scheme, port, rest = split_url(url)
        forward, err = make_forward(exec, where, port)
        if not forward then return nil, err end
        where, err = agreed()
        if not where then
          drop_forward(exec, forward)
          return nil, err
        end
        address = ("%s://localhost:%s%s"):format(scheme, forward.port, rest)
      end
    end
    if visit.stop then
      drop_forward(exec, forward)
      return false
    end
    local ok, why, unsure = launch(exec, visit, browser, address)
    if forward and (ok or unsure) then unwatched[#unwatched + 1] = forward
    else drop_forward(exec, forward) end
    if not ok then return nil, why end
    if visit.external then return true end
    visit.opened = true
  end
  local items, why = history(exec, "add", visit.url)
  if items then return items end
  visit.why = why
  return nil, "Page opened, but not saved in the history" + G.sep + why
end

local visit -- the one under way
local opening = app:mutation{
  scope = "browser open", run = open_page,
  on_success = function(done, ended)
    visit = nil
    watch_forwards()
    if not done or ended.external then return end
    unsaved = nil
    if args.target then pcall(ui.focus_pane, rex, args.target, page_title(ended.url)) end
    app.closed = true
  end,
  on_error = function(err, ended)
    visit = nil
    watch_forwards()
    if not ended.opened then
      -- Another key opens it in the desktop's browser.
      app.edit_notice = (ended.external and "" or ("Enter opens it again" + G.sep + "")) .. err
      return
    end
    unsaved = ended
    if not unsaved_visit() then app.edit_notice = err
    elseif app.source then app.edit_notice = saves_it(ended.why) end
  end,
}
-- options.here opens the address as this machine sees it. options.external uses the desktop's browser.
local function open(text, options)
  if visit then app.edit_notice = "Still opening a page. Esc stops it" return end
  start_address = nil
  options = options or {}
  visit = { text = text, here = options.here, external = options.external,
    where = app.where, where_id = host_id(), typed = field.value, selected = selected_url() }
  local before = unsaved_visit()
  if before and before.text == text and before.here == visit.here and not visit.external then
    visit.opened, visit.url = true, before.url
  elseif not visit.external then unsaved = nil end
  opening:run(visit)
end

-- Esc closes the picker, and a page that is not open yet stays closed.
local handle = app.handle
function app:handle(action, ...)
  if action == "quit" and visit and #self.pages == 0 then
    visit.stop, self.closed = true, true
    return true
  end
  return handle(self, action, ...)
end
function app.on_exit()
  if visit then visit.stop = true end
end

function app.source_search()
  if app.focus == field and field.value ~= "" then return end
  return {
    view = list, input = field, title = "Address history", initial_query = field.value, label = function(item) return item.url end,
    open = function(item) open(item.url) end,
    fetch = function(exec, query)
      return ui.search_json(exec, backend.command({}, "browser", { "search" }), { stdin = query, timeout = 4 }, rex)
    end,
  }
end

-- Ctrl+P lists what the picker can do with the highlighted address.
app.actions = function()
  local item = list:current()
  local saved = item and not item.fallback and not item.listening
  local function need(ok, reason) return function() return ok end, reason end
  local some = item ~= nil
  local local_name = ui.host.machine_name() or "this machine"
  local actions = {
    { label = "Open", key = "Enter", action = "open", section = "Address", enabled = need(some, "Type or choose an address"),
      run = function() app:handle("open") end },
    { label = item and item.pinned and "Unpin" or "Pin", key = "F2", action = "pin", section = "Address",
      enabled = need(saved, "Only saved addresses can be pinned") },
    { label = "Copy URL", key = "Ctrl+C", action = "copy", section = "Address", enabled = need(some, "No address selected") },
    { label = "Remove from recent", key = "Ctrl+D", action = "remove", section = "History",
      enabled = need(saved, "Only saved addresses can be removed") },
    { label = "Clear recents", key = "Ctrl+X", action = "forget", section = "History" },
    { label = "External browser" + G.sep + local_name, section = "Address", enabled = need(some, "No address selected"),
      run = function() if list:current() then open(list:current().url, { external = true }) end end },
    { label = "Open on " .. local_name, section = "Address",
      enabled = need(some and not on_this_machine(app.where), "The work pane already runs on this machine"),
      run = function() if list:current() then open(list:current().url, { here = true }) end end },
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
-- The state of the file just before the last read. A write during or after that
-- read differs from it, also when nobody has looked at the file in between.
local read_at
app.auto_refresh = { every = 1, idle_every = 5, run = function(self)
  if self.source or not read_at then return false end
  local now = store_stamp()
  if now == read_at then return false end
  read_at = now
  ui.queries(self.host):invalidate(history_key)
  return true
end }
-- The file tells of changes, so only a failed read is repeated by the clock.
local function follow_history()
  app:observe("history", { key = history_key, every = history_error and 5 or nil, idle_every = 5,
    fetch = function(exec)
      read_at = store_stamp()
      return history(exec, "list")
    end },
    function(items, result)
      local failed = history_error ~= nil
      history_error = result.error
      if items then history_items = items end
      list:set_items(merged_items())
      if failed ~= (history_error ~= nil) then follow_history() end
    end)
end
follow_history()

-- The Listening heading carries a failed refresh and the dash legend, so rows keep their place.
local function listening_heading()
  for _, group in ipairs(list.groups) do
    if group.id == "listening" then
      local hidden = false
      for _, item in ipairs(listening_items) do hidden = hidden or item.name == "" end
      group.title = listen_error and ("Listening  " .. (G.alert + listen_error + G.sep + (G.key_ctrl + "R Retry")))
        or ("Listening" .. (hidden and "  " .. (G.sep + "— another user's process") or ""))
      group.optional = not listen_error
      group.empty = listen_error and { title = "No listeners read yet" } or nil
    end
  end
end

local function listener_problem(where, result, err)
  local label = where and where.kind ~= "local" and ui.host.label(where) or nil
  local text = result and result.stderr ~= "" and result.stderr or err
  local reason = ui.readable_error(text or "no answer", label)
  if reason:find("^Can't ") then return reason end
  -- The request can fail before it reaches the machine.
  if not result and err and not err:lower():find("time", 1, true) then return "Can't read listeners" + G.sep + err end
  -- No stderr usually means the connection hung until the read gave up.
  if not result or result.code == nil or (result.stderr or "") == "" then
    return "Can't reach " .. (label or "the work pane's machine") .. ": no answer (timed out)"
  end
  return "Can't read listeners" .. (label and " on " .. label or "")
end

-- A query for each machine, so an answer of the old one never shows for the new one.
local function follow_listeners(where)
  listening_items, listen_error = {}, nil
  if where and not ui.host.known(where) then
    app:unobserve("listeners")
    if where.kind == "unreachable" then listen_error = "The work pane is gone" end
    listening_heading()
    return list:set_items(merged_items())
  end
  app:observe("listeners", {
    key = { "browser", "listeners", where and where.id or "local" }, every = 10, idle_every = 50,
    fetch = function(exec, context)
      local before = context.data
      if where and app.where.id == where.id then where = app.where end
      local target = { host = ui.host, where = where and where.kind ~= "local" and where or nil }
      -- The scan skips the costly owner lookup while the sockets are those of the rows we have.
      local known = before and not read_owners and before.ports or ""
      local result, err = backend.run(backend.through(target, exec), "browser", { "listening", known }, { timeout = 8 })
      if not result or not result.ok then return nil, listener_problem(where, result, err) end
      read_owners = false
      local text = result.stdout or ""
      if text:find("^@@same") then return before, "No listeners read yet" end
      return { ports = text:match("@@ports ([^\n]*)"), items = parse_listeners(text) }
    end }, function(found, result)
      listening_items, listen_error = found and found.items or {}, result.error
      listening_heading()
      list:set_items(merged_items())
    end)
  listening_heading()
  list:set_items(merged_items())
end
function field:on_submit(text)
  if text ~= "" then open(text) elseif list:current() then open(list:current().url) end
end

function app:on_key(action, value)
  if not action or action == "idle" then return false end
  local item = list:current()
  if action == "forget" then
    self:confirm("Clear recent addresses? Pinned addresses will stay.", function() change:run{ op = "clear" } end)
  elseif item and not item.fallback and not item.listening and (action == "pin" or action == "remove") then
    if action == "pin" then toggle_pin(item) else change:run{ op = "remove", url = item.url } end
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

-- An address given at the start may mean localhost, so it waits for the host.
local function open_start_address()
  if start_address and not (args.work_block and app.where.kind == "pending") then open(start_address) end
end
if not ui.reload_state and args.url and args.url ~= "" then start_address = args.url end

-- Follow the work pane between machines: badge, Open row, forwards and listeners.
if args.work_block then
  ui.host.follow(app, { block = args.work_block, on_change = function(_, where)
    follow_listeners(where)
    open_start_address()
  end })
end
follow_listeners(app.where)
open_start_address()
app:run{ id = "browser-picker", app = "rex-browser" }
