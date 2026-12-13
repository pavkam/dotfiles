-- Activity for agents: a process snapshot, listening ports and signals on
-- the machine a Rex pane is on, as plain tables for rex do --json.
-- run(argv, opts) executes on that machine (local or via ssh).
local M = {}

local ps_script = [[ps -axww -o pid= -o ppid= -o stat= -o pcpu= -o rss= -o etime= -o args= 2>/dev/null]]

local function parse_ps(text)
  local rows = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local pid, ppid, state, cpu, rss, age, args = line:match("^%s*(%d+)%s+(%d+)%s+(%S+)%s+([%d.]+)%s+(%d+)%s+(%S+)%s+(.*)$")
    if pid then
      rows[#rows + 1] = { pid = tonumber(pid), ppid = tonumber(ppid), state = state, cpu = tonumber(cpu),
        rss_kib = tonumber(rss), elapsed = age, command = args, name = (args:match("^(%S+)") or args):match("[^/]+$") }
    end
  end
  return rows
end
M.parse_ps = parse_ps

-- Listening sockets from ss (Linux) or lsof (macOS and fallbacks).
local ports_script = [[
if command -v ss >/dev/null 2>&1; then echo @@ss; ss -H -lntup 2>/dev/null
elif command -v lsof >/dev/null 2>&1; then echo @@lsof; lsof -nP -w -iTCP -sTCP:LISTEN -iUDP 2>/dev/null; fi
]]

local function split_address(text)
  local host, port = text:match("^%[?(.-)%]?:(%d+)$")
  return host, tonumber(port)
end

function M.parse_ports(text)
  local rows, mode = {}, nil
  for line in (text or ""):gmatch("[^\n]+") do
    if line == "@@ss" or line == "@@lsof" then mode = line:sub(3)
    elseif mode == "ss" then
      local proto, state, address, rest = line:match("^(%S+)%s+(%S+)%s+%S+%s+%S+%s+(%S+)%s+%S+%s*(.*)$")
      if proto and (state == "LISTEN" or proto == "udp") then
        local host, port = split_address(address)
        local name, pid = rest:match('%(%("([^"]+)",pid=(%d+)')
        rows[#rows + 1] = { protocol = proto:upper(), address = host, port = port, process = name, pid = tonumber(pid) }
      end
    elseif mode == "lsof" and not line:match("^COMMAND") then
      local name, pid, kind, address = line:match("^(%S+)%s+(%d+)%s+.-%s(%u%u%u)%s+(%S+)")
      if name and (kind == "TCP" or kind == "UDP") then
        local host, port = split_address(address)
        rows[#rows + 1] = { protocol = kind, address = host, port = port, process = name, pid = tonumber(pid) }
      end
    end
  end
  table.sort(rows, function(a, b) return (a.port or 0) < (b.port or 0) end)
  return rows
end

-- place: { label, remote = bool, root = pid or nil }, run(argv, timeout).
function M.new(place, run)
  local api = {}

  -- scope "pane" (default): the pane's process tree when it is local; on a
  -- remote pane, or scope "all": your busiest processes on that machine.
  function api.processes(args)
    local result, err = run({ "sh", "-c", ps_script }, 8)
    if not result or not result.ok then return nil, err or "Cannot read the process table" end
    local rows = parse_ps(result.stdout)
    local limit = tonumber(args.limit) or 40
    local scope = args.scope == "all" and "all" or "pane"
    if scope == "pane" and place.root then
      -- Key PID maps by string: large integer keys are slow on some Lua hosts.
      local children, by_pid = {}, {}
      for _, row in ipairs(rows) do
        local key, parent = tostring(row.pid), tostring(row.ppid)
        by_pid[key] = row
        children[parent] = children[parent] or {}
        table.insert(children[parent], row)
      end
      local out = {}
      local function walk(row, depth)
        if #out >= limit then return end
        row.depth = depth
        out[#out + 1] = row
        for _, child in ipairs(children[tostring(row.pid)] or {}) do walk(child, depth + 1) end
      end
      local root = by_pid[tostring(place.root)]
      if root then walk(root, 0) end
      return { host = place.label, scope = "pane", root = place.root, count = #out, processes = out }
    end
    table.sort(rows, function(a, b) return (a.cpu or 0) > (b.cpu or 0) end)
    local out = {}
    for i = 1, math.min(limit, #rows) do out[i] = rows[i] end
    return { host = place.label, scope = "all", note = place.remote and scope == "pane"
      and "A remote pane lists the busiest processes on its machine" or nil, count = #out, processes = out }
  end

  function api.ports(args)
    local result, err = run({ "sh", "-c", ports_script }, 8)
    if not result or not result.ok then return nil, err or "Cannot read listening ports" end
    local rows = M.parse_ports(result.stdout)
    if args.port then
      local keep = {}
      for _, row in ipairs(rows) do if row.port == tonumber(args.port) then keep[#keep + 1] = row end end
      rows = keep
    end
    return { host = place.label, count = #rows, listeners = rows,
      note = #rows > 0 and not rows[1].pid and "Owners need privileges to show" or nil }
  end

  -- Signals need confirm = true; only your own processes can be signalled.
  local allowed = { TERM = true, INT = true, HUP = true, KILL = true, STOP = true, CONT = true, QUIT = true }
  function api.signal(args)
    local pid, name = tonumber(args.pid), tostring(args.signal or "TERM"):upper():gsub("^SIG", "")
    if not pid or pid < 2 then return nil, "Pass pid=<process id>" end
    if not allowed[name] then return nil, "Use TERM, INT, HUP, QUIT, KILL, STOP or CONT" end
    if args.confirm ~= true then
      return nil, ("Pass confirm=true to send SIG%s to %d on %s"):format(name, pid, place.label)
    end
    local result, err = run({ "kill", "-" .. name, tostring(pid) }, 5)
    local ok = result and result.ok
    return { host = place.label, pid = pid, signal = name, ok = ok and true or false,
      error = not ok and ((result and result.stderr ~= "" and result.stderr:gsub("%s+$", "")) or err or "kill failed") or nil }
  end

  return api
end

return M
