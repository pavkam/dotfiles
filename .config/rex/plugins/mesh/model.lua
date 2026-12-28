-- What the Mesh pane says about one reply of `mesh overview`. No reads and no widgets here.
local ui = ...
local M = {}

local hex = ("%x"):rep(4)
local uuid = "%-" .. hex .. hex .. "%-" .. hex .. "%-" .. hex .. "%-" .. hex .. "%-" .. hex .. hex .. hex .. "$"

M.outdated = "Mesh still runs older code"
M.stopped = "Mesh is not running"

ui.register_icon("role_lead", 0xF005, "★", "*")
ui.register_icon("role_review", 0xF002, "⌕", "?")
ui.register_icon("role_test", 0xF0C3, "✓", "+")
ui.register_icon("role_design", 0xF1FC, "✎", "~")
ui.register_icon("role_build", 0xF0AD, "⚒", "T")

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

function M.excerpt(post) return (post.message:gsub("%s+", " ")) end

function M.paragraphs(text)
  local lines = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
  return lines
end

-- The computers whose messages are missing, because their mesh keeps them to itself.
function M.earlier(data)
  local hosts = {}
  for _, node in ipairs(data.nodes) do if node.earlier then hosts[#hosts + 1] = node.host end end
  if #hosts > 0 then return "Update mesh to see the messages of " .. table.concat(hosts, ", "), #hosts end
end

-- The tree of the Nodes tab.
function M.nodes(data)
  local roots = {}
  for i, node in ipairs(data.nodes) do
    local children = {}
    for n, agent in ipairs(node.agents) do
      children[n] = { id = agent.address, kind = "agent", agent = agent, label = M.short(agent.address, node.host) }
    end
    roots[i] = { id = node.host, kind = "node", node = node, label = node.host,
      children = #children > 0 and children or nil }
  end
  return roots
end

local function find(list, key, value)
  for _, item in ipairs(list) do if item[key] == value then return item end end
end

-- The tree of the Channels tab. An agent is in several channels, so its row needs an ID of its own.
-- Everyone is in general, so it comes last.
function M.channels(data)
  local agents, roots, last = {}, {}, nil
  for _, node in ipairs(data.nodes) do
    for _, agent in ipairs(node.agents) do agents[agent.address] = agent end
  end
  for _, channel in ipairs(data.channels) do
    local children = {}
    for _, address in ipairs(channel.agents) do
      if agents[address] then
        children[#children + 1] = { id = channel.id .. "/" .. address, target = address, kind = "agent",
          agent = agents[address], label = (split(address)), host = select(2, split(address)) }
      end
    end
    local root = { id = channel.id, kind = "channel", channel = channel, label = "#" .. channel.id,
      children = #children > 0 and children or nil }
    if channel.id == "general" then last = root else roots[#roots + 1] = root end
  end
  roots[#roots + 1] = last
  return roots
end

local function channel_row(item, width)
  local channel = item.channel
  local said = count(#channel.agents, "agent")
  if channel.posts > 0 and width >= 60 then said = said .. " · " .. count(channel.posts, "message") end
  if channel.last then said = said .. " · " .. M.time(channel.last) end
  local detail = { { said, "muted" } }
  local room = width - ui.width(item.label) - ui.width(said) - 14
  if room >= 20 and channel.description ~= "" then
    table.insert(detail, 1, { ui.fit_head(ui.display(channel.description), room) .. " · ", "muted" })
  end
  return { label = item.label, icon = icon("comment"), icon_style = "accent", detail = detail }
end

-- One row of either tree.
function M.row(item, data, width)
  if item.kind == "channel" then return channel_row(item, width) end
  if item.kind == "node" then
    local link, style = M.link(item.node, data.host)
    local detail = { { link, #item.node.path == 0 and "danger" or "muted" } }
    if #item.node.path > 0 then
      if M.problem(item.node, data) ~= "" then
        style = "warning"
        detail[2] = { " · Problem", "warning" }
      end
      if style ~= "warning" or width >= 60 then
        detail[#detail + 1] = { " · " .. count(#item.node.agents, "agent"), "muted" }
      end
    end
    return { label = item.label, icon = icon(style == "warning" and "warning" or "host"), icon_style = style, detail = detail }
  end
  local agent = item.agent
  local about = agent.role
  if width >= 72 and agent.description ~= "" then about = about .. " · " .. agent.description end
  local detail = { { ui.fit_head(ui.display(about), math.max(8, math.floor(width * 0.5))), "muted" } }
  if (agent.unread or 0) > 0 then table.insert(detail, 1, { agent.unread .. " unread  ", "warning" }) end
  local host = item.host and { { "  " .. icon("host") .. " ", "accent" }, { item.host, "muted" } }
  return { label = item.label, after = host, icon = role_icon(agent.role), icon_style = "accent", detail = detail }
end

-- Two rows for one post: who wrote to whom and when, then how it begins.
function M.post_rows(post, here, width)
  local icon, style = M.state(post)
  icon = ui.padded_icon(icon)
  local time = M.time(post.sent)
  local from, to = M.short(post.from, here), M.recipient(post, here)
  local room = width - ui.width(icon) - ui.width(time) - 4
  if ui.width(from) + ui.width(to) > room then
    local half = math.max(1, math.floor(room / 2))
    from = ui.fit_head(from, math.max(half, room - ui.width(to)))
    to = ui.fit_head(to, math.max(1, room - ui.width(from)))
  end
  local gap = math.max(1, room + 1 - ui.width(from) - ui.width(to))
  local indent = (" "):rep(ui.width(icon))
  return {
    { { icon, style }, { from, "title" }, { " → ", "muted" }, { to, post.channel and "accent" or "title" },
      (" "):rep(gap), { time, "muted" } },
    { indent, { ui.fit_head(ui.display(M.excerpt(post)), math.max(1, width - ui.width(indent))), "text" } },
  }
end

-- The title of the pane names the item, so a document starts with its fields.
local icons = { Link = "link", Problem = "warning", Route = "branch", ["Last day"] = "history", Role = "author", Workspace = "project",
  Computer = "host", Channels = "comment", Purpose = "info", Mail = "notification", ["Reads mail"] = "visible", Block = "shell",
  Address = "link", Sender = "agent", Recipient = "author", Sent = "time", Acknowledged = "success", Latency = "history", State = "info" }

local function with_icons(fields)
  for _, field in ipairs(fields) do field.icon = icon(icons[field.label]) end
  return fields
end

local function agents_section(agents, here)
  local fields, widest = {}, 0
  for _, agent in ipairs(agents) do widest = math.max(widest, ui.width((select(2, split(agent.address))))) end
  for i, agent in ipairs(agents) do
    local name, host = split(agent.address)
    local about = agent.role .. (agent.description ~= "" and " · " .. agent.description or "")
    fields[i] = { icon = role_icon(agent.role), label = name, label_style = "text",
      -- The details of a computer say its name once, above the list.
      value = here and about or { { icon("host") .. " ", "accent" }, { host .. (" "):rep(widest - ui.width(host) + 2), "muted" }, about } }
  end
  return { title = "Agents", fields = fields, paragraphs = #fields == 0 and { { { "No agents", "muted" } } } or nil }
end

-- Without a match, a computer that keeps its messages to itself is the likely reason.
local function posts_section(data, wanted, node)
  local rows = {}
  for _, post in ipairs(data.posts) do
    if #rows < 60 and wanted(post) then
      local icon, style = M.state(post)
      if #rows > 0 then rows[#rows + 1] = "" end
      rows[#rows + 1] = { { ui.padded_icon(icon), style }, { M.short(post.from, data.host), "title" }, { " → ", "muted" },
        { M.recipient(post, data.host), "title" }, { "  " .. M.time(post.sent), "muted" } }
      rows[#rows + 1] = M.excerpt(post)
    end
  end
  local none = node and node.earlier and "Update mesh on " .. node.host .. " to see them" or "None in the last day"
  return { title = "Latest messages", paragraphs = #rows == 0 and { { { none, "muted" } } } or rows }
end

local function involves(address)
  return function(post)
    if post.from == address then return true end
    return find(post.to, "address", address) ~= nil
  end
end

local builders = {}

function builders.node(data, id)
  local node = find(data.nodes, "host", id)
  if not node then return end
  local link, style = M.link(node, data.host)
  local fields = { { label = "Link", value = { { link, style } } } }
  local problem = M.problem(node, data)
  if problem ~= "" then fields[#fields + 1] = { label = "Problem", value = { { problem, "warning" } } } end
  if #node.path > 2 then fields[#fields + 1] = { label = "Route", value = table.concat(node.path, " → ") } end
  fields[#fields + 1] = { label = "Last day", value = node.earlier and "Update mesh there to see its messages"
    or count(node.messages, "message") }
  return { fields = with_icons(fields), sections = { agents_section(node.agents, node.host),
    posts_section(data, function(post)
      if post.from:match("@([^@]*)$") == id then return true end
      for _, to in ipairs(post.to) do if to.address:match("@([^@]*)$") == id then return true end end
      return false
    end, node) } }
end

function builders.agent(data, id)
  for _, node in ipairs(data.nodes) do
    local agent = find(node.agents, "address", id)
    if agent then
      local channels = { "general" }
      for _, channel in ipairs(agent.channels) do channels[#channels + 1] = channel end
      local fields = {
        { label = "Role", value = agent.role },
        { label = "Workspace", value = agent.workspace ~= "" and agent.workspace or "—" },
        { label = "Computer", value = node.host },
        { label = "Channels", value = table.concat(channels, ", ") },
      }
      if agent.unread then
        fields[#fields + 1] = { label = "Mail", value = { agent.unread > 0 and { agent.unread .. " unread", "warning" }
          or { "All acknowledged", "success" } } }
        fields[#fields + 1] = { label = "Reads mail", value = agent.watching and "As it comes"
          or "When Mesh types a line in its pane" }
      else
        fields[#fields + 1] = { label = "Mail", value = { { "Known only on " .. node.host, "muted" } } }
      end
      fields[#fields + 1] = { label = "Block", value = (agent.from:gsub("^rex:", "")) }
      fields[#fields + 1] = { label = "Address", value = agent.address }
      with_icons(fields)[1].icon = role_icon(agent.role)
      return { fields = fields,
        sections = { posts_section(data, involves(id), node) } }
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
    sections = { agents_section(members), posts_section(data, function(post) return post.channel == id end) } }
end

function builders.post(data, id, text)
  local post = find(data.posts, "id", id)
  if not post then return end
  local _, style, label = M.state(post)
  local only = #post.to == 1 and post.to[1]
  local fields = {
    { label = "Sender", value = M.short(post.from, data.host) },
    { label = "Recipient", value = post.channel and ("#%s · %s"):format(post.channel, only and M.short(only.address, data.host) or count(#post.to, "agent"))
      or M.recipient(post, data.host) },
    { label = "Sent", value = ui.local_time(post.sent) },
  }
  if only and only.acked then
    fields[#fields + 1] = { label = "Acknowledged", value = ui.local_time(math.floor(only.acked)) }
    fields[#fields + 1] = { label = "Latency", value = { { M.span(only.acked - post.sent), "success" } } }
  else
    local state = { { label, style } }
    if only and only.error then state[2] = { " · " .. only.error, "muted" } end
    fields[#fields + 1] = { label = "State", value = state }
  end
  local sections = { { title = "Message", paragraphs = M.paragraphs(text or post.message) } }
  if not only then
    local rows = {}
    for i, to in ipairs(post.to) do
      local step = M.step(to.status)
      local value = { { step[3] .. (to.acked and " after " .. M.span(to.acked - post.sent) or ""), step[2] } }
      if to.error then value[2] = { to.error, "muted" } end
      rows[i] = { icon = icon(step[1]), icon_style = step[2], label = M.short(to.address, data.host), label_style = "text",
        cells = value }
    end
    sections[2] = { title = "Recipients", fields = rows }
  end
  return { fields = with_icons(fields), sections = sections }
end

-- What Details shows about one item, or nil when it is gone.
function M.document(data, kind, id, text) return builders[kind](data, id, text) end

-- A reply of the mesh command, or what to tell the user. The third result says that a restart helps.
function M.reply(result, err, decode)
  local ok, data = pcall(decode, result and result.stdout or "")
  if not ok or type(data) ~= "table" then
    local reason = err or result and (result.stderr or ""):match("[^\r\n]+")
    return nil, reason and reason ~= "" and reason or "Mesh did not answer"
  end
  if data.error and not data.nodes then
    if data.error:find("invalid choice", 1, true) then
      return nil, "This computer has an older mesh. Update its dotfiles, then restart mesh."
    elseif data.error:find("runs other code", 1, true) then
      return nil, M.outdated, true
    end
    return nil, data.error
  end
  -- The first release with this pane had posts without a text.
  for _, post in ipairs(data.posts or {}) do post.message = post.message or "" end
  return data
end

return M
