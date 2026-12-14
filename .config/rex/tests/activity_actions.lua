-- Activity agent API: ps and ss/lsof parsing, pane trees, ports and the
-- signal confirmation. Fake runners; nothing is signalled.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local agent = dofile(root .. "/plugins/activity/agent.lua")
local checks = 0
local function check(ok, msg) checks = checks + 1 assert(ok, msg) end

local ps = table.concat({
  "    1     0 Ss    0.0  1200 10-00:00:00 /sbin/init",
  "  100     1 Ss    0.1  4000    01:00 -zsh",
  "  110   100 S+    2.5 20000    00:30 /usr/bin/python3 server.py --port 8000",
  "  120   110 S+    0.0  1000    00:10 sleep 60",
  "  200     1 R    50.0  9000    00:05 make -j8",
}, "\n")
local rows = agent.parse_ps(ps)
check(#rows == 5 and rows[3].name == "python3" and rows[3].command:find("server.py", 1, true), "Parse ps rows")

local calls = {}
-- The backend's "activity ps" and "activity listeners" answer from fixtures.
local function runner(outputs)
  return { backend = function(args) calls[#calls + 1] = args return outputs[args[1]] end,
    exec = function() error("Only signals run a program") end }
end
local api = agent.new({ label = "local", root = 100 }, runner({ ps = { ok = true, stdout = ps } }))
local tree = api.processes({})
check(calls[1][1] == "ps", "The process table comes from the backend's activity ps")
check(tree.scope == "pane" and tree.count == 3 and tree.processes[1].pid == 100 and tree.processes[3].depth == 2,
  "The pane's tree from its foreground process")
local busy = api.processes({ scope = "all", limit = 2 })
check(busy.scope == "all" and busy.processes[1].pid == 200 and busy.count == 2, "Busiest processes first")
local remote = agent.new({ label = "rigbox", remote = true }, runner({ ps = { ok = true, stdout = ps } }))
check(remote.processes({}).note:find("remote", 1, true), "A remote pane says what it lists")

local ss = "@@ss\ntcp LISTEN 0 128 127.0.0.1:8000 0.0.0.0:* users:((\"python3\",pid=110,fd=3))\n"
  .. "udp UNCONN 0 0 [::]:5353 [::]:*\n"
local ports = agent.new({ label = "local" }, runner({ listeners = { ok = true, stdout = ss } })).ports({})
check(ports.count == 2 and ports.listeners[2].port == 8000 and ports.listeners[2].process == "python3"
  and ports.listeners[2].pid == 110 and ports.listeners[1].address == "::", "Parse ss listeners")
local lsof = "@@lsof\nCOMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\n"
  .. "node 4242 alex 22u IPv4 0x1 0t0 TCP 127.0.0.1:3000 (LISTEN)\n"
local mac = agent.new({ label = "mac" }, runner({ listeners = { ok = true, stdout = lsof } })).ports({ port = 3000 })
check(mac.count == 1 and mac.listeners[1].process == "node" and mac.listeners[1].pid == 4242, "Parse lsof listeners")

local sent
local signals = agent.new({ label = "local" }, { exec = function(argv) sent = argv return { ok = true } end })
local ok, err = signals.signal({ pid = 120 })
check(not ok and err:find("confirm=true", 1, true) and not sent, "Signals need confirm=true")
check(not signals.signal({ pid = 120, signal = "BOOM", confirm = true }) and not sent, "Only known signals")
local done = signals.signal({ pid = 120, signal = "sigint", confirm = true })
check(done.ok and sent[1] == "kill" and sent[2] == "-INT" and sent[3] == "120", "Send the confirmed signal")
local failing = agent.new({ label = "local" }, { exec = function() return { ok = false, stderr = "kill: (1): Operation not permitted\n" } end })
local denied = failing.signal({ pid = 1, confirm = true })
check(not denied and true or (denied.ok == false and denied.error:find("not permitted", 1, true)), "Report a refused signal")
print("Activity actions passed (" .. checks .. " checks)")
