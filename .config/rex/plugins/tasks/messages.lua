-- Agent-to-agent messages across Rex hosts: address an agent by label or
-- block, deliver without clobbering a draft, hold while it is unreachable,
-- and return a receipt (delivered, queued, held or failed).
local M = {}

local terminal = "com.superlogical.terminal"
local hold_for = 24 * 3600
local retry_every = 15

local function state_path()
  local base = os.getenv("XDG_STATE_HOME") or ((os.getenv("HOME") or ".") .. "/.local/state")
  return base .. "/rex/tasks/outbox.json"
end

local function read_json(path)
  local file = io.open(path, "r")
  if not file then return nil end
  local text = file:read("*a")
  file:close()
  local ok, value = pcall(rex.json.decode, text)
  return ok and value or nil
end

local function write_json(path, value)
  require("dot.sys").at():mkdir((path:gsub("/[^/]*$", "")), { parents = true })
  local tmp = path .. ".tmp"
  local file = assert(io.open(tmp, "w"))
  file:write(assert(rex.json.encode(value)))
  file:close()
  assert(os.rename(tmp, path))
end

-- This host's name in qualified block IDs (block:…@origin), as the Tasks
-- transport writes it: rex/task-boards.json "origin", else the short hostname.
function M.origin()
  local config = (os.getenv("XDG_CONFIG_HOME") or ((os.getenv("HOME") or ".") .. "/.config")) .. "/rex/task-boards.json"
  local settings = read_json(config)
  if settings and type(settings.origin) == "string" and settings.origin ~= "" then return settings.origin end
  local name = require("dot.sys").at():hostname()
  return name and name:match("^([^.%s]+)"):lower() or "localhost"
end

-- "block:ID@host" or "block:ID" to block, host (nil when local).
function M.split(target)
  local block, host = target:match("^(block:[%w%-]+)@([%w][%w_.:%-]*)$")
  if block then return block, host end
  if target:match("^block:[%w%-]+$") then return target end
end

local function blocks()
  local sessions = rex.call("session.list", {}) or {}
  local found = {}
  for _, session in ipairs(sessions.sessions or {}) do
    -- Listing blocks needs this connection attached to the session.
    pcall(rex.call, "session.attach", { session_id = session.session_id })
    local ok, listed = pcall(rex.call, "session.list_blocks", { session_id = session.session_id })
    listed = ok and listed or {}
    for _, block in ipairs(listed.blocks or {}) do
      block.session_id = block.session_id or session.session_id
      found[#found + 1] = block
    end
  end
  return found
end

local function find_block(id)
  for _, block in ipairs(blocks()) do
    if block.block_id == id then return block end
  end
end

local function agent_of(block)
  local status = rex.block.call(terminal, "program_status", { block_id = block.block_id, session_id = block.session_id }) or {}
  for _, record in ipairs(status.records or {}) do
    local name = record.effective_app or record.app
    if name == "claude-code" or name == "codex" then
      local owner = record.owner or {}
      return name, record.state, owner.pid, owner.name
    end
  end
end

-- A label on this server, across sessions. Panes running an agent win over
-- leftovers with the same label; several live matches are an error.
function M.local_label(label)
  local matches, live = {}, {}
  for _, block in ipairs(blocks()) do
    if block.label == label then
      matches[#matches + 1] = block
      if agent_of(block) then live[#live + 1] = block end
    end
  end
  if #live == 1 then return live[1] end
  if #live > 1 then return nil, "Several agent panes are labelled " .. label end
  if #matches == 1 then return matches[1] end
  if #matches > 1 then return nil, "Several panes are labelled " .. label end
end

-- The newest board row naming label (agent, owner or pane name) gives its block.
function M.board_label(rows, label)
  local best, version
  for _, row in ipairs(rows or {}) do
    for _, pair in ipairs({ { row.agent, row.block_id }, { row.owner_agent, row.owner_block },
        { row.pane_name, row.block_id }, { row.owner_pane_name, row.owner_block } }) do
      if pair[1] == label and type(pair[2]) == "string" and pair[2]:match("^block:") then
        if not version or (row.version or 0) > version then best, version = pair[2], row.version or 0 end
      end
    end
  end
  return best
end

-- Claude Code shows the input on the row that starts with ❯. Text there that
-- is not a placeholder is the user's draft.
local placeholders = { "^Press up to edit queued messages", '^Try "', "^Type a message", "^$" }
local function composer(screen, app)
  local rows = {}
  for line in (screen or ""):gmatch("[^\n]+") do rows[#rows + 1] = line end
  for i = #rows, math.max(1, #rows - 12), -1 do
    local text
    if app == "codex" then
      text = rows[i]:match("^%s*›%s*(.-)%s*$")
    else
      text = rows[i]:gsub("│", ""):match("^%s*|?%s*❯[%s\194\160]*(.-)%s*|?%s*$")
    end
    if text then
      if app then
        for j = i + 1, #rows do
          if rows[j]:match("^%s*──") or rows[j]:match("^%s*╰") or rows[j]:match("^%s*$") then break end
          text = text .. " " .. rows[j]
        end
      end
      return text:gsub("\194\160", " "):match("^%s*(.-)%s*$")
    end
  end
end

function M.has_draft(screen, app)
  local text = composer(screen, app)
  if not text then return app ~= nil end -- Unknown prompt or modal.
  if app == "codex" then return text ~= "" and text ~= "Ask Codex to do anything" end
  for _, pattern in ipairs(placeholders) do
    if text:find(pattern) then return false end
  end
  return true
end

local function format_message(message, from, from_block)
  return ("[%s%s] %s"):format(from or "agent", from_block and " " .. from_block or "", message)
end

-- Delivery to a pane on this server.
function M.deliver_local(block_id, message, from, from_block, codex, expected)
  local block = find_block(block_id)
  if not block then return { status = "failed", reason = "No such pane on this host", block = block_id } end
  local app, state, pid = agent_of(block)
  -- An OSC status can outlive the agent. Verify the registration against
  -- the foreground process immediately before every input operation.
  local function same_agent()
    local current, _, owner, name = agent_of(block)
    if app ~= current or pid ~= owner then return false end
    if not expected then return true end
    if app ~= expected.app or pid ~= expected.pid or not name then return false end
    local process = rex.block.call(terminal, "process", { block_id = block_id, session_id = block.session_id })
    local foreground = process and process.foreground
    return foreground and foreground.pid == pid and foreground.name == name
  end
  local changed = { status = "failed", block = block_id, reason = "The registered agent changed" }
  if expected and not same_agent() then return changed end
  local text = from and format_message(message, from, from_block) or message
  if app == "codex" and codex then
    local ok, result = pcall(codex, block_id, text)
    if ok and result == true then return { status = "queued", block = block_id, app = app } end
    if not ok or result ~= "unregistered" then
      return { status = "failed", block = block_id, reason = "Codex queue unavailable" }
    end
  end
  if app ~= "claude-code" and app ~= "codex" then
    return { status = "failed", block = block_id, reason = "The pane is not running an agent" }
  end
  local function screen()
    local view = rex.block.call(terminal, "format", { block_id = block_id, session_id = block.session_id, format = "text" })
    return view and view.content
  end
  if M.has_draft(screen(), app) then
    return { status = "held", block = block_id, reason = "A draft is in progress" }
  end
  if expected and not same_agent() then return changed end
  local ok, result, err = pcall(rex.call, "block.event", { session_id = block.session_id, block_id = block_id,
    event = { type = "paste", payload = { text = text } } })
  if not ok or err then return { status = "failed", block = block_id, reason = tostring(err or result) } end
  -- Keep Enter out of Codex's paste burst. Do not retry an uncertain submission.
  local delay = expected and 1 or 0.5
  if rex.sleep then rex.sleep(delay) else rex.exec({ "sleep", tostring(delay) }) end
  -- The terminal wraps long messages. Check every non-whitespace character.
  local input = composer(screen(), app)
  if not input or input:gsub("%s", "") ~= text:gsub("%s", "") then
    return { status = "failed", block = block_id, reason = "Input changed or paste not visible. Check the draft" }
  end
  if not same_agent() then return changed end
  local sent, problem = rex.block.call(terminal, "write", { block_id = block_id, session_id = block.session_id, data = "\r" })
  if not sent and problem then return { status = "failed", block = block_id, reason = tostring(problem) } end
  return { status = state == "working" and "queued" or "delivered", block = block_id, app = app }
end

-- The Rex address of another host: its label in this server's host list,
-- else an ssh:// address of the same name.
local function address(host)
  local listed = rex.call("hosts.list", {}) or {}
  for _, entry in ipairs(listed.hosts or {}) do
    if entry.label == host then return host end
  end
  return "ssh://" .. host
end

function M.deliver_remote(block_id, host, message, from, from_block)
  local argv = { "rex", "--timeout", "20s", "-S", address(host), "do", "--json", "agent_message",
    "to=" .. block_id, "message=" .. message, "from=" .. (from or "agent") }
  if from_block then argv[#argv + 1] = "from_block=" .. from_block end
  local result, err = rex.exec(argv, { timeout = 30 })
  if not result or not result.ok then
    return { status = "held", block = block_id, host = host,
      reason = ((result and result.stderr or err or ""):match("[^\n]+") or "Host unreachable") }
  end
  local ok, receipt = pcall(rex.json.decode, result.stdout)
  receipt = ok and type(receipt) == "table" and receipt or { status = "delivered" }
  receipt.host = receipt.host or host
  return receipt
end

-- The Tasks master's ssh destination when this host is not the master
-- (REX_TASKS_MASTER, the private task-boards.json, or discovery's cache).
function M.master()
  local env = os.getenv("REX_TASKS_MASTER")
  if env and env ~= "" then return env end
  local home = os.getenv("HOME") or "."
  local state = (os.getenv("XDG_STATE_HOME") or (home .. "/.local/state")) .. "/rex/tasks"
  if read_json(state .. "/master.json") then return nil end -- this host is the master
  local config = read_json((os.getenv("XDG_CONFIG_HOME") or (home .. "/.config")) .. "/rex/task-boards.json")
  if config and type(config.master) == "string" and config.master ~= "" then return config.master end
  local route = read_json(state .. "/route.json")
  if route and not route.none and type(route.master) == "table" and type(route.master.dest) == "string"
      and route.master.dest ~= "self" then
    return route.master.dest
  end
end

local function on_master(master, args, timeout)
  local address = master:match("^ssh://") and master or ("ssh://" .. master)
  local argv = { "rex", "--timeout", "20s", "-S", address, "do", "--json", "agent_message" }
  for _, word in ipairs(args) do argv[#argv + 1] = word end
  local result, err = rex.exec(argv, { timeout = timeout or 30 })
  if not result or not result.ok then return nil, (result and result.stderr or err or ""):match("[^\n]+") end
  local ok, reply = pcall(rex.json.decode, result.stdout)
  return ok and type(reply) == "table" and reply or nil, "Invalid reply from the master"
end

-- Hands a message this host cannot deliver to the master, which retries it
-- and keeps it for the target host to pull.
function M.via_master(item)
  local master = M.master()
  if not master then return nil end
  local args = { "to=" .. item.to, "message=" .. item.message, "from=" .. (item.from or "agent"), "hold_here=true" }
  if item.from_block then args[#args + 1] = "from_block=" .. item.from_block end
  local receipt = on_master(master, args, 40)
  if not receipt or receipt.status == "failed" then return nil end
  if receipt.status == "held" then receipt.held_on = master end
  return receipt
end

-- On the master: removes and returns held messages addressed to host.
function M.pull(host)
  local path = state_path()
  local outbox = read_json(path) or { items = {} }
  local keep, taken = {}, {}
  for _, item in ipairs(outbox.items or {}) do
    local _, target = M.split(item.to or "")
    if target == host then taken[#taken + 1] = item else keep[#keep + 1] = item end
  end
  if #taken > 0 then
    outbox.items = keep
    write_json(path, outbox)
  end
  return taken
end

local last_collect = 0
-- On another host: fetches messages the master holds for this host and
-- delivers them here (at most every 30 s unless forced). Returns receipts.
function M.collect(force, codex)
  local now = os.time()
  if not force and now - last_collect < 30 then return {} end
  last_collect = now
  local master = M.master()
  if not master then return {} end
  local reply = on_master(master, { "pull=" .. M.origin() }, 20)
  local receipts = {}
  for _, item in ipairs(reply and reply.items or {}) do
    local block = M.split(item.to or "")
    if block then
      local receipt = M.deliver_local(block, item.message, item.from, item.from_block, codex)
      receipt.id, receipt.to = item.id, item.to
      if receipt.status == "held" then
        local path = state_path()
        local outbox = read_json(path) or { items = {} }
        item.to, item.held_at = block, item.held_at or now
        outbox.items[#outbox.items + 1] = item
        write_json(path, outbox)
      end
      receipts[#receipts + 1] = receipt
    end
  end
  return receipts
end

local function hold(item, receipt)
  local path = state_path()
  local outbox = read_json(path) or { items = {} }
  item.id = item.id or (os.time() .. "-" .. math.random(100000, 999999))
  item.held_at = item.held_at or os.time()
  item.reason = receipt.reason
  outbox.items[#outbox.items + 1] = item
  write_json(path, outbox)
  receipt.id = item.id
  return receipt
end

-- Sends one message. opts: to, message, from, from_block, rows (board rows
-- for label lookup), codex (queue function), no_hold.
function M.send(opts)
  local to, message = opts.to, opts.message
  if type(to) ~= "string" or to == "" then return { status = "failed", reason = "Choose a recipient (to=)" } end
  if type(message) ~= "string" or message == "" then return { status = "failed", reason = "Write a message" } end
  local block, host = M.split(to)
  if not block then
    local pane, problem = M.local_label(to)
    if pane then block = pane.block_id
    elseif problem then return { status = "failed", reason = problem }
    else
      local qualified = M.board_label(type(opts.rows) == "function" and opts.rows() or opts.rows, to)
      if not qualified then return { status = "failed", reason = "No pane or board contact named " .. to } end
      block, host = M.split(qualified)
    end
  end
  if host and host == M.origin() then host = nil end
  local receipt = host and M.deliver_remote(block, host, message, opts.from, opts.from_block)
    or M.deliver_local(block, message, opts.from, opts.from_block, opts.codex)
  receipt.to = to
  local item = { to = block .. (host and "@" .. host or ""), message = message, from = opts.from,
    from_block = opts.from_block }
  -- A host this machine cannot reach may be reachable from the master, and
  -- its agents poll the master: hand the message over instead of keeping it.
  if receipt.status == "held" and host and not opts.hold_here and not opts.no_master then
    local relayed = M.via_master(item)
    if relayed then
      relayed.to = to
      return relayed
    end
  end
  if receipt.status == "held" and not opts.no_hold then
    item.hold_here = opts.hold_here
    return hold(item, receipt)
  end
  return receipt
end

local last_flush = 0
-- Retries held messages, at most every 15 s unless forced. Returns receipts.
function M.flush(force, codex)
  local now = os.time()
  if not force and now - last_flush < retry_every then return {} end
  last_flush = now
  local path = state_path()
  local outbox = read_json(path)
  if not outbox or not outbox.items or #outbox.items == 0 then return {} end
  local keep, receipts = {}, {}
  for _, item in ipairs(outbox.items) do
    local receipt = M.send({ to = item.to, message = item.message, from = item.from, from_block = item.from_block,
      codex = codex, no_hold = true, hold_here = item.hold_here })
    receipt.id = item.id
    if receipt.status == "held" and now - (item.held_at or now) < hold_for then
      item.reason = receipt.reason
      keep[#keep + 1] = item
    elseif receipt.status ~= "held" then
      receipts[#receipts + 1] = receipt
    end
  end
  outbox.items = keep
  write_json(path, outbox)
  return receipts
end

function M.pending()
  local outbox = read_json(state_path())
  return outbox and outbox.items or {}
end

return M
