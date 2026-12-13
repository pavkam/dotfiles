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
local system = require("system")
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

-- Probing: the second candidate carries the marker.
local probed = {}
discovery.candidates = function() return found end
discovery.probe = function(dest) probed[#probed + 1] = dest return dest == "rigrex" and { master = true } or nil end
local master = discovery.discover_master(1000)
eq(master.dest, "rigrex") eq(master.label, "rigrex") eq(master.via, "hosts")
eq(#probed, 2)
eq(discovery.discover_master(1100).dest, "rigrex", "cached")
eq(#probed, 2, "the cache avoids probing again")
eq(discovery.discover_master(1000 + discovery.ttl + 1).dest, "rigrex", "expired cache probes again")
eq(#probed, 4)

discovery.forget()
discovery.probe = function() return nil end
local none, reason = discovery.discover_master(5000)
eq(none, nil) eq(type(reason), "string")
probed = 0
discovery.probe = function() probed = probed + 1 return { master = true } end
eq(discovery.discover_master(5100), nil, "a recent miss is cached too")
eq(probed, 0)

-- The marked host is its own master.
discovery.mark_master()
eq(discovery.is_marked(), true)
eq(discovery.discover_master(9000).dest, "self")
discovery.mark_master(false)
eq(discovery.is_marked(), false)

os.getenv = getenv
os.execute("rm -rf '" .. home .. "'")
print("Passed " .. checks .. " discovery checks")
