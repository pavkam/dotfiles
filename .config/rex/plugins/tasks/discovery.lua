-- Zero-setup master discovery for cross-host Tasks boards.
--
-- One host is the master. It carries a private marker,
-- ${XDG_STATE_HOME:-~/.local/state}/rex/tasks/master.json, written once by
-- discovery.mark_master(). Every other host probes the ssh:// hosts in its own
-- Rex host list for that marker and caches the answer, so nobody writes host
-- names into shared files or routes by hand. transport.master() calls
-- discover_master() when REX_TASKS_MASTER and the private task-boards.json
-- name no master.
if arg and arg[0] and arg[0]:match("discovery%.lua$") then
  package.path = (arg[0]:match("^(.*)/") or ".") .. "/?.lua;" .. package.path
end
local system = require("tasks_system")
local json = require("json")
local M = { ttl = 3600, miss_ttl = 1800, probe_timeout = 5 }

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
local marker_script = 'cat "${XDG_STATE_HOME:-$HOME/.local/state}/rex/tasks/master.json" 2>/dev/null'
function M.probe(dest)
  local out = system.run({ "ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=" .. M.probe_timeout,
    "-o", "StrictHostKeyChecking=yes", "--", dest, marker_script }, nil, M.probe_timeout + 5)
  local marker = decode(out)
  return marker and marker.master == true and marker or nil
end

-- Probes every candidate at once and returns the destinations that carry the
-- marker, within about M.budget seconds. Slow or dead hosts are abandoned.
M.budget = 2.5
local parallel_script = [=[
budget=$1; shift
dir=$(mktemp -d 2>/dev/null || mktemp -d -t rexprobe)
for dest do
  ( out=$(ssh -T -o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=yes -- "$dest" "$MARKER" 2>/dev/null) &&
    case $out in *'"master":true'*|*'"master": true'*) printf '%s\n' "$dest" >> "$dir/hits" ;; esac ) &
done
ticks=0; limit=$(awk "BEGIN { print int($budget * 10) }")
while [ "$ticks" -lt "$limit" ]; do
  if [ -s "$dir/hits" ]; then sleep 0.3; break; fi  # a short grace to notice a second master
  sleep 0.1; ticks=$((ticks + 1))
done
cat "$dir/hits" 2>/dev/null
kill $(jobs -p) 2>/dev/null
rm -rf "$dir"
]=]
function M.probe_all(candidates)
  if #candidates == 0 then return {} end
  local argv = { "env", "MARKER=" .. marker_script, "sh", "-c", parallel_script, "rex-probe", tostring(M.budget) }
  for _, candidate in ipairs(candidates) do argv[#argv + 1] = candidate.dest end
  local out = system.run(argv, nil, M.budget + 3) or ""
  local hits = {}
  for dest in out:gmatch("[^\n]+") do hits[dest] = true end
  return hits
end

local function fingerprint(candidates)
  local parts = {}
  for _, candidate in ipairs(candidates) do parts[#parts + 1] = candidate.label .. "=" .. candidate.dest end
  table.sort(parts)
  return table.concat(parts, ",")
end

-- Probes now and caches the answer. Several marked hosts: the first label in
-- sort order wins and conflict lists them all.
function M.refresh(now, candidates)
  now = now or os.time()
  candidates = candidates or M.candidates()
  local hits = M.probe_all(candidates)
  local found = {}
  for _, candidate in ipairs(candidates) do
    if hits[candidate.dest] then found[#found + 1] = candidate end
  end
  table.sort(found, function(a, b) return a.label < b.label end)
  local result, reason
  if found[1] then
    result = { dest = found[1].dest, label = found[1].label, via = "hosts" }
    if found[2] then
      local labels = {}
      for _, candidate in ipairs(found) do labels[#labels + 1] = candidate.label end
      result.conflict = labels
    end
  else
    reason = "No Rex host carries the Tasks master marker"
  end
  system.run({ "mkdir", "-p", state_dir() })
  pcall(system.atomic, route_path(), json.encode({ checked = now, master = result, none = reason,
    hosts = fingerprint(candidates) }))
  return result, reason
end

-- Refreshes the cache in a detached process, so the caller never waits.
function M.refresh_later()
  local script = debug.getinfo(1, "S").source:gsub("^@", "")
  system.run({ "sh", "-c", 'PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin"; '
    .. '(lua "$1" --refresh >/dev/null 2>&1 &)', "rex-discovery", script }, nil, 5)
end

-- { dest, label, via[, conflict] } for the master, or nil and a reason. A
-- cached master answers at once; when it is older than M.ttl it is refreshed
-- in the background. Without a cache, probes run in parallel within
-- M.budget seconds. A miss is cached until M.miss_ttl or the host list changes.
function M.discover_master(now)
  now = now or os.time()
  if M.is_marked() then return { dest = "self", label = "this host", via = "marker" } end
  local cached = decode(system.read(route_path()))
  if cached and type(cached.checked) == "number" then
    local age = now - cached.checked
    if cached.master then
      if age >= M.ttl then M.refresh_later() end
      return cached.master
    end
    if cached.none and age < M.miss_ttl then
      local candidates = M.candidates()
      if fingerprint(candidates) == cached.hosts then return nil, cached.none end
      return M.refresh(now, candidates)
    end
  end
  return M.refresh(now)
end

-- After forwarding to the cached master fails: forget it and probe again
-- (bounded by M.budget).
function M.reprobe(now)
  M.forget()
  return M.discover_master(now)
end

-- Forget the cached route, for example after the master moved.
function M.forget()
  os.remove(route_path())
end


-- "lua discovery.lua --refresh" (spawned by refresh_later) probes and caches.
if arg and arg[0] and arg[0]:match("discovery%.lua$") and arg[1] == "--refresh" then
  M.refresh()
end

return M
