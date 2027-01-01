local M = {}

local function answer(value, why, detail)
  if value then return value end
  if why ~= "cancelled" and why ~= "timeout" then
    error(detail or "Cannot open the tmux picker (" .. tostring(why) .. ")", 0)
  end
end

local function choices(bridge, cache, refresh)
  local G = bridge.glyphs
  local hosts, problem = bridge.inventory()
  if #hosts == 0 then error(problem or "Add an SSH host to Rex or tmux-hosts.json first", 0) end
  local items, targets, missing = {}, {}, {}
  local listings = cache.list(hosts, refresh)
  for _, host in ipairs(hosts) do
    local listing = listings[host.id]
    if not listing then missing[#missing + 1] = host.label end
    local seen, count = {}, 0
    for _, pane in ipairs(bridge.parse(listing or "")) do
      local item = seen[pane.session_id]
      if not item then
        local key = tostring(#items + 1)
        local state = pane.clients == 0 and "Detached" or pane.clients .. " attached"
        item = { id = key, icon = "terminal", title = bridge.title(host.label, pane.session),
          subtitle = host.id + G.sep + state + G.sep + "Attach in new tab", detail = pane.command }
        seen[pane.session_id], count = item, count + 1
        items[#items + 1] = item
        targets[key] = { host = host, name = pane.session, id = pane.session_id }
      end
      if pane.active then item.detail = pane.command end
    end
    host.status = listing and (count .. (count == 1 and " session" or " sessions")) or (refresh and "Unavailable" or "Checking…")
  end
  local status = problem
  if #missing > 0 then status = (refresh and "Unavailable" or "Checking") + G.sep + table.concat(missing, ", ") end
  items[#items + 1] = { id = "new", title = "New session…", icon = "plus",
    subtitle = #items == 0 and "Start a session on an SSH host" or nil }
  items[#items + 1] = { id = "refresh", title = "Refresh sessions", subtitle = status, icon = "clock" }
  return items, targets, hosts
end

local function create(bridge, cache, hosts)
  local items = {}
  for i, host in ipairs(hosts) do
    items[i] = { id = tostring(i), title = host.label, subtitle = host.id, detail = host.status, icon = "server" }
  end
  local key = answer(rex.ui.pick{ title = "New tmux session", placeholder = "Choose a host", items = items })
  if not key then return end
  local host = assert(hosts[tonumber(key)], "Unknown SSH host")
  local prompt = { title = "New session on " .. host.label, placeholder = "Session name", confirm = "Create" }
  while true do
    local name = answer(rex.ui.input(prompt))
    if not name then return end
    if bridge.valid_name(name) then
      local output = bridge.run(bridge.create(host.id, name))
      cache.start(host.id, true)
      local pane = bridge.parse(output)[1]
      if not pane then error("Could not read the new session ID. Refresh sessions to check.", 0) end
      return { host = host, name = pane.session, id = pane.session_id }
    end
    prompt.title = "Use letters, digits, _ or - (no leading hyphen)"
    prompt.value = name
  end
end

local function pick(bridge, cache)
  local refresh = false
  while true do
    local items, targets, hosts = choices(bridge, cache, refresh)
    local key = answer(rex.ui.pick{
      title = "Tmux Session", placeholder = "Filter by host or session", items = items,
    })
    if not key then return end
    if key == "new" then return create(bridge, cache, hosts) end
    if key ~= "refresh" then return assert(targets[key], "Unknown tmux session") end
    refresh = true
  end
end

function M.setup(opts)
  local bridge = assert(loadfile(opts.root .. "/bridge.lua"))(opts.ui)
  local cache = assert(loadfile(opts.root .. "/cache.lua"))(bridge, opts.cache_dir)
  rex.action{
    name = "tmux_session", title = "Tmux Session…", category = "tmux",
    description = "Open or create a remote tmux session in a new tab",
    keywords = "ssh connect attach switch terminal new create",
    run = function(ctx)
      if not ctx.session_id then error("Open a Rex session first", 0) end
      local target = pick(bridge, cache)
      if not target then return end
      local host = target.host
      local result = assert(bridge.open_tab(host.id, host.label, target.name, target.id))
      if ctx.client_id then
        rex.client.queue("session.select", { session_id = ctx.session_id, window_id = result.window_id })
      end
      return result
    end,
  }

  rex.action{ name = "tmux_list", title = "List tmux panes over SSH", args = { host = "string" },
    run = function(_, args) return { panes = bridge.parse(bridge.run(bridge.list(args.host))) } end }
  rex.action{ name = "tmux_capture", title = "Read a tmux pane over SSH",
    args = { host = "string", pane = "string" },
    run = function(_, args) return { text = bridge.run(bridge.capture(args.host, args.pane)) } end }
  rex.action{ name = "tmux_send", title = "Type into a tmux pane over SSH",
    args = { host = "string", pane = "string", text = "string", enter = "boolean?" },
    run = function(_, args)
      bridge.run(bridge.send(args.host, args.pane, args.text, args.enter))
      return { sent = true }
    end }
end

return M
