local ui = ...

-- Agent: "<harness icon> name", the one way a view shows an agent.
--
--   ui.agent{ name = "planner", program = "codex" }              -- stored snapshot
--   ui.agent{ name = "planner", block = "block:01…@hub", here = "studio" }
--
-- It returns a span. The name shows at once. A stored program is final and runs
-- nothing. Without one, the pane that holds the agent is asked after the frame
-- (ui.query) and the icon joins the name when it answers. An agent whose harness
-- is unknown, or could not be asked for, keeps its bare name, and is asked again
-- within seconds, then ever less often. A name or a pane label never tells the
-- harness.
--
-- Identity fields:
--   name     the name, or a function that returns it
--   program  the harness stored with the record
--   block    the agent's Rex block, "block:…" or "block:…@computer"
--   host     the computer of a block without "@". nil is this one, false is unknown
--   here     what the data calls this computer
--   icons    false takes the plain Unicode set
-- An identity can also be a function that returns this table.

local function rex_command(label, ...)
  local argv = { "rex", "--autostart=false", "--timeout", "5s" }
  if label then argv[#argv + 1], argv[#argv + 2] = "-S", label end
  for _, word in ipairs({ ... }) do argv[#argv + 1] = word end
  return argv
end

-- Seconds until an answer, the lack of one, or an answer from this session is checked again.
local settled, unsettled, nearby = 300, 3, 10
local closed = { gone = true }    -- a pane that is gone stays gone, so it counts as an answer

-- The decoded reply, false when the pane is gone, or nil and the problem.
local function run(host, exec, argv)
  local result, err = exec(argv, { timeout = 8, stdin = "" })
  if not result or not result.ok then
    local problem = result and result.stderr or err or ""
    local gone = problem:find("no open block has ID", 1, true) or problem:lower():find("no such block", 1, true)
    if gone then return false end
    return nil, problem:match("%S[^\r\n]*") or "No answer"
  end
  local ok, reply = pcall(host.json.decode, result.stdout)
  if not ok or type(reply) ~= "table" then return nil, "Invalid reply" end
  return reply
end

local function ask(host, exec, label, ...) return run(host, exec, rex_command(label, ...)) end

-- A pane keeps an agent's last report after that agent exits, so a report
-- counts only while its owner is the program in front or one above it.
-- Returns the harness and its process ID, or false.
function ui.running_agent(status, process)
  local owners = {}
  for _, record in ipairs(type(status.records) == "table" and status.records or {}) do
    -- Text keys: Rex would allocate a slot for every number below a process ID.
    local pid = type(record.owner) == "table" and record.owner.pid
    if pid then owners[tostring(pid)] = record end
  end
  local programs = { type(process.foreground) == "table" and process.foreground or nil }
  for _, program in ipairs(type(process.ancestors) == "table" and process.ancestors or {}) do
    programs[#programs + 1] = program
  end
  for _, program in ipairs(programs) do
    local record = owners[tostring(program.pid)]
    if record and record.owner.name and record.owner.name ~= program.name then record = nil end
    record = record or {}
    for _, name in ipairs({ record.effective_app or false, record.app or false, program.name or false }) do
      local kind = ui.program_kind(name)
      if kind and kind ~= "shell" then return kind, program.pid end
    end
  end
  return false
end

local function drawing_host() return ui.drawing and ui.drawing.host or rex end

-- A query that comes back soon while it has no answer. The engine doubles the
-- interval after every failure, up to the settled one.
local function ask_until_known(host, key, stale, fetch)
  local answer = ui.queries(host):get(key)
  local every = answer and not answer.left and (answer.near and nearby or settled) or unsettled
  return ui.query{ key = key, stale = stale, every = every, idle_every = every == nearby and nearby or nil,
    refresh = false, fetch = fetch }.data or nil
end

-- The computers Rex can reach, by the name Mesh and Tasks give them.
local function computers()
  local rex_host = drawing_host()
  return ask_until_known(rex_host, { "rex", "hosts" }, settled, function(exec)
    local reply, err = ask(rex_host, exec, nil, "hosts", "list", "--json")
    if not reply then return nil, err or "Rex does not answer" end
    local labels = {}
    for _, entry in ipairs(type(reply.hosts) == "table" and reply.hosts or {}) do
      local label = type(entry.host) == "table" and entry.host.label
      if type(label) == "string" and label ~= "" and label:sub(1, 1) ~= "-" then
        local name = label:lower():gsub("[^%w_.-]+", "-"):gsub("^[_.-]+", ""):gsub("[_.-]+$", "")
        -- Two computers under one name could swap their agents.
        labels[name] = labels[name] == nil and label or false
      end
    end
    return labels
  end)
end

-- Mesh can know a computer by its network name, which Rex labels otherwise.
-- Only a running Mesh is asked, because listing its machines would start it.
local function linked()
  local rex_host = drawing_host()
  return ask_until_known(rex_host, { "mesh", "machines" }, settled, function(exec)
    local mesh = (os.getenv("HOME") or "") .. "/.local/bin/mesh"
    local status, err = run(rex_host, exec, { mesh, "status" })
    if not status then return nil, err or "No answer" end
    if not status.running then return nil, "Mesh is not running" end
    local reply, problem = run(rex_host, exec, { mesh, "machines" })
    if not reply then return nil, problem or "No answer" end
    local labels = {}
    for _, row in ipairs(reply) do
      local label = type(row) == "table" and type(row.host) == "string" and row.rex_host
      if type(label) == "string" and label ~= "" and label:sub(1, 1) ~= "-" then labels[row.host] = label end
    end
    return labels
  end)
end

-- Where to ask about a block: its bare ID, and the label of another computer.
local function target(identity)
  local block = identity.block
  if type(block) ~= "string" then return end
  local id, host = block:match("^([^@]+)@([^@]+)$")
  id = id or block
  if not id:find("^%w[%w:_-]*$") then return end
  if not host then host = identity.host end
  if host == false then return end
  if host == nil or host == "" or host == identity.here then return id end
  local known = computers()
  local label = known and known[host]
  if known and label == nil then
    known = linked()
    label = known and known[host]
  end
  if label then return id, label end
end

local function lookup(what, identity, fetch)
  local id, label = target(identity)
  if not id then return end
  local rex_host = drawing_host()
  local answer = ask_until_known(rex_host, { "rex", what, label or "", id }, 60, function(exec, context)
    local reply, err = fetch(function(...) return ask(rex_host, exec, label, ...) end, id, context.data,
      not label and rex_host or nil)
    if reply == false then return closed end
    return reply, err
  end)
  if answer ~= closed then return answer end
end

-- One method of a pane. Without -s, Rex looks only in the viewer's own session.
local function method(call, id, name) return call("block", "call", "-s", id, "-b", id, name) end

-- Both reports of a pane in the viewer's own session, which Rex gives without a
-- command, or nothing. It blocks for a few milliseconds, so only a fetch may
-- ask, and the queries start just a few of those in one pass. A pane that Rex
-- does not find here can be in another session: only the command can tell.
local function own_session(host, id)
  local call = type(host.block) == "table" and host.block.call
  if type(call) ~= "function" then return end
  local ok, status = pcall(call, "com.superlogical.terminal", "program_status", { block_id = id })
  if not ok or type(status) ~= "table" or type(status.records) ~= "table" then return end
  local answered, process = pcall(call, "com.superlogical.terminal", "process", { block_id = id })
  if not answered or type(process) ~= "table" or type(process.foreground) ~= "table" then return end
  return status, process
end

local function read(identity) return type(identity) == "function" and identity() or identity end

-- The harness of an agent, or nil while it is unknown.
function ui.agent_harness(identity)
  identity = read(identity)
  local stored = ui.program_kind(identity.program)
  if stored then return stored end
  local answer = lookup("harness", identity, function(call, id, known, here)
    local status, process, problem
    if here then status, process = own_session(here, id) end
    local near = status ~= nil or nil
    if not near then
      status, problem = method(call, id, "program_status")
      if not status then return status, problem end
      process, problem = method(call, id, "process")
      if not process then return process, problem end
    end
    local kind = ui.running_agent(status, process)
    if kind then return { kind = kind, near = near } end
    -- The agent has left its pane: drop what was known, then look again.
    if known and known.kind then return { left = true } end
    return nil, "No harness reported"
  end)
  return answer and answer.kind
end

-- The label and the terminal title of an agent's pane, for records without a usable name.
function ui.agent_pane(identity)
  local pane = lookup("pane", read(identity), function(call, id)
    local reply, err = call("block", "inspect", "-s", id, id, "--json")
    if not reply then return reply, err end
    local label = type(reply.block) == "table" and reply.block.label
    local titled = method(call, id, "title")
    local title = titled and titled.title
    return { label = type(label) == "string" and label or "", title = type(title) == "string" and title or "" }
  end)
  if pane then return pane.label, pane.title end
end

-- opts: style; width, the cells it may take; suffix, such as the computer's badge.
-- The span is live: every label, cell and document that holds it asks it again
-- in each frame, so a view can build it once, or in its renderer.
function ui.agent(identity, opts)
  opts = opts or {}
  local agent = read(identity)
  local name = ui.display(tostring(ui.resolve(agent.name) or ""))
  local kind = name ~= "" and ui.agent_harness(agent)
  local icon = kind and ui.identity_glyph(kind, agent.icons) .. " " or ""
  local suffix = name ~= "" and opts.suffix or ""
  if opts.width then
    -- The name matters most: the suffix goes first, then the icon.
    local room, least = opts.width, math.min(6, ui.width(name))
    if room - ui.width(icon) - ui.width(suffix) < least then suffix = "" end
    if room - ui.width(icon) < math.min(3, least) then icon = "" end
    room = math.max(0, room - ui.width(icon) - ui.width(suffix))
    -- Boards name unnamed agents agent-…, which says nothing in a narrow cell.
    if ui.width(name) > room then name = ui.fit_head((name:gsub("^agent%-(.)", "%1")), room) end
  end
  local span = { icon .. name .. suffix, opts.style or "info", copy_skip = icon ~= "" and #icon or nil,
    live = function() return ui.agent(identity, opts) end }
  -- A span made while drawing is already current for that frame.
  return ui.note_span(span, span)
end
