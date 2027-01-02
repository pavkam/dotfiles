-- What the Mesh pane says about one reply of `mesh overview`. No reads and no widgets here.
local ui = ...
local G = ui.glyphs -- every symbol comes from the toolkit's table, never as a character in a string
local M = {}

local hex = "%x%x%x%x"
local uuid = "%-" .. hex .. hex .. "%-" .. hex .. "%-" .. hex .. "%-" .. hex .. "%-" .. hex .. hex .. hex .. "$"

M.outdated = "Mesh still runs older code"
M.stopped = "Mesh is not running"

-- From this width on an agent and its purpose share a row. Below it the purpose gets a row of its own.
M.wide = 100

-- Every place draws one space after an icon. Nerd Font icons are wider than their cell and need two.
local function icon(kind) return (ui.padded_icon(kind):gsub(" $", "")) end

-- An agent words its role freely, so go by how the words begin. The first kind that fits wins.
local kinds = { { "lead" }, { "review", "critic" }, { "test", "qa" }, { "design", "ux" }, { "build", "dev", "engineer" } }
local function role_icon(role)
  for _, kind in ipairs(kinds) do
    for word in role:lower():gmatch("%a+") do
      for _, start in ipairs(kind) do
        if word:sub(1, #start) == start then return icon("role_" .. kind[1]) end
      end
    end
  end
  return icon("agent")
end

local function split(address)
  local agent, host = address:match("^(.*)@([^@]*)$")
  return (agent or address):gsub(uuid, ""), host or ""
end

local function count(n, one, many)
  return ("%d %s"):format(n, n == 1 and one or many or one .. "s")
end
M.count = count

-- An address without the pane's UUID, and without the computer when that is this one.
function M.short(address, here)
  local agent, host = address:match("^(.*)@([^@]*)$")
  if not agent then return address end
  agent = agent:gsub(uuid, "")
  return host == here and agent or agent .. "@" .. host
end

-- The agent registered under an address, or nil when it left.
local listed, roster
local function member(data, address)
  if data ~= listed then
    listed, roster = data, {}
    for _, node in ipairs(data.nodes) do
      for _, agent in ipairs(node.agents) do roster[agent.address] = agent end
    end
  end
  return roster[address]
end

-- An agent as every row and document shows it. Its harness comes from the Rex
-- pane it registered, so one that left, or runs outside Rex, has only a name.
local function agent_span(agent, address, name, here, opts)
  local _, host = split(address)
  return ui.agent({ name = name, block = agent and (agent.from or ""):match("^rex:(block:.+)$"),
    host = host ~= "" and host, here = here }, opts)
end
function M.agent(data, address, opts)
  return agent_span(member(data, address), address, M.short(address, data.host), data.host, opts)
end

-- The first moment at which a time drawn since `due` was cleared reads differently.
M.due = nil

function M.time(at)
  if not at then return "—" end
  local label, due = ui.timestamp(at, { width = 10 })
  if due and (not M.due or due < M.due) then M.due = due end
  return label
end

-- How long something took. Two computers can disagree on the time by a little.
function M.span(seconds)
  seconds = math.max(0, math.floor(seconds + 0.5))
  if seconds < 1 then return "under 1 s" end
  if seconds < 60 then return ("%d s"):format(seconds) end
  if seconds < 3600 then return ("%d min %d s"):format(math.floor(seconds / 60), seconds % 60) end
  return ("%d h %d min"):format(math.floor(seconds / 3600), math.floor(seconds % 3600 / 60))
end

-- What is wrong with a computer. What is wrong with mesh in general belongs to this one.
function M.problem(node, data)
  if node.error ~= "" then return node.error end
  return node.host == data.host and data.error or ""
end

-- How a computer is reached.
function M.link(node, here)
  if node.host == here then return "This computer", "success" end
  if #node.path == 0 then return "Not linked", "danger" end
  if #node.path == 2 then return "Linked", "success" end
  return "Through " .. table.concat(node.path, ", ", 2, #node.path - 1), "success"
end

local steps = {
  pending = { "time", "warning", "Waiting" }, received = { "notification", "accent", "Delivered" },
  read = { "visible", "accent", "Read" }, acknowledged = { "success", "success", "Acknowledged" },
  failed = { "error", "danger", "Failed" },
}

function M.step(status) return steps[status] or { "info", "muted", status } end

-- One state for a post to several agents: the worst that happened, or how many acknowledged it.
function M.state(post)
  local seen, total = {}, #post.to
  for _, to in ipairs(post.to) do seen[to.status] = (seen[to.status] or 0) + 1 end
  for _, status in ipairs({ "failed", "pending", "received", "read", "acknowledged" }) do
    local n = seen[status]
    if n then
      local step = M.step(status)
      local label = step[3]
      if n < total then
        if status == "failed" or status == "pending" then label = ("%s for %d of %d"):format(label, n, total)
        else label = ("%d of %d acknowledged"):format(seen.acknowledged or 0, total) end
      end
      return step[1], step[2], label
    end
  end
  return "info", "muted", ""
end

function M.recipient(post, here)
  if post.channel then return "#" .. post.channel end
  return M.short(post.to[1].address, here)
end
function M.recipient_span(post, data, width)
  if not post.channel then return M.agent(data, post.to[1].address, { style = "title", width = width }) end
  local name = "#" .. post.channel
  return { width and ui.fit_head(name, width) or name, "accent" }
end

function M.excerpt(post) return (post.message:gsub("%s+", " ")) end

function M.paragraphs(text)
  local lines = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
  return lines
end

local function one_line(text) return (ui.display((text:gsub("%s+", " "))):gsub("^ ", ""):gsub(" $", "")) end

-- What an agent is there for. Agents that joined before a purpose was required can lack one.
function M.purpose(agent)
  local text = one_line(agent.description or "")
  if text == "" then return "No purpose given", "warning" end
  return text, "text"
end

-- The ID of an agent that runs in OpenClaw. It has no pane.
function M.openclaw(agent) return (agent.from or ""):match("^openclaw:(.+)$") end

-- A computer reports what it can, so any field can be missing.
local function fact(node, key, kind)
  if type(node.machine) ~= "table" then return end
  local value = node.machine[key]
  if type(value) == kind and value ~= "" then return value end
end

local function names(node, key)
  local list = {}
  for _, name in ipairs(fact(node, key, "table") or {}) do list[#list + 1] = one_line(tostring(name)) end
  return list
end

-- The interfaces a computer offers to others, as its sample lists them. Older daemons send none.
function M.interfaces(node)
  local list = {}
  local offered = type(node.machine) == "table" and node.machine.interfaces or node.interfaces
  if type(offered) ~= "table" then return list end
  for _, entry in ipairs(offered) do
    if type(entry) == "table" and type(entry.name) == "string" and entry.name ~= "" then
      list[#list + 1] = { name = one_line(entry.name), description = type(entry.description) == "string" and one_line(entry.description) or "",
        methods = type(entry.methods) == "number" and math.max(0, math.floor(entry.methods)) or nil }
    end
  end
  return list
end

-- What is wrong with this computer's own interface files, one text each. Only the daemon that reads them knows.
function M.interface_errors(data)
  local found = type(data.errors) == "table" and data.errors.interfaces
  local list = {}
  if type(found) ~= "table" then return list end
  for _, text in ipairs(found) do list[#list + 1] = one_line(tostring(text)) end
  return list
end

local systems = { linux = { "Linux", "os_linux" }, macos = { "macOS", "os_apple" }, darwin = { "macOS", "os_apple" },
  windows = { "Windows", "os_windows" }, ios = { "iOS", "os_phone" }, ipados = { "iPadOS", "os_phone" },
  android = { "Android", "os_phone" } }

-- The name of a computer's system and its icon.
function M.system(node)
  local os_name = fact(node, "os", "string")
  if not os_name then return nil, "host" end
  local known = systems[os_name:lower()]
  if known then return known[1], known[2] end
  return one_line(os_name), "host"
end

local gib = 1024 ^ 3
-- What is free, in the order in which it is said, and below which amount it is marked.
local resources = {
  { key = "cpu_free_pct", label = "CPU", short = "CPU", low = 10 },
  { key = "mem_free_bytes", label = "Memory", short = "RAM", low = gib, bytes = true },
  { key = "disk_free_bytes", label = "Disk", short = "disk", low = 10 * gib, bytes = true },
}

local function free(node, resource)
  local value = fact(node, resource.key, "number")
  if not value then return end
  local said = resource.bytes and ui.file_size(math.max(0, value)) or ("%.0f%%"):format(value)
  return said, value < resource.low and "warning" or nil
end

-- Numbers older than this may mislead whoever looks for room.
local stale = 600
local function measured(node)
  local updated = fact(node, "updated", "number")
  if not updated then return end
  local old = os.time() - updated >= stale
  if not old then M.due = math.min(M.due or math.huge, math.ceil(updated + stale)) end
  return updated, old
end

local function join(list, separator)
  local spans = {}
  for i, span in ipairs(list) do
    if i > 1 then spans[#spans + 1] = { separator or (" " .. G.sep:pad()), "muted" } end
    spans[#spans + 1] = span
  end
  return spans
end

local harness = { claude = "Claude", codex = "Codex", opencode = "OpenCode" }
local function harnesses(node)
  local list = names(node, "harnesses")
  for i, name in ipairs(list) do list[i] = harness[name:lower()] or name end
  return table.concat(list, ", ")
end

-- Whether agents can be started on a computer, for which projects, and the owner's note on that.
local function policy(node)
  local said, spawn = {}, fact(node, "spawn", "boolean")
  if spawn then
    local which = harnesses(node)
    said[1] = { "Starts " .. (which ~= "" and which or "agents"), "success" }
  elseif spawn == false then said[1] = { "Starts no agents", "warning" } end
  local only, never = names(node, "allow_projects"), names(node, "deny_projects")
  if spawn ~= false and #only > 0 then said[#said + 1] = { "Only " .. table.concat(only, ", "), "warning" } end
  if spawn ~= false and #never > 0 then said[#said + 1] = { "Not " .. table.concat(never, ", "), "warning" } end
  local note = fact(node, "details", "string")
  if note then said[#said + 1] = { one_line(note), "text" } end
  return said
end

-- The rows of a computer's capacity and policy.
local function machine_rows(node, wide)
  local room, rows = {}, {}
  for _, resource in ipairs(resources) do
    local said, style = free(node, resource)
    if said then room[#room + 1] = { said:gsub(" (%a)iB$", "%1") .. " " .. resource.short, style or "text" } end
  end
  if #room > 0 then room[#room][1] = room[#room][1] .. " free"
  else room[1] = { "Free capacity not reported", "muted" } end
  local rules = policy(node)
  if wide then
    for _, rule in ipairs(rules) do room[#room + 1] = rule end
    rules = {}
  end
  rows[1] = join(room)
  if #rules > 0 then rows[2] = join(rules) end
  local wrong, updated, old = fact(node, "error", "string"), measured(node)
  if wrong then rows[#rows + 1] = { { one_line(wrong), "warning" } } end
  if old then rows[#rows + 1] = { { "Measured " .. M.time(updated), "warning" } } end
  return rows
end

-- The cells that the longest name takes, so that all purposes of a tree start in one column.
local function align(items)
  -- Two cells for the harness icon, which can arrive after the names.
  local widest = 0
  for _, item in ipairs(items) do widest = math.max(widest, ui.measure(M.who(item, nil, nil, true)) + 2) end
  for _, item in ipairs(items) do item.column = widest end
end

-- The tree of the Nodes tab.
function M.nodes(data)
  local roots, all = {}, {}
  for i, node in ipairs(data.nodes) do
    local children = {}
    if type(node.machine) == "table" then
      children[1] = { id = node.host .. "/machine", target = node.host, kind = "machine", node = node, label = node.host }
    end
    for _, entry in ipairs(M.interfaces(node)) do
      children[#children + 1] = { id = node.host .. "/interface/" .. entry.name, target = node.host .. " " .. entry.name,
        kind = "interface", node = node, interface = entry, label = entry.name }
    end
    for _, agent in ipairs(node.agents) do
      children[#children + 1] = { id = agent.address, kind = "agent", agent = agent, here = data.host,
        label = M.short(agent.address, node.host) }
      all[#all + 1] = children[#children]
    end
    roots[i] = { id = node.host, kind = "node", node = node, label = node.host,
      children = #children > 0 and children or nil }
  end
  align(all)
  return roots
end

local function find(list, key, value)
  for _, item in ipairs(list) do if item[key] == value then return item end end
end

-- The tree of the Channels tab. An agent is in several channels, so its row needs an ID of its own.
-- Everyone is in general, so it comes last.
function M.channels(data)
  local agents, roots, all, last = {}, {}, {}, nil
  for _, node in ipairs(data.nodes) do
    for _, agent in ipairs(node.agents) do agents[agent.address] = agent end
  end
  for _, channel in ipairs(data.channels) do
    local children = {}
    for _, address in ipairs(channel.agents) do
      if agents[address] then
        children[#children + 1] = { id = channel.id .. "/" .. address, target = address, kind = "agent",
          agent = agents[address], here = data.host, label = (split(address)), host = select(2, split(address)) }
        all[#all + 1] = children[#children]
      end
    end
    local root = { id = channel.id, kind = "channel", channel = channel, label = "#" .. channel.id,
      children = #children > 0 and children or nil }
    if channel.id == "general" then last = root else roots[#roots + 1] = root end
  end
  roots[#roots + 1] = last
  align(all)
  return roots
end

local function channel_row(item, width)
  local channel = item.channel
  local said = count(#channel.agents, "agent")
  if channel.posts > 0 and width >= 60 then said = said + G.sep + count(channel.posts, "message") end
  if channel.last then said = said + G.sep + M.time(channel.last) end
  local detail = { { said, "muted" } }
  local room = width - ui.width(item.label) - ui.width(said) - 14
  if room >= 20 and channel.description ~= "" then
    table.insert(detail, 1, { ui.fit_head(ui.display(channel.description), room) + G.sep + "", "muted" })
  end
  return { label = item.label, icon = icon("comment"), icon_style = "accent", detail = detail }
end

-- What a computer or a channel says on its row.
function M.row(item, data, width)
  if item.kind == "channel" then return channel_row(item, width) end
  local link, style = M.link(item.node, data.host)
  local detail = { { link, #item.node.path == 0 and "danger" or "muted" } }
  if #item.node.path > 0 then
    if M.problem(item.node, data) ~= "" then
      style = "warning"
      detail[2] = { " " .. (G.sep + "Problem"), "warning" }
    end
    if style ~= "warning" or width >= 60 then
      detail[#detail + 1] = { " " .. (G.sep + count(#item.node.agents, "agent")), "muted" }
    end
  end
  local system, kind = M.system(item.node)
  local offered = #M.interfaces(item.node)
  if offered > 0 then
    local said = " " .. (G.sep + count(offered, "interface"))
    if ui.width(item.label) + ui.width(said) + ui.measure(detail) + 12 <= width then detail[#detail + 1] = { said, "muted" } end
  end
  -- The icon says it too, so the name of the system is the first to go.
  if system and ui.width(item.label) + ui.width(system) + ui.measure(detail) + 12 <= width then
    table.insert(detail, 1, { system + G.sep + "", "muted" })
  end
  return { label = item.label, icon = icon(style == "warning" and "warning" or kind), icon_style = style, detail = detail }
end

-- The spans of a branch row: its icon, its label and what it says at the right edge.
local function branch_line(row, width, selected)
  -- The marker of the selection and the arrow take two cells each.
  local room = width - 4 - ui.width(row.icon) - 1
  local detail = row.detail
  if room - ui.measure(detail) < 7 then detail = {} end
  local label = ui.fit_head(row.label, math.max(1, room - ui.measure(detail) - 1))
  local line = { { row.icon .. " ", row.icon_style },
    { label, selected and "selected" or "title", width = math.max(ui.width(label), room - ui.measure(detail)) } }
  for _, span in ipairs(detail) do line[#line + 1] = span end
  return line
end

-- The spans of a computer or a channel, with what it says at the right edge.
function M.branch(item, data, width, selected)
  return branch_line(M.row(item, data, width), width, selected)
end

-- An agent and where it runs. A long name gives way.
function M.who(item, room, selected, bare)
  local after = {}
  if item.host then after = { { "  " .. icon("host") .. " ", "accent" }, { item.host, "muted" } } end
  if M.openclaw(item.agent) then after[#after + 1] = { "  OpenClaw", "accent" } end
  if bare then
    table.insert(after, 1, item.label)
    return after
  end
  if room then
    local least = math.min(8, ui.width(item.label))
    if item.host and room - ui.measure(after) < least then after = { after[3] } end
    if room - ui.measure(after) < least then after = {} end
    room = math.max(1, room - ui.measure(after))
  end
  table.insert(after, 1, agent_span(item.agent, item.agent.address, item.label, item.here,
    { width = room, style = selected and "selected" or "title" }))
  return after
end

-- An interface below its computer: its name, what it is for and how many methods it has, in one row.
local function interface_row(item, width, selected)
  local entry = item.interface
  local mark = icon("interface") .. " "
  local room = math.max(1, width - ui.width(mark) - 1)
  local detail = entry.methods and { { count(entry.methods, "method"), "muted" } } or {}
  -- A name is worth more than its method count.
  if room - ui.measure(detail) - 1 < math.min(16, ui.width(entry.name)) then detail = {} end
  local spare = room - ui.width(entry.name) - ui.measure(detail) - 4
  if spare >= 12 and entry.description ~= "" then
    table.insert(detail, 1, { ui.fit_head(entry.description, spare) + G.sep + "", "muted" })
  end
  local name = ui.fit_head(entry.name, math.max(1, room - ui.measure(detail) - 1))
  local line = { { mark, "accent" }, { name, selected and "selected" or "title", width = math.max(ui.width(name), room - ui.measure(detail)) } }
  for _, span in ipairs(detail) do line[#line + 1] = span end
  return { line }
end

local function pad(line, cells) line[#line + 1] = { "", width = math.max(0, cells - ui.measure(line)) } end

-- An agent's name, role and purpose: in one row on a wide pane, otherwise with the purpose below the name.
local function agent_rows(item, width, wide, selected)
  local agent = item.agent
  local indent = 2
  local right = {}
  if (agent.unread or 0) > 0 then right[1] = { agent.unread .. " unread", "warning" } end
  local role = one_line(agent.role)
  local taken = right[1] and ui.measure(right) + 2 or 0
  -- On a narrow pane the name goes first.
  local spare = wide and math.floor(width * 0.2) - taken or width - ui.measure(M.who(item)) - 2 - taken
  if role ~= "" and spare >= math.min(8, ui.width(role)) then
    if right[1] then right[2] = "  " end
    right[#right + 1] = { ui.fit_head(role, spare), "muted" }
  end
  local stop = width - ui.measure(right)
  local purpose, style = M.purpose(agent)
  local line = {}
  if wide then
    local column = math.min(item.column or 0, math.floor(width * 0.4))
    for _, span in ipairs(M.who(item, column, selected)) do line[#line + 1] = span end
    pad(line, column + 2)
    line[#line + 1] = { ui.fit_head(purpose, math.max(1, stop - ui.measure(line) - 2)), style }
  else
    for _, span in ipairs(M.who(item, math.max(1, stop - 1), selected)) do line[#line + 1] = span end
  end
  pad(line, stop)
  for _, span in ipairs(right) do line[#line + 1] = span end
  if wide then return { line } end
  return { line, { { "", width = indent }, { ui.fit_head(purpose, math.max(1, width - indent)), style } } }
end

-- The rows of an item without items below it, in `width` cells of a pane that is `pane` cells wide.
function M.leaf(item, data, width, pane, selected)
  local wide = pane >= M.wide
  if item.kind == "agent" then return agent_rows(item, width, wide, selected) end
  if item.kind == "interface" then return interface_row(item, width, selected) end
  if item.kind ~= "machine" then
    -- It lines up with the computers and channels that have an arrow.
    local line = M.branch(item, data, pane, selected)
    table.insert(line, 1, "  ")
    return { line }
  end
  local first = icon("capacity") .. " "
  local rows = machine_rows(item.node, wide)
  for i, row in ipairs(rows) do
    table.insert(row, 1, { i == 1 and first or "", "accent", width = ui.width(first) })
  end
  return rows
end

-- Two rows for one post: who wrote to whom and when, then how it begins.
function M.post_rows(post, data, width)
  local icon, style = M.state(post)
  icon = ui.padded_icon(icon)
  local time = M.time(post.sent)
  local room = width - ui.width(icon) - ui.width(time) - 4
  local function sender(cells) return M.agent(data, post.from, { style = "title", width = cells }) end
  local from, to = sender(), M.recipient_span(post, data)
  if ui.width(from[1]) + ui.width(to[1]) > room then
    local half = math.max(1, math.floor(room / 2))
    from = sender(math.max(half, room - ui.width(to[1])))
    to = M.recipient_span(post, data, math.max(1, room - ui.width(from[1])))
  end
  local gap = math.max(1, room + 1 - ui.width(from[1]) - ui.width(to[1]))
  local indent = ui.width(icon)
  return {
    { { icon, style }, from, { " " .. G.arrow_right:pad(), "muted" }, to, { time, "muted", width = gap + ui.width(time), align = "right" } },
    { { "", width = indent }, { ui.fit_head(ui.display(M.excerpt(post)), math.max(1, width - indent)), "text" } },
  }
end

-- The title of the pane names the item, so a document starts with its fields.
local icons = { Link = "link", Problem = "warning", Route = "branch", ["Last day"] = "history", Role = "author", Workspace = "project",
  Computer = "host", Channels = "comment", Purpose = "info", Mail = "notification", ["Reads mail"] = "visible", Block = "shell",
  Endpoint = "link", System = "host", CPU = "process", Memory = "capacity", Disk = "storage", Load = "run", Measured = "time",
  ["Starts agents"] = "agent", Projects = "project", Note = "info", Installed = "shell",
  Address = "link", Sender = "agent", Recipient = "author", Sent = "time", Acknowledged = "success", Latency = "history", State = "info" }

local function with_icons(fields)
  for _, field in ipairs(fields) do field.icon = icon(icons[field.label]) end
  return fields
end

-- A field whose label is an agent.
local function agent_field(field, span)
  local function read()
    local shown, now = {}, span()
    for key, value in pairs(field) do shown[key] = value end
    shown.label, shown.label_style, shown.label_copy_skip, shown.live = now[1], "text", now.copy_skip, read
    return shown
  end
  return read()
end

local function agents_section(data, agents, here)
  local fields = {}
  for i, agent in ipairs(agents) do
    local name, host = split(agent.address)
    local purpose, style = M.purpose(agent)
    local value = { { purpose, style } }
    if agent.role ~= "" then value[2] = { " " .. (G.sep + one_line(agent.role)), "muted" } end
    -- The details of a computer say its name once, above the list.
    if not here then value[#value + 1] = { " " .. (G.sep + host), "muted" } end
    if M.openclaw(agent) then value[#value + 1] = { " " .. (G.sep + "OpenClaw"), "accent" } end
    fields[i] = agent_field({ icon = " ", value = value }, function()
      return agent_span(agent, agent.address, name, data.host)
    end)
  end
  return { title = "Agents", fields = fields, paragraphs = #fields == 0 and { { { "No agents", "muted" } } } or nil }
end

local function posts_section(data, wanted)
  local rows = {}
  for _, post in ipairs(data.posts) do
    if #rows < 60 and wanted(post) then
      local icon, style = M.state(post)
      if #rows > 0 then rows[#rows + 1] = "" end
      rows[#rows + 1] = { { ui.padded_icon(icon), style }, M.agent(data, post.from, { style = "title" }),
        { " " .. G.arrow_right:pad(), "muted" },
        M.recipient_span(post, data), { "  " .. M.time(post.sent), "muted" } }
      rows[#rows + 1] = M.excerpt(post)
    end
  end
  return { title = "Latest messages", paragraphs = #rows == 0 and { { { "None in the last day", "muted" } } } or rows }
end

local function involves(address)
  return function(post)
    if post.from == address then return true end
    return find(post.to, "address", address) ~= nil
  end
end

local function capacity_section(node)
  local section = { title = "Capacity" }
  local fields, system, cores = {}, { M.system(node) }, fact(node, "cores", "number")
  local function add(label, value) if value then fields[#fields + 1] = { label = label, value = value } end end
  system[2] = nil
  system[#system + 1] = fact(node, "arch", "string")
  if cores then system[#system + 1] = count(cores, "core") end
  add("System", #system > 0 and table.concat(system, " " .. G.sep:pad()) or nil)
  for _, resource in ipairs(resources) do
    local said, style = free(node, resource)
    add(resource.label, said and { { said .. " free", style or "text" } })
  end
  local load, updated, old = fact(node, "load_1m", "number"), measured(node)
  add("Load", load and ("%.2f in the last minute"):format(load))
  add("Measured", updated and { { M.time(updated), old and "warning" or "text" } })
  local wrong = fact(node, "error", "string")
  add("Problem", wrong and { { wrong, "warning" } })
  if #fields == 0 then section.paragraphs = { { { "Not reported", "muted" } } } end
  section.fields = with_icons(fields)
  return section
end

local function policy_section(node)
  local fields, spawn, which = {}, fact(node, "spawn", "boolean"), harnesses(node)
  if spawn ~= nil then
    fields[1] = { label = "Starts agents", value = { spawn and { which ~= "" and which or "Yes", "success" } or { "No", "warning" } } }
  end
  if not spawn and which ~= "" then fields[#fields + 1] = { label = "Installed", value = which } end
  local only, never = names(node, "allow_projects"), names(node, "deny_projects")
  local rules = {}
  if #only > 0 then rules[1] = { "Only " .. table.concat(only, ", "), "warning" } end
  if #never > 0 then rules[#rules + 1] = { (#only > 0 and "Not " or "All but ") .. table.concat(never, ", "), "warning" } end
  if #rules == 0 and spawn then rules[1] = { "All" } end
  if #rules > 0 then fields[#fields + 1] = { label = "Projects", value = join(rules) } end
  local note = fact(node, "details", "string")
  if note then fields[#fields + 1] = { label = "Note", value = note } end
  return { title = "Policy", fields = with_icons(fields) }
end

local function interfaces_section(node, data)
  local fields, paragraphs = {}, {}
  for i, entry in ipairs(M.interfaces(node)) do
    local value = { { entry.description ~= "" and entry.description or "No description", entry.description ~= "" and "text" or "muted" } }
    if entry.methods then value[2] = { " " .. (G.sep + count(entry.methods, "method")), "muted" } end
    fields[i] = { label = entry.name, value = value, icon = icon("interface") }
  end
  if node.host == data.host then
    for _, text in ipairs(M.interface_errors(data)) do
      paragraphs[#paragraphs + 1] = { { icon("warning") .. " ", "warning" }, { text, "warning" } }
    end
  end
  return { title = "Interfaces", fields = fields, paragraphs = #paragraphs > 0 and paragraphs or nil }
end

local builders = {}

function builders.node(data, id)
  local node = find(data.nodes, "host", id)
  if not node then return end
  local link, style = M.link(node, data.host)
  local fields = { { label = "Link", value = { { link, style } } } }
  local problem = M.problem(node, data)
  if problem ~= "" then fields[#fields + 1] = { label = "Problem", value = { { problem, "warning" } } } end
  if #node.path > 2 then fields[#fields + 1] = { label = "Route", value = table.concat(node.path, " " .. G.arrow_right:pad()) } end
  fields[#fields + 1] = { label = "Last day", value = count(node.messages, "message") }
  return { fields = with_icons(fields), sections = { capacity_section(node), policy_section(node), interfaces_section(node, data),
    agents_section(data, node.agents, node.host),
    posts_section(data, function(post)
      if post.from:match("@([^@]*)$") == id then return true end
      for _, to in ipairs(post.to) do if to.address:match("@([^@]*)$") == id then return true end end
      return false
    end) } }
end

function builders.agent(data, id)
  for _, node in ipairs(data.nodes) do
    local agent = find(node.agents, "address", id)
    if agent then
      local channels = { "general" }
      for _, channel in ipairs(agent.channels) do channels[#channels + 1] = channel end
      local openclaw = M.openclaw(agent)
      local fields = {
        { label = "Purpose", value = { { M.purpose(agent) } } },
        { label = "Role", value = agent.role },
        { label = "Workspace", value = agent.workspace ~= "" and agent.workspace or "—" },
        { label = "Computer", value = node.host },
        { label = "Channels", value = table.concat(channels, ", ") },
      }
      if agent.unread then
        fields[#fields + 1] = { label = "Mail", value = { agent.unread > 0 and { agent.unread .. " unread", "warning" }
          or { "All acknowledged", "success" } } }
        fields[#fields + 1] = { label = "Reads mail", value = agent.watching and "As it comes"
          or openclaw and "In its OpenClaw session" or "When Mesh types a line in its pane" }
      else
        fields[#fields + 1] = { label = "Mail", value = { { "Known only on " .. node.host, "muted" } } }
      end
      fields[#fields + 1] = openclaw and { label = "Endpoint", value = { { "OpenClaw", "accent" }, " " .. (G.sep + openclaw) } }
        or { label = "Block", value = (agent.from:gsub("^rex:", "")) }
      fields[#fields + 1] = { label = "Address", value = agent.address }
      with_icons(fields)[2].icon = role_icon(agent.role)
      return { fields = fields,
        sections = { posts_section(data, involves(id)) } }
    end
  end
end

function builders.channel(data, id)
  local channel = find(data.channels, "id", id)
  if not channel then return end
  local members = {}
  for _, node in ipairs(data.nodes) do
    for _, agent in ipairs(node.agents) do
      for _, address in ipairs(channel.agents) do if address == agent.address then members[#members + 1] = agent end end
    end
  end
  return { fields = with_icons{ { label = "Purpose", value = channel.description },
      { label = "Last day", value = count(channel.posts, "message") } },
    sections = { agents_section(data, members), posts_section(data, function(post) return post.channel == id end) } }
end

function builders.post(data, id, text)
  local post = find(data.posts, "id", id)
  if not post then return end
  local _, style, label = M.state(post)
  local only = #post.to == 1 and post.to[1]
  local recipient = { M.recipient_span(post, data) }
  if post.channel then
    recipient[2] = " " .. G.sep:pad()
    recipient[3] = only and M.agent(data, only.address, { style = "text" }) or count(#post.to, "agent")
  end
  local fields = {
    { label = "Sender", value = { M.agent(data, post.from, { style = "text" }) } },
    { label = "Recipient", value = recipient },
    { label = "Sent", value = ui.local_time(post.sent) },
  }
  if only and only.acked then
    fields[#fields + 1] = { label = "Acknowledged", value = ui.local_time(math.floor(only.acked)) }
    fields[#fields + 1] = { label = "Latency", value = { { M.span(only.acked - post.sent), "success" } } }
  else
    local state = { { label, style } }
    if only and only.error then state[2] = { " " .. (G.sep + only.error), "muted" } end
    fields[#fields + 1] = { label = "State", value = state }
  end
  local sections = { { title = "Message", paragraphs = M.paragraphs(text or post.message) } }
  if not only then
    local rows = {}
    for i, to in ipairs(post.to) do
      local step = M.step(to.status)
      local value = { { step[3] .. (to.acked and " after " .. M.span(to.acked - post.sent) or ""), step[2] } }
      if to.error then value[2] = { to.error, "muted" } end
      rows[i] = agent_field({ icon = icon(step[1]), icon_style = step[2], cells = value },
        function() return M.agent(data, to.address) end)
    end
    sections[2] = { title = "Recipients", fields = rows }
  end
  return { fields = with_icons(fields), sections = sections }
end

-- What Details shows about one item, or nil when it is gone.
function M.document(data, kind, id, text) return builders[kind](data, id, text) end

-- The Interfaces tab: the computers that offer interfaces, each interface and below it the methods.

-- The computers of a reply of `mesh interfaces` that offer something, in the order given (this one first).
function M.registry(reply)
  local list = {}
  if type(reply) ~= "table" then return list end
  for _, row in ipairs(reply) do
    if type(row) == "table" and type(row.host) == "string" and row.host ~= "" then
      local entries = M.interfaces({ interfaces = row.interfaces })
      if #entries > 0 then
        list[#list + 1] = { host = row.host, online = row.online ~= false, here = row["local"] == true, interfaces = entries,
          revision = type(row.revision) == "number" and row.revision or nil }
      end
    end
  end
  return list
end

-- What changes when an interface does, so that a read of its methods is kept only while the interface is the same.
function M.signature(host, entry, computer)
  return table.concat({ host, entry.name, entry.description, tostring(entry.methods or ""), tostring(computer and computer.revision or "") }, "\0")
end

-- The methods of a reply of `mesh interface HOST NAME`, or nil and what to tell the user.
function M.interface_methods(reply)
  if type(reply) ~= "table" then return nil, "Mesh did not answer" end
  if type(reply.error) == "string" then return nil, reply.error end
  if type(reply.methods) ~= "table" then return nil, "Mesh gave no methods" end
  local list = {}
  for _, entry in ipairs(reply.methods) do
    if type(entry) == "table" and type(entry.name) == "string" and entry.name ~= "" then
      list[#list + 1] = { name = entry.name, description = type(entry.description) == "string" and one_line(entry.description) or "",
        params = type(entry.params) == "table" and entry.params or {}, timeout = type(entry.timeout) == "number" and entry.timeout or nil }
    end
  end
  return list
end

-- What the tab knows of the interfaces of every computer: one signature for all, so that a change is noticed at once.
function M.offer_signature(data)
  local parts = {}
  for _, node in ipairs(data.nodes) do
    local names = {}
    for _, entry in ipairs(M.interfaces(node)) do names[#names + 1] = entry.name .. "=" .. entry.description .. "=" .. tostring(entry.methods) end
    if #names > 0 then parts[#parts + 1] = node.host .. (#node.path == 0 and " offline " or " online ") .. table.concat(names, ",") end
  end
  return table.concat(parts, "\n")
end

-- From this many interfaces on, they start folded.
M.fold_from = 7

-- The tree of the Interfaces tab. `methods(host, entry, computer)` gives the methods of an interface: a list, or nil and the
-- reason or nil while they are being read.
function M.offers(registry, methods)
  local total = 0
  for _, computer in ipairs(registry) do total = total + #computer.interfaces end
  local roots = {}
  for i, computer in ipairs(registry) do
    local shown = {}
    for _, entry in ipairs(computer.interfaces) do
      local id = "offer/" .. computer.host .. "/" .. entry.name
      local found, why = methods(computer.host, entry, computer)
      local children = {}
      for _, method in ipairs(found or {}) do
        children[#children + 1] = { id = id .. "/" .. method.name, kind = "method", host = computer.host, interface = entry,
          method = method, online = computer.online, target = computer.host .. " " .. entry.name .. "." .. method.name }
      end
      if #children == 0 then
        children[1] = { id = id .. "/note", kind = "note", online = computer.online,
          text = found and "No methods" or why or "Loading…", problem = not found and why ~= nil }
      end
      shown[#shown + 1] = { id = id, kind = "offer", host = computer.host, interface = entry, online = computer.online,
        label = entry.name, children = children, collapsed = total >= M.fold_from or nil, target = computer.host .. " " .. entry.name }
    end
    roots[i] = { id = "offer/" .. computer.host, kind = "offer_host", host = computer.host, online = computer.online,
      here = computer.here, label = computer.host, children = shown, target = computer.host }
  end
  return roots
end

-- What a computer or an interface says on its row.
local function offer_row(item, width)
  if item.kind == "offer_host" then
    local detail = {}
    if not item.online then detail[1] = { "Offline", "warning" }
    elseif item.here then detail[1] = { "This computer", "success" } end
    local said = " " .. (G.sep + count(#item.children, "interface"))
    if ui.width(item.label) + ui.width(said) + ui.measure(detail) + 12 <= width then detail[#detail + 1] = { said, "muted" } end
    return { label = item.label, icon = icon(item.online and "host" or "warning"), icon_style = item.online and "success" or "warning",
      detail = detail }
  end
  local entry = item.interface
  local said = entry.methods and count(entry.methods, "method") or ""
  local detail = said ~= "" and { { said, "muted" } } or {}
  local room = width - 4 - ui.width(icon("interface")) - 1
  local spare = room - ui.width(entry.name) - ui.measure(detail) - 4
  if spare >= 12 and entry.description ~= "" then
    table.insert(detail, 1, { ui.fit_head(entry.description, spare) + G.sep + "", "muted" })
  end
  return { label = entry.name, icon = icon("interface"), icon_style = item.online and "accent" or "muted", detail = detail }
end

-- The spans of a computer or an interface.
function M.offer_branch(item, width, selected)
  return branch_line(offer_row(item, width), width, selected)
end

-- A method: its name and purpose.
function M.method_rows(item, width, selected, flat)
  if item.kind == "note" then
    local style = item.problem and "warning" or "muted"
    return { { { ui.fit_head(ui.display(item.text), math.max(1, width - 2)), style } } }
  end
  local method = item.method
  local room = math.max(1, width - 2)
  -- Without its interface and computer above it, a found method would not say whose it is.
  local label = flat and (item.host .. " " .. item.interface.name .. "." .. method.name) or method.name
  local name = ui.fit_head(label, room)
  local line = { { name, selected and "selected" or item.online and "title" or "muted" } }
  local spare = room - ui.width(name) - 2
  if spare >= 8 and method.description ~= "" then
    line[#line + 1] = { "  " .. ui.fit_head(method.description, spare), "muted" }
  end
  return { line }
end

-- A reply of the mesh command, or what to tell the user. The third result says that a restart helps.
function M.reply(result, err, decode)
  local ok, data = pcall(decode, result and result.stdout or "")
  if not ok or type(data) ~= "table" then
    local reason = err or result and (result.stderr or ""):match("[^\r\n]+")
    return nil, reason and reason ~= "" and reason or "Mesh did not answer"
  end
  if data.error and not data.nodes then
    if data.error:find("runs other code", 1, true) then
      return nil, M.outdated, true
    end
    return nil, data.error
  end
  return data
end

return M
