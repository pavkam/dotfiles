local ui = ui or dofile(rex.args.ui_path)
local args = rex.args
local icons = args.icons ~= false
local app, message
-- A work pane running plain ssh: loopback addresses mean that machine, so
-- they open through a forward on the pane's own SSH connection.
local place = ui.host and args.work_block and ui.host.where(rex, args.work_block, nil, { discover = false })
if place and not (place.kind == "ssh" and place.ssh and not place.via) then place = nil end
local function history(op, value)
  local result, err = app:exec({ "python3", args.history, op }, { stdin = value or "", timeout = 4 })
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
  local argv = { "sh", "-c", 'port=$1; shift; sleep 30; '
    .. 'while terminal-browser ls --json 2>/dev/null | grep -q "localhost:$port"; do sleep 10; done; exec "$@"',
    "rex-tunnel", tostring(local_port) }
  for _, word in ipairs(cancel) do argv[#argv + 1] = word end
  rex.exec.start(argv, { detach = true })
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
local function with_fallback(items)
  local merged = { fallback(typed) }
  for _, item in ipairs(items) do
    if not item.fallback then merged[#merged + 1] = item end
  end
  return merged
end

local list = ui.grouped_list{
  icons = icons, open_on_click = true, center_empty = true,
  groups = {
    { id = "open", title = "Open", optional = true },
    { id = "pinned", title = "Pinned", empty = { title = "No pinned addresses", key = "F2", hint = "Pin selected" } },
    { id = "recent", title = "Recent", empty = { title = "No recent addresses", hint = "Type a URL or port" } },
  },
  -- The field doubles as an address bar, so a filter with no hits can still open.
  empty = function(_, query)
    if query == "" then return { title = "No addresses yet", hint = "Type a port, URL or host" } end
    local shown = ui.fit_head(query, 24)
    return { title = "No saved address matches “" .. shown .. "”", short = "No matches", hint = "Type a port, URL or host" }
  end,
  group_of = function(item) return item.fallback and "open" or item.pinned and "pinned" or "recent" end,
  id_of = function(item) return item.fallback and "open:" .. item.url or item.url end,
  -- The Open row always matches the text it was made from.
  search_text = function(item) return item.fallback and typed or item.url end,
  format = function(item)
    if item.fallback then
      return { label = item.label, icon = icons and "↗" or nil, icon_style = "success", detail = "↵", detail_style = "key" }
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
  list:set_items(with_fallback(list.items))
  filter_changed(self, value)
end
local history_hint = { "/", "Search history", "info", short = "Search" }
app = ui.app {
  icons = icons,
  bracketed_paste = true,
  selection_value = function(self)
    if self.focus == field and field.value ~= "" then return field.value end
    local item = list:current()
    return item and item.url or field.value
  end,
  body = ui.column{ field, ui.rule{ badge = function(w) return place and ui.host.badge(place, w, icons) end }, list },
  focus = field, message = function() return message end,
  counter = function() return list:counter() end,
  keys = {
    F2 = "pin", F5 = "open",
    ["\16"] = "pin", ["[112;5u"] = "pin",
    ["\4"] = "remove", ["[100;5u"] = "remove",
    ["\24"] = "forget", ["[120;5u"] = "forget",
  },
  hints = function()
    local item = list:current()
    local hints = (field.value == "" or app.focus == list) and { history_hint } or {}
    if item or field.value ~= "" then hints[#hints + 1] = { "↵", "Open", "success" } end
    if item and not item.fallback then
      hints[#hints + 1] = ui.move_hint
      hints[#hints + 1] = { "F2", "&Pinned", "warning", checked = not not item.pinned, action = "pin" }
      hints[#hints + 1] = { "⌃D", "Remove", "danger" }
    end
    hints[#hints + 1] = ui.refresh_hint
    hints[#hints + 1] = field.value ~= "" and { "Esc", "Clear", "special" } or ui.close_hint
    return hints
  end,
  shortcuts = ui.edit_shortcuts {
    title = "Terminal Browser",
    { section = "Addresses" },
    { "Enter", "Open a URL, domain or port (3000 opens localhost)", alias = "F5" },
    { "SSH", "From a pane running ssh, localhost addresses open on that machine through an SSH forward" },
    { "↓ / Tab", "Choose a filtered address, then Enter to open" },
    { "↑ ↓", "Move through history, or click an address to open" },
    { "Ctrl+U", "Clear the address field" },
    { section = "History" },
    { "F2", "Pin or unpin the highlighted address", alias = "Ctrl+P" },
    { "Ctrl+D", "Remove the highlighted address", style = "danger" },
    { "Ctrl+X", "With no selection, clear recent addresses and keep pins", style = "danger" },
    { "F3", "Refresh history from other Rex tabs" },
    { section = "Pane" },
    { "Ctrl+Space → B", "Show or hide this tab's browser" },
    { "Ctrl+Space → U", "Open the address picker" },
    { "Esc", "Clear the field, then dismiss the picker" },
  },
}

-- The address field doubles as a filter. Keep editing shortcuts available
-- after moving into history, while copy and Enter still target the chosen URL.
local binding = app.binding
function app:binding(raw)
  local action = binding(self, raw)
  if action or self.help_top or self.focus ~= list or field.value == "" then return action end
  return ui.edit_key(field, raw)
end

local function update(op, value)
  local items = history(op, value)
  if items then list:set_items(with_fallback(items)) end
end

function app:on_refresh() update("list") end

local function launch(url)
  if args.target then
    -- Never let the CLI pick a different browser when several share a Rex tab.
    local result, err = rex.exec({ "terminal-browser", "ls", "--json" }, { timeout = 4 })
    if not result or not result.ok then return nil, err or "Cannot list browsers" end
    local state = rex.json.decode(result.stdout)
    for _, browser in ipairs(state.browsers or {}) do
      if browser.pane and browser.pane.pane == args.target then
        result, err = rex.exec({ "terminal-browser", "new-tab", "--browser", browser.key, url }, { timeout = 6 })
        if not result or not result.ok then return nil, err or "Cannot open a browser tab" end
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
      flavor = "com.superlogical.terminal.shell", label = args.label,
      options = { command = { "terminal-browser", "open", url } },
    } },
  }
end

local function open(text)
  local url = history("normalize", text)
  if not url then return end
  local target, problem = through_tunnel(url)
  if not target then message = problem return end
  local ok, err = launch(target)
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
      ui.read_search_json(page, { "python3", args.history, "search" }, { stdin = query, timeout = 4 }, done)
    end,
  }
end

function list:on_open(item) open(item.fallback and item.text or item.url) end
function field:on_submit(text)
  if text ~= "" then open(text) elseif list:current() then open(list:current().url) end
end

function app:on_key(action, value)
  if not action or action == "idle" then return false end
  message = nil
  local item = list:current()
  if action == "forget" then
    self:confirm("Clear recent addresses? Pinned addresses will stay.", function() update("clear") end)
  elseif item and not item.fallback and (action == "pin" or action == "remove") then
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

if args.url and args.url ~= "" then open(args.url) end
if not app.closed then
  app:refresh("initial")
  app:run{ id = "browser-picker", app = "rex-browser" }
end
