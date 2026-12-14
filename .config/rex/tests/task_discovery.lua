-- Tasks master discovery (plugins/tasks/discovery.lua). Runs with plain Lua.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
package.path = root .. "/plugins/tasks/?.lua;" .. package.path
local home = os.tmpname()
os.remove(home)
os.execute("mkdir -p '" .. home .. "'")
local saved_state = os.getenv("XDG_STATE_HOME")
-- Point discovery at a scratch state directory through a stubbed getenv.
local getenv = os.getenv
os.getenv = function(name) if name == "XDG_STATE_HOME" then return home end return getenv(name) end
local discovery = require("discovery")
local system = require("tasks_system")
local checks = 0
local function eq(a, b, context)
  checks = checks + 1
  assert(a == b, (context or "check") .. " expected " .. tostring(b) .. ", got " .. tostring(a))
end

eq(discovery.ssh_destination("ssh://rigrex"), "rigrex")
eq(discovery.ssh_destination("ssh://alice@devbox"), "alice@devbox")
eq(discovery.ssh_destination("ssh://alice@devbox:2222"), "ssh://alice@devbox:2222", "a port keeps the URI")
eq(discovery.ssh_destination("ssh://-oProxyCommand=x"), nil, "option-like hosts are refused")
eq(discovery.ssh_destination("tailnet://box"), nil)

local listing = [[{"hosts":[{"host":{"label":"studio","endpoints":["tailnet://studio","ssh://alex@studio"]}},
  {"host":{"label":"rigrex","endpoints":["ssh://rigrex"]}},{"host":{"label":"dup","endpoints":["ssh://rigrex"]}}]}]]
local found = discovery.candidates(listing)
eq(#found, 2, "ssh endpoints only, deduplicated")
eq(found[1].label, "studio") eq(found[1].dest, "alex@studio")
eq(found[2].dest, "rigrex")

-- Probing: every candidate at once; the second carries the marker.
local listed = found
local probes, later = 0, 0
discovery.candidates = function() return listed end
discovery.probe_all = function(candidates)
  probes = probes + 1
  local hits = {}
  for _, c in ipairs(candidates) do if c.dest == "rigrex" then hits[c.dest] = true end end
  return hits
end
discovery.refresh_later = function() later = later + 1 end
local master = discovery.discover_master(1000)
eq(master.dest, "rigrex") eq(master.label, "rigrex") eq(master.via, "hosts")
eq(probes, 1)
eq(discovery.discover_master(1100).dest, "rigrex", "cached")
eq(probes, 1, "the cache answers without probing")
eq(discovery.discover_master(1000 + discovery.ttl + 1).dest, "rigrex", "an expired master still answers at once")
eq(probes, 1, "no probe on the caller's path")
eq(later, 1, "an expired master refreshes in the background")

-- A miss is cached until the host list changes.
discovery.forget()
discovery.probe_all = function() probes = probes + 1 return {} end
probes = 0
local none, reason = discovery.discover_master(5000)
eq(none, nil) eq(type(reason), "string") eq(probes, 1)
eq(discovery.discover_master(5100), nil, "a recent miss is cached")
eq(probes, 1)
listed = { found[1], found[2], { label = "new", dest = "newhost" } }
discovery.discover_master(5200)
eq(probes, 2, "a changed host list probes again")

-- Two marked hosts: the first label wins and the conflict is reported.
discovery.forget()
listed = { { label = "zeta", dest = "zeta" }, { label = "alpha", dest = "alpha" } }
discovery.probe_all = function() return { zeta = true, alpha = true } end
master = discovery.discover_master(6000)
eq(master.label, "alpha") eq(#master.conflict, 2)

-- reprobe forgets the cache.
discovery.probe_all = function() return { zeta = true } end
eq(discovery.reprobe(6100).label, "zeta")

-- Real parallel probes stay within the budget, even for dead hosts.
package.loaded.discovery = nil
local real = require("discovery")
local started = os.time()
local hits = real.probe_all({ { label = "refused", dest = "ssh://127.0.0.1:1" },
  { label = "blackhole", dest = "ssh://192.0.2.1" }, { label = "refused2", dest = "ssh://127.0.0.1:9" } })
local spent = os.time() - started
eq(next(hits), nil, "no dead host is a master")
assert(spent <= real.budget + 2, "probing dead hosts took " .. spent .. " s")
checks = checks + 1

-- The marked host is its own master.
discovery = real
discovery.mark_master()
eq(discovery.is_marked(), true)
eq(discovery.discover_master(9000).dest, "self")
discovery.mark_master(false)
eq(discovery.is_marked(), false)

os.getenv = getenv
os.execute("rm -rf '" .. home .. "'")
print("Passed " .. checks .. " discovery checks")
