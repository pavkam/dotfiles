-- Zero-setup master discovery for cross-host Tasks boards.
--
-- One host is the master. It carries a private marker,
-- ${XDG_STATE_HOME:-~/.local/state}/rex/tasks/master.json, written once by
-- discovery.mark_master(). Every other host probes the ssh:// hosts in its own
-- Rex host list for that marker and caches the answer, so nobody writes host
-- names into shared files or routes by hand. transport.master() calls
-- discover_master() when REX_TASKS_MASTER and the private task-boards.json
-- name no master.
local system = require("system")
local json = require("json")
local M = { ttl = 3600, miss_ttl = 300, probe_timeout = 5 }

local function state_dir()
  return (os.getenv("XDG_STATE_HOME") or (assert(os.getenv("HOME")) .. "/.local/state")) .. "/rex/tasks"
end
function M.marker_path() return state_dir() .. "/master.json" end
local function route_path() return state_dir() .. "/route.json" end

local function decode(text)
  local ok, value = pcall(json.decode, text or "")
  return ok and type(value) == "table" and value or nil
end

-- Marks this host as the master (or clears the mark with on = false).
function M.mark_master(on)
  if on == false then
    os.remove(M.marker_path())
    os.remove(route_path())
    return { master = false }
  end
  assert(system.run({ "mkdir", "-p", state_dir() }), "Cannot create the Tasks state directory")
  local host = (system.run({ "hostname" }) or "localhost"):match("^[^.%s]+") or "localhost"
  local marker = { master = true, host = host, since = os.date("!%Y-%m-%dT%H:%M:%SZ") }
  system.atomic(M.marker_path(), json.encode(marker)) -- raises on failure
  os.remove(route_path())
  return marker
end

function M.is_marked()
  local marker = decode(system.read(M.marker_path()))
  return marker and marker.master == true or false
end

-- "ssh://user@host/…" to "user@host", the destination transport.lua takes.
-- With a port it stays "ssh://user@host:port", which OpenSSH also accepts.
function M.ssh_destination(endpoint)
  if type(endpoint) ~= "string" then return nil end
  local rest = endpoint:match("^ssh://([^/]+)")
  if not rest or not rest:match("^[%w_][%w_.@:%[%]%-]*$") then return nil end
  if rest:find(":", 1, true) or rest:find("[", 1, true) then return "ssh://" .. rest end
  return rest
end

-- The ssh:// hosts in this machine's Rex host list: { label, dest }.
function M.candidates(listing)
  local data = decode(listing or system.run({ "rex", "hosts", "list", "--json" }, nil, 10)) or {}
  local found, seen = {}, {}
  for _, entry in ipairs(data.hosts or {}) do
    local host = entry.host or entry
    for _, endpoint in ipairs(host.endpoints or {}) do
      local dest = M.ssh_destination(endpoint)
      if dest and not seen[dest] then
        seen[dest] = true
        found[#found + 1] = { label = host.label or dest, dest = dest }
      end
    end
  end
  return found
end

-- Asks one host whether it carries the master marker.
function M.probe(dest)
  local script = 'cat "${XDG_STATE_HOME:-$HOME/.local/state}/rex/tasks/master.json" 2>/dev/null'
  local out = system.run({ "ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=" .. M.probe_timeout,
    "-o", "StrictHostKeyChecking=yes", "--", dest, script }, nil, M.probe_timeout + 5)
  local marker = decode(out)
  return marker and marker.master == true and marker or nil
end

-- { dest, label, via } for the master, or nil and a reason. dest "self" means
-- this host is the master. Results are cached in route.json.
function M.discover_master(now)
  now = now or os.time()
  if M.is_marked() then return { dest = "self", label = "this host", via = "marker" } end
  local cached = decode(system.read(route_path()))
  if cached and type(cached.checked) == "number" then
    local age = now - cached.checked
    if cached.master and age < M.ttl then return cached.master end
    if cached.none and age < M.miss_ttl then return nil, cached.none end
  end
  local result, reason
  for _, candidate in ipairs(M.candidates()) do
    if M.probe(candidate.dest) then
      result = { dest = candidate.dest, label = candidate.label, via = "hosts" }
      break
    end
  end
  if not result then reason = "No Rex host carries the Tasks master marker" end
  system.run({ "mkdir", "-p", state_dir() })
  pcall(system.atomic, route_path(), json.encode({ checked = now, master = result, none = reason }))
  return result, reason
end

-- Forget the cached route, for example after the master moved.
function M.forget()
  os.remove(route_path())
end

return M
