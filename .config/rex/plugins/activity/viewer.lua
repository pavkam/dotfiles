local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local G = ui.glyphs -- every symbol comes from the toolkit's table, never as a character in a string
local viewer_panes = ui:viewer_panes(rex)
-- Facts on one line, set apart by a dot with two spaces each side.
local function gap() return "  " .. G.sep .. "  " end
local function dotted(...)
  local parts = { ... }
  for i = 1, select("#", ...) do parts[i] = tostring(parts[i]) end
  return table.concat(parts, gap())
end
local function process_name(name) return ui.process_name(name, rex.args.icons) end
local function open_process_pane(pid, options, name)
  return viewer_panes.open(ui.pane_title(G.chart_up + "Process", "PID " .. pid, process_name(name)), options)
end

-- Pages register tab-row controls and a divider badge for their tab.
local tab_options, tab_badges = {}, {}
-- State the tabs share, such as the machine the work pane is on.
local shared = {
  prefs = ui.preferences("activity"),
  -- Which system this is decides which tabs and columns exist. Not every system
  -- tells without a command. Then this is nil until the answer (ask_system).
  system = ui.here():known_sysname(),
  footer_order = ui.action_order{ "Ctrl+D", "F5", "F7", "F8" },
  -- The results of an open search belong to the machine the pane has left. One
  -- that was typed before the first host was known runs there instead.
  leave_search = function(page, before)
    if not page.source then return end
    if before and before.kind ~= "pending" then page:end_source() else page.source:schedule() end
  end,
}
local sampling_order = ui.action_order{ selection = false, open = false, "F5", "F7", "F8" }
local function load_tab(name, tabs, navigate)
  -- On another Rex host the plugin's files arrive with the bundle (ui.command).
  local chunk = assert(loadfile(ui.plugin_dir() .. name .. ".lua"))
  return chunk(ui, rex, tabs, navigate, {
    open_process = open_process_pane, tab_options = tab_options, tab_badges = tab_badges,
    shared = shared,
  })
end

-- A live activity monitor for Linux and macOS: CPU, memory, network, CPU cycles,
-- processes and connections, plus an animated wall that follows the load.
-- Every reading comes from stock tools run as background jobs, so the pane
-- keeps responding while top takes its one-second sample.
local interval = math.max(1, math.min(60, tonumber(rex.args.interval) or 1))
local network = rex.args.network ~= false
local metrics_pid = tonumber(rex.args.detail_pid)
local history_size = 120
local unpack = table.unpack or unpack

-- Formatting ---------------------------------------------------------------

local function size_text(bytes, base)
  base = base or 1000
  local units = { "B", "KB", "MB", "GB", "TB" }
  local u = 1
  bytes = bytes or 0
  while bytes >= base and u < #units do bytes, u = bytes / base, u + 1 end
  if u == 1 then return ("%.0f B"):format(bytes) end
  return (bytes < 10 and "%.1f %s" or "%.0f %s"):format(bytes, units[u])
end

local function count_text(n)
  local units = { "", "k", "M", "G", "T" }
  local u = 1
  n = n or 0
  while n >= 1000 and u < #units do n, u = n / 1000, u + 1 end
  return ((n < 10 and u > 1) and "%.1f%s" or "%.0f%s"):format(n, units[u])
end

-- Options whose value is a secret: whole words, and endings by their last four letters.
local secret_words = { bearer = true, auth = true, key = true }
local secret_endings = { word = "password", sswd = "passwd", cret = "secret", oken = "token", ikey = "apikey",
  tion = "authorization", okie = "cookie" }
local function sensitive(word)
  local key = word:find("[-_]") and word:gsub("[-_]", "") or word
  local ending = secret_endings[key:sub(-4)]
  return secret_words[key] or ending and key:sub(-#ending) == ending
end

-- Command lines can carry secrets. ps flattens argv, so everything after the
-- first option that looks like one goes, instead of guessing where a quoted or
-- multi-word value ends. So do the credentials in a URL. Returns the line and
-- whether it hides something. Every tab uses this one rule.
function shared.hide_secrets(line)
  local shown, logins = line:gsub("(://)[^/%s]+@", "%1…@")
  for pos, word in shown:lower():gmatch("()([%w_%-]+)") do
    if sensitive(word) then return shown:sub(1, pos + #word - 1) .. " …", true end
  end
  return shown, logins > 0
end

local function percent_text(fraction) return ("%.0f%%"):format((fraction or 0) * 100) end

local function uptime_text(s)
  local days, hours, minutes = math.floor(s / 86400), math.floor(s / 3600) % 24, math.floor(s / 60) % 60
  if days > 0 then return days .. "d " .. hours .. "h" end
  if hours > 0 then return hours .. "h " .. minutes .. "m" end
  return minutes .. "m"
end

-- Chip fills. Rex resolves these slots against the terminal's palette.
local fills = { coral = "red", maroon = "magenta", salmon = "yellow", cream = "green", cyan = "cyan", dim = "bright_black" }

-- Sampling -----------------------------------------------------------------

-- One round is one request to the backend's activity module ("sample"),
-- which reads /proc on Linux and runs top, sysctl, vm_stat, netstat and ps
-- on macOS, and prints the sections parsed below. nettop can take many
-- seconds on a busy Mac, so it runs as a separate job on its own cadence and
-- never holds back the main round.
local backend = require("dot.backend")

local nettop_argv = { "/usr/bin/nettop", "-P", "-L", "1", "-J", "bytes_in,bytes_out", "-x" }
if metrics_pid then
  nettop_argv[#nettop_argv + 1] = "-p"
  nettop_argv[#nettop_argv + 1] = tostring(metrics_pid)
end


local function sections(text)
  local out, current = {}, nil
  for _, line in ipairs(ui.lines(text, "\n", true)) do
    local name = line:match("^@@([%a_][%w_]*)$")
    if name then
      current = {}
      out[name] = current
    elseif current then
      current[#current + 1] = line
    end
  end
  return out
end

local units = { B = 1, K = 1024, M = 1024 ^ 2, G = 1024 ^ 3, T = 1024 ^ 4 }
local function bytes_of(text)
  local n, unit = (text or ""):match("^([%d.]+)([BKMGT]?)")
  if not n then return nil end
  return tonumber(n) * (units[unit] or 1)
end
local function number_of(text) return tonumber(((text or ""):gsub("[+-]$", ""))) end

local parse = {}

function parse.sysctl(lines, s)
  s.memory.total = tonumber(lines[1]) or 0
  s.logical_cpus = tonumber(lines[2]) or 0
  s.boot_time = tonumber((lines[3] or ""):match("sec = (%d+)")) or 0
  s.cpu_model = (lines[4] or ""):gsub("%s+$", "")
  for _, line in ipairs(lines) do
    local used, total = line:match("used = ([%d.]+%a)"), line:match("total = ([%d.]+%a)")
    if line:match("^vm.swapusage") then
      s.memory.swap_used, s.memory.swap_total = bytes_of(used) or 0, bytes_of(total) or 0
    end
    local a, b, c = line:match("^vm.loadavg: { ([%d.]+) ([%d.]+) ([%d.]+)")
    if a then s.load = { tonumber(a), tonumber(b), tonumber(c) } end
  end
end

function parse.vm(lines, s)
  local page, pages = 4096, {}
  for _, line in ipairs(lines) do
    page = tonumber(line:match("page size of (%d+) bytes")) or page
    local key, value = line:match('^"?(.-)"?:%s+(%d+)%.$')
    if key then pages[key] = tonumber(value) end
  end
  local m = s.memory
  local purgeable = pages["Pages purgeable"] or 0
  m.app = math.max(0, (pages["Anonymous pages"] or 0) - purgeable) * page
  m.wired = (pages["Pages wired down"] or 0) * page
  m.compressed = (pages["Pages occupied by compressor"] or 0) * page
  m.cached = ((pages["File-backed pages"] or 0) + purgeable) * page
  m.used = m.app + m.wired + m.compressed
  m.free = math.max(0, (m.total or 0) - m.used - m.cached)
  m.pageins, m.pageouts = pages["Pageins"] or 0, pages["Pageouts"] or 0
  m.faults = pages["Translation faults"] or 0
end

-- Link rows carry the byte counters. Read them from the end, because the
-- address column is empty for some interfaces.
function parse.net(lines, s)
  for _, line in ipairs(lines) do
    local name = line:match("^(%S+)%s+%d+%s+<Link#%d+>")
    if name then
      local fields = {}
      for field in line:gmatch("%S+") do fields[#fields + 1] = field end
      local up = not name:find("%*$")
      name = name:gsub("%*$", "")
      s.interfaces[#s.interfaces + 1] = {
        name = name, up = up, loopback = name:match("^lo%d") ~= nil,
        in_bytes = tonumber(fields[#fields - 4]) or 0, out_bytes = tonumber(fields[#fields - 1]) or 0,
      }
    end
  end
end

function parse.disk(lines, s)
  for _, line in ipairs(lines) do
    s.disk_read = s.disk_read + (tonumber(line:match('"Bytes %(Read%)"=(%d+)')) or 0)
    s.disk_written = s.disk_written + (tonumber(line:match('"Bytes %(Write%)"=(%d+)')) or 0)
  end
end

function parse.ps(lines, s)
  for _, line in ipairs(lines) do
    local pid, command = line:match("^%s*(%d+)%s+(.+)$")
    -- PID maps use string keys; integer keys in the millions are slow on some Lua hosts.
    if pid then s.names[pid] = command:match("([^/]+)$") or command end
  end
end

-- "name.pid,bytes_in,bytes_out,". Names may contain dots and commas.
local function parse_nettop(text)
  local net, found = {}, false
  for _, line in ipairs(ui.lines(text)) do
    local who, read, written = line:match("^(.+),(%d+),(%d+),$")
    local pid = who and tonumber(who:match("%.(%d+)$"))
    if pid then
      net[tostring(pid)] = { ["in"] = tonumber(read), out = tonumber(written) }
      found = true
    end
  end
  return found and net or nil
end

local function endpoint(text)
  if text == "*.*" then return "" end
  local host, port = text:match("^(.*)%.([%d*]+)$")
  if not host then return text end
  return host .. ":" .. port
end

function parse.conn(lines, s)
  for _, line in ipairs(lines) do
    local proto, here, there, state, rest = line:match("^(tcp%d*)%s+%d+%s+%d+%s+(%S+)%s+(%S+)%s+(%u[%u_%d]*)%s+(.*)$")
    if proto then
      local name, pid = rest:match("^%d+%s+%d+%s+%d+%s+%d+%s+(.-):(%d+)%s")
      s.connections[#s.connections + 1] = {
        protocol = proto, ["local"] = endpoint(here), remote = endpoint(there), state = state,
        process = name, pid = tonumber(pid) or 0,
      }
    end
  end
end

-- Only the second sample has rates. Put command last in -stats so names with
-- spaces parse, and strip the +/- change markers.
function parse.top(lines, s)
  local start = 1
  for i, line in ipairs(lines) do
    if line:match("^Processes:") then start = i end
  end
  local header = false
  for i = start, #lines do
    local line = lines[i]
    if not header then
      local total, running = line:match("^Processes: (%d+) total, (%d+) running")
      if total then s.tasks, s.running = tonumber(total), tonumber(running) end
      s.threads = tonumber(line:match("(%d+) threads")) or s.threads
      local user, sys, idle = line:match("^CPU usage: ([%d.]+)%% user, ([%d.]+)%% sys, ([%d.]+)%% idle")
      if user then s.user, s.sys, s.idle = tonumber(user) / 100, tonumber(sys) / 100, tonumber(idle) / 100 end
      header = line:match("^PID%s") ~= nil
    else
      local pid, ppid, cpu, mem, cycles, instrs, command =
        line:match("^%s*(%d+)%s+(%d+)%s+([%d.]+)%s+(%S+)%s+(%S+)%s+(%S+)%s+(.-)%s*$")
      if pid then
        pid = tonumber(pid)
        s.processes[#s.processes + 1] = {
          pid = pid, ppid = tonumber(ppid), cpu = tonumber(cpu) or 0,
          footprint = bytes_of(mem) or 0, cycles = number_of(cycles) or 0, instructions = number_of(instrs) or 0,
          top_name = command,
        }
      end
    end
  end
  s.top = header
end

-- Linux counters are cumulative. Keep the previous reading so each round
-- reports CPU shares for the time between rounds.
local linux_previous = {}
local function words(line)
  local out = {}
  for word in line:gmatch("%S+") do out[#out + 1] = word end
  return out
end

local function parse_linux(found, s)
  local info = {}
  for _, line in ipairs(found.linux) do
    local key, value = line:match("^(%a+) (.*)$")
    if key then info[key] = value end
  end
  local tick, page = tonumber(info.tick) or 100, tonumber(info.page) or 4096
  s.linux = true
  s.logical_cpus = tonumber(info.cpus) or 1
  s.cpu_model = (info.model or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
  s.host, s.kernel = (info.host or ""):match("^(%S+)%s*(%S*)")

  -- Busy time includes steal, so a crowded virtual machine shows its real headroom.
  local function read_stat(lines)
    local total_cpu, per_core = nil, {}
    for _, line in ipairs(lines or {}) do
      local f = words(line)
      if f[1] and f[1]:match("^cpu%d*$") then
        local n = {}
        for i = 2, 9 do n[i - 1] = tonumber(f[i]) or 0 end
        local idle = n[4] + n[5]
        local total = 0
        for _, v in ipairs(n) do total = total + v end
        local reading = { total = total, idle = idle, user = n[1] + n[2], sys = n[3] + n[6] + n[7] }
        if f[1] == "cpu" then total_cpu = reading else per_core[#per_core + 1] = reading end
      elseif f[1] == "btime" then s.boot_time = tonumber(f[2]) or 0
      elseif f[1] == "procs_running" then s.running = tonumber(f[2]) or 0 end
    end
    return total_cpu, per_core
  end
  local previous = linux_previous
  local cpu, cores = read_stat(found.lstat)
  -- The first round has no earlier sample; the reading taken 100 ms before stands in.
  if not previous.cpu and found.lstat0 then
    local cpu0, cores0 = read_stat(found.lstat0)
    -- "pid start ticks" from the same earlier moment, for per-process shares.
    local procs0 = {}
    for _, line in ipairs(found.pstat0 or {}) do
      local pid, start, ticks = line:match("^(%d+) (%d+) (%d+)$")
      if pid then procs0[pid .. " " .. start] = tonumber(ticks) end
    end
    previous = { cpu = cpu0, cores = cores0, procs = procs0 }
  end
  local function share(now, before)
    local dt = before and now.total - before.total or 0
    if dt <= 0 then return nil end
    return (now.user - before.user) / dt, (now.sys - before.sys) / dt, (now.idle - before.idle) / dt
  end
  if cpu then
    s.user, s.sys, s.idle = share(cpu, previous.cpu)
    s.cores = {}
    for i, core in ipairs(cores) do
      local _, _, idle = share(core, previous.cores and previous.cores[i])
      s.cores[i] = idle and math.max(0, math.min(1, 1 - idle)) or 0
    end
  end

  local kib = {}
  for _, line in ipairs(found.meminfo or {}) do
    local key, value = line:match("^(%S+):%s+(%d+)")
    if key then kib[key] = tonumber(value) * 1024 end
  end
  local m = s.memory
  m.total = kib.MemTotal or 0
  m.cached = (kib.Buffers or 0) + (kib.Cached or 0) + (kib.SReclaimable or 0) - (kib.Shmem or 0)
  m.cached = math.max(0, m.cached)
  m.free = kib.MemFree or 0
  m.used = math.max(0, m.total - (kib.MemAvailable or (m.free + m.cached)))
  m.app = math.max(0, m.total - m.free - m.cached)
  m.wired, m.compressed = 0, 0
  m.swap_total = kib.SwapTotal or 0
  m.swap_used = math.max(0, m.swap_total - (kib.SwapFree or 0))
  for _, line in ipairs(found.vmstat or {}) do
    local key, value = line:match("^(%S+) (%d+)")
    if key == "pgmajfault" then m.pageins = tonumber(value)
    elseif key == "pgfault" then m.faults = tonumber(value) end
  end

  local a, b, c = ((found.loadavg or {})[1] or ""):match("^([%d.]+) ([%d.]+) ([%d.]+)")
  if a then s.load = { tonumber(a), tonumber(b), tonumber(c) } end

  local function read_interfaces(lines)
    local list = {}
    for _, line in ipairs(lines or {}) do
      local name, rest = line:match("^%s*([^:%s]+):%s*(.*)$")
      if name then
        local f = words(rest)
        list[#list + 1] = { name = name, up = true, loopback = name == "lo",
          in_bytes = tonumber(f[1]) or 0, out_bytes = tonumber(f[9]) or 0 }
      end
    end
    return list
  end
  -- "name sectors_read sectors_written" for whole disks, so partitions are not counted twice.
  local function read_disks(lines)
    local read, written = 0, 0
    for _, line in ipairs(lines or {}) do
      local f = words(line)
      read = read + (tonumber(f[2]) or 0) * 512
      written = written + (tonumber(f[3]) or 0) * 512
    end
    return read, written
  end
  s.interfaces = read_interfaces(found.netdev)
  s.disk_read, s.disk_written = read_disks(found.diskstats)
  -- Readings from 100 ms earlier, so the first round already has network and disk rates.
  if found.netdev0 then
    local read0, written0 = read_disks(found.diskstats0)
    s.warm = { dt = 0.1, interfaces = read_interfaces(found.netdev0), disk_read = read0, disk_written = written0,
      memory = s.memory }
  end
  local df = words((found.df or {})[2] or "")
  if df[2] then s.disk_root = { total = (tonumber(df[2]) or 0) * 1024, used = (tonumber(df[3]) or 0) * 1024 } end

  -- "pid ppid ticks threads start rss name", kernel threads already left out.
  -- Shares are of one core, as in top, so a busy process can exceed 100%.
  local procs, threads = {}, 0
  local span = cpu and previous.cpu and (cpu.total - previous.cpu.total) / math.max(1, #cores) or 0
  for _, line in ipairs(found.pstat or {}) do
    local pid, ppid, ticks, count, start, rss, name = line:match("^(%d+) (%d+) (%d+) (%d+) (%d+) (%d+) (.*)$")
    if pid then
      pid, ticks = tonumber(pid), tonumber(ticks)
      local key = pid .. " " .. start
      local before = previous.procs and previous.procs[key]
      threads = threads + tonumber(count)
      procs[key] = ticks
      s.processes[#s.processes + 1] = {
        pid = pid, ppid = tonumber(ppid), name = name, top_name = name, cycles = 0, instructions = 0,
        cpu = before and span > 0 and math.max(0, ticks - before) / span * 100 or 0,
        footprint = tonumber(rss) * page,
      }
      s.names[tostring(pid)] = name
    end
  end
  s.tasks, s.threads, s.top = #s.processes, threads, true
  -- "pid user args" from wide panes, joined to the processes by PID.
  local extra = {}
  for _, line in ipairs(found.pargs or {}) do
    local pid, user, args = line:match("^%s*(%d+)%s+(%S+)%s*(.*)$")
    if pid then extra[pid] = { user = user, args = args } end
  end
  if next(extra) then
    for _, p in ipairs(s.processes) do
      local more = extra[tostring(p.pid)]
      if more then p.user, p.args = more.user, more.args end
    end
  end
  for _, line in ipairs(found.lconn or {}) do
    local f = words(line)
    if f[5] then
      local state = f[1] == "ESTAB" and "ESTABLISHED" or f[1]
      local name, pid = line:match('users:%(%("([^"]*)",pid=(%d+)')
      s.connections[#s.connections + 1] = { protocol = "tcp", ["local"] = f[4], remote = f[5]:gsub("^%*:%*$", ""),
        state = state, process = name, pid = tonumber(pid) or 0 }
    end
  end
  linux_previous = { cpu = cpu, cores = cores, procs = procs }
  return s
end

local function snapshot(text)
  local found = sections(text)
  if found.linux then
    return parse_linux(found, {
      memory = {}, interfaces = {}, processes = {}, connections = {}, names = {},
      load = { 0, 0, 0 }, disk_read = 0, disk_written = 0,
    })
  end
  if found.unsupported then
    return nil, "Activity reads macOS counters. This host runs " .. (found.unsupported[1] or "another system") .. "."
  end
  local s = {
    memory = {}, interfaces = {}, processes = {}, connections = {}, names = {},
    load = { 0, 0, 0 }, disk_read = 0, disk_written = 0,
  }
  for name, read in pairs(parse) do
    if found[name] then read(found[name], s) end
  end
  if not s.top then return nil, "top returned no process sample" end
  for _, p in ipairs(s.processes) do p.name = s.names[tostring(p.pid)] or p.top_name end
  return s
end

-- Rates --------------------------------------------------------------------

local hist = {}
local function push(list, value)
  list[#list + 1] = value
  if #list > history_size then table.remove(list, 1) end
end
local function moved(now, before) return (now and before and now >= before) and now - before or 0 end

local rates, previous, previous_at
local process_history = {}
-- JSON has no NaN. A false network sample represents a gap in the chart.
if metrics_pid and rex.args.history then
  local history = rex.args.history
  for i, value in ipairs(history.network) do
    if value == false then history.network[i] = 0 / 0 end
  end
  process_history[tostring(metrics_pid)] = history
end
-- What the samples add up to stays here. The reads are queries of one page: the
-- dashboard, or a details pane.
local sampler = { paused = not shared.prefs:get("sampling", true), took = {} }

-- Per-process network bytes a second, from the two latest nettop readings.
local net_rates, net_previous, net_previous_at = nil, nil, nil

local function ingest_net(net, at)
  if net_previous and at > net_previous_at then
    local dt, result = at - net_previous_at, {}
    for pid, now in pairs(net) do
      local old = net_previous[pid]
      if old then
        result[pid] = { ["in"] = moved(now["in"], old["in"]) / dt, out = moved(now.out, old.out) / dt }
      end
    end
    net_rates = result
  end
  net_previous, net_previous_at = net, at
end
local events = {}
for _, key in ipairs({ "cpu", "user", "sys", "samples", "rx", "tx", "cycles", "ipc", "pageins", "disk_read", "disk_write" }) do
  hist[key] = {}
end

local function event(at, text, pid, name)
  events[#events + 1] = { at = at, description = text .. (name or ""), pid = pid or 0,
    name = name, label = name and text .. process_name(name), clock = ui.local_time(os.time(), "%H:%M:%S") }
  if #events > 50 then table.remove(events, 1) end
end

local function ingest(s, at)
  local r = {
    at = at, interval = previous_at and at - previous_at or 0, memory = s.memory, load = s.load,
    cpu_model = s.cpu_model ~= "" and s.cpu_model or "This Mac", logical_cpus = s.logical_cpus,
    uptime = math.max(0, os.time() - s.boot_time), boot_time = s.boot_time, tasks = s.tasks or #s.processes,
    running = s.running or 0, threads = s.threads or 0,
    cpu = 1 - (s.idle or 1), user = s.user or 0, sys = s.sys or 0,
    rx = 0, tx = 0, interfaces = {}, cycles = 0, instructions = 0, ipc = 0, pageins = 0, faults = 0,
    disk_read = 0, disk_write = 0, nettop = net_previous ~= nil, connections = s.connections, established = 0, listening = 0,
    processes = s.processes,
    linux = s.linux, cores = s.cores, disk_root = s.disk_root, host = s.host, kernel = s.kernel,
  }
  for _, c in ipairs(s.connections) do
    if c.state == "ESTABLISHED" then r.established = r.established + 1
    elseif c.state == "LISTEN" then r.listening = r.listening + 1 end
  end
  local dt, base = r.interval, previous
  -- Without an earlier round, use the readings the sampler took 100 ms before.
  if not (base and dt > 0) and s.warm then base, dt = s.warm, s.warm.dt end
  if base and dt > 0 then
    local pm = base.memory
    r.pageins = moved(s.memory.pageins, pm.pageins) / dt
    r.faults = moved(s.memory.faults, pm.faults) / dt
    r.disk_read = moved(s.disk_read, base.disk_read) / dt
    r.disk_write = moved(s.disk_written, base.disk_written) / dt
    local before = {}
    for _, i in ipairs(base.interfaces) do before[i.name] = i end
    for _, i in ipairs(s.interfaces) do
      local old = before[i.name]
      if i.up and not i.loopback and old then
        local rate = { name = i.name, ["in"] = moved(i.in_bytes, old.in_bytes) / dt, out = moved(i.out_bytes, old.out_bytes) / dt }
        r.rx, r.tx = r.rx + rate["in"], r.tx + rate.out
        if rate["in"] > 0 or rate.out > 0 then r.interfaces[#r.interfaces + 1] = rate end
      end
    end
    table.sort(r.interfaces, function(a, b) return a["in"] + a.out > b["in"] + b.out end)
  end
  local sockets = {}
  for _, c in ipairs(s.connections) do
    local key = tostring(c.pid)
    sockets[key] = (sockets[key] or 0) + 1
  end
  local old_names = previous and previous.names or {}
  for _, p in ipairs(s.processes) do
    -- top's counters cover its own sampling delay.
    p.cycles, p.instructions = p.cycles / interval, p.instructions / interval
    p.ipc = p.cycles > 0 and p.instructions / p.cycles or 0
    local key = tostring(p.pid)
    p.sockets = sockets[key] or 0
    local net = net_rates and net_rates[key]
    p.has_net = net ~= nil
    p.net_in, p.net_out = net and net["in"] or 0, net and net.out or 0
    p.net = p.net_in + p.net_out
    r.cycles, r.instructions = r.cycles + p.cycles, r.instructions + p.instructions
  end
  r.ipc = r.cycles > 0 and r.instructions / r.cycles or 0

  -- Record threshold crossings rather than repeating an alert every sample.
  local top
  for _, p in ipairs(s.processes) do
    if p.pid ~= 0 and (not top or p.cpu > top.cpu) then top = p end
  end
  local last = function(list) return list[#list] end
  if r.cpu >= 0.8 and (not last(hist.cpu) or last(hist.cpu) < 0.8) then
    event(at, "CPU above 80%" .. (top and ": " or ""), top and top.pid, top and top.name)
  end
  if r.rx + r.tx >= 10e6 and (not last(hist.rx) or last(hist.rx) + last(hist.tx) < 10e6) then
    event(at, "Network above 10 MB/s")
  end
  if previous and (s.memory.swap_used or 0) > (previous.memory.swap_used or 0) + 64 * 1024 * 1024 then
    event(at, ("Swap grew by %d MB"):format((s.memory.swap_used - previous.memory.swap_used) / 1048576))
  end

  push(hist.cpu, r.cpu)
  push(hist.user, r.user)
  push(hist.sys, r.sys)
  push(hist.samples, r.cpu)
  push(hist.cycles, r.cycles)
  push(hist.ipc, r.ipc)
  if base and dt > 0 then
    push(hist.rx, r.rx)
    push(hist.tx, r.tx)
    push(hist.pageins, r.pageins)
    push(hist.disk_read, r.disk_read)
    push(hist.disk_write, r.disk_write)
  end
  local alive = {}
  for _, p in ipairs(s.processes) do
    local key = tostring(p.pid)
    local h = process_history[key]
    if not h or (old_names[key] and old_names[key] ~= s.names[key]) then
      h = { cpu = {}, memory = {}, network = {} }
    end
    push(h.cpu, p.cpu)
    push(h.memory, p.footprint)
    -- An old rate is no new sample.
    push(h.network, p.has_net and not sampler.network_problem and p.net or 0 / 0)
    alive[key] = h
  end
  process_history = alive
  previous, previous_at, rates = s, at, r
end

-- The machine the work pane is on, when that is not this one.
local function remote(where)
  return where and where.kind ~= "local" and where or nil
end
local work_block = rex.args.source_block or rex.args.work_block
local follows = work_block ~= nil and ui.host ~= nil and ui.host.where ~= nil

-- A different machine starts fresh: its history, rates, events and process
-- counters say nothing about the one before.
local function reset_samples()
  sampler.problem, sampler.network_problem, sampler.unsupported, sampler.took = nil, nil, nil, {}
  rates, previous, previous_at, net_rates, net_previous, net_previous_at = nil, nil, nil, nil, nil, nil
  process_history, linux_previous = {}, {}
  for _, list in pairs(hist) do for i = #list, 1, -1 do list[i] = nil end end
  for i = #events, 1, -1 do events[i] = nil end
end

-- Take the machine to sample.
local function set_place(where)
  local where_id = where and where.id or "local"
  if metrics_pid and rex.args.host_id and rex.args.host_id ~= where_id then
    sampler.host_changed, sampler.problem = true, "Process host changed"
    return
  end
  if sampler.where_id ~= nil and sampler.where_id ~= where_id then reset_samples() end
  sampler.where_id, sampler.where = where_id, where
end

local function failure(result, err)
  local detail = result and ((result.stderr or ""):gsub("%s+$", "")) or tostring(err or "No answer")
  return detail ~= "" and detail or "exit " .. tostring(result.code)
end

-- A round is kept until the next one, so it may not hold what the table hides.
-- The command lines of a wide pane come last, one process a line, cut after 200
-- characters. An address without a / at the end can be a login that was cut off,
-- where an @ says nothing: a name or a password can hold one too.
local arguments = "\n@@pargs\n"
local function without_secrets(text)
  local at = text:find(arguments, 1, true)
  if not at then return text end
  local out = {}
  for _, line in ipairs(ui.lines(text:sub(at + #arguments))) do
    local head, args = line:match("^(%s*%d+%s+%S+%s*)(.*)$")
    if head then
      if #line >= 200 then args = args:gsub("(://)[^/%s]*$", "%1…") end
      out[#out + 1] = head .. shared.hide_secrets(args)
    end
  end
  return text:sub(1, at + #arguments - 1) .. table.concat(out, "\n")
end

-- One round. Its text is read when it arrives, because rates and history need
-- every round once and in order.
local function read_sample(exec, context)
  local asked, where = sampler.asked, sampler.where
  sampler.asked = nil
  -- top measures for as long as a round lasts. Only the first round and one that
  -- was asked for count as work.
  if rates and not rates.linux and not asked then context.wait() end
  local at = os.clock()
  local result, err = backend.request({ host = ui.host, where = where }, "activity",
    { "sample", tostring(interval), network and "1" or "0", sampler.wide and "1" or "0" }, { timeout = 30 })(exec)
  if result and (result.ok or (result.stdout or ""):find("\n@@top\n", 1, true)) then
    return { at = at, took = os.clock() - at, text = without_secrets(result.stdout or "") }
  end
  if not where then return nil, failure(result, err) end
  local _, message = ui.host.classify(result, err)
  return nil, message or failure(result, err)
end

-- nettop waits for its counters, so it never counts as work.
local function read_network(exec, context)
  context.wait()
  local at = os.clock()
  local result, err = exec(nettop_argv, { timeout = 60 })
  if result and result.stdout and parse_nettop(result.stdout) then
    return { at = at, took = os.clock() - at, text = result.stdout }
  end
  return nil, result and result.ok and "nettop gave no readings" or failure(result, err)
end

-- Observe what the page needs now. While paused only a round that was asked for
-- is read. Without a place, or on a system it cannot read, nothing is.
local function follow_samples()
  local page, where = sampler.page, sampler.where
  if not page or not sampler.where_id then return end
  -- Over SSH sample every two seconds at most: one batched pass per round.
  -- Five times less often after 15 s without keys, and every 30 s while hidden.
  local every = where and math.max(2, interval) or interval
  local function observe(name, key, on, asked, fetch, receive)
    -- A query rests between two reads. Rounds start at a steady pace instead, and
    -- top alone takes as long as one of them.
    local took = sampler.took[name] or 0
    local function rest(seconds) return math.max(0.1, seconds - took) end
    page:observe(name, { key = { "activity", name, key },
      enabled = on and not sampler.unsupported and (asked or not sampler.paused),
      every = not sampler.paused and rest(every) or nil, idle_every = rest(every * 5), idle_after = 15,
      hidden_every = rest(math.max(30, every)), keep = 0, pulse = false, fetch = fetch }, receive)
  end
  observe("sample", sampler.where_id, true, sampler.once, read_sample, function(found, result)
    sampler.once, sampler.asked = nil, nil
    if not result.error then sampler.took.sample = found.took end
    if result.error and where then
      -- Never keep another machine's readings up: say which and why.
      rates = nil
      sampler.problem = (ui.host.label(where, 40) or where.label or "Remote host") .. ": " .. result.error
    elseif result.error then
      sampler.problem = "Sampling failed: " .. result.error
    else
      local s, problem = snapshot(found.text)
      if s then ingest(s, found.at) end
      sampler.problem, sampler.unsupported = problem, not s and problem:match("^Activity reads") ~= nil
    end
    follow_samples()
    sampler.news()
  end)
  -- Wait for the first main round, so a Linux host never runs nettop.
  local nettop = network and rates ~= nil and not rates.linux and not where
  if nettop or ui.observed(page, "network") then
    observe("network", metrics_pid or "all", nettop, sampler.once_network, read_network, function(found, result)
      sampler.once_network = nil
      -- The last rates stay up, with the reason that they are old.
      sampler.network_problem = result.error and "Per-process network is not updating: " .. result.error
      if not result.error then
        sampler.took.network = found.took
        ingest_net(parse_nettop(found.text), found.at)
      end
      follow_samples()
      sampler.news()
    end)
  end
end

-- Sample for a page. news runs whenever a round, the machine or the pause changed.
local function start_samples(page, news)
  sampler.page, sampler.news = page, news
  local function place(where)
    set_place(remote(where))
    follow_samples()
    news()
  end
  if not follows then return place(nil) end
  if metrics_pid then
    -- A details pane looks until it knows, and then stays on that machine.
    page:observe("place", { key = { "activity", "place", work_block }, every = 2, keep = 0, pulse = false,
      fetch = function(exec)
        local where = ui.host.where({ exec = exec, block = rex.block }, work_block, nil, { discover = false })
        if ui.host.known(where) then return where end
        local _, reason = ui.host.command(where, { "true" })
        return nil, reason or "The host of the work pane is not known"
      end }, function(where, result)
        if result.error then
          sampler.problem = result.error
          return news()
        end
        page:unobserve("place")
        sampler.problem = nil
        place(where)
      end)
    return news()
  end
  -- The other tabs start from the same answer.
  ui.host.follow(page, { rex = rex, block = work_block, interval = 2, idle_every = 10,
    hidden_every = 10, idle_after = 15, on_change = function(self) place(self.where) end })
  if page.where.kind ~= "pending" then return place(page.where) end
  news()
end

local function toggle_sampling()
  sampler.paused = not sampler.paused
  shared.prefs:set("sampling", not sampler.paused)
  follow_samples()
  sampler.news()
end

local function ranked(by)
  local rows = {}
  for _, p in ipairs(rates and rates.processes or {}) do rows[#rows + 1] = p end
  table.sort(rows, function(a, b)
    if a[by] == b[by] then return a.pid < b.pid end
    return a[by] > b[by]
  end)
  return rows
end

local function span_text(n) return ("last ~%.0fs"):format((rates and rates.interval or interval) * n) end

-- Shared widgets ----------------------------------------------------------

local function plot(series, opts)
  opts = opts or {}
  opts.series = series
  -- Fresh histories span the whole plot instead of a sliver at the right edge.
  if opts.stretch == nil then opts.stretch = true end
  return ui.plot(opts)
end

local function faint(text) return { { text, "muted" } } end
-- What stands in for a reading before the first sample, or when none can be had.
local function unread() return sampler.problem and "No readings" or "Measuring…" end

-- Pages -------------------------------------------------------------------

local app, tabs, switch, open_process
local pages, page_index = {}, {}
local function active_tab(strip)
  local item = strip.items[strip.index or 1]
  return item and item.id
end
tabs = ui.tabs{ focusable = false, items = {},
  divider_badge = function(available)
    local badge = tab_badges[active_tab(tabs)]
    return badge and badge(available)
  end,
}
tabs.options = function(strip) return tab_options[active_tab(strip)] end

-- The dashboard tabs measure the machine Activity runs on. Name it, and say so
-- when the work pane is on another machine.
-- The dashboard tabs sample the work pane's machine. Over SSH lead with its
-- host badge; on this machine name it from the sampler.
local function machine_badge(available)
  local where = sampler.where
  if where then
    local badge = ui.host.badge(where, available, rex.args.icons ~= false)
    if badge and ui.measure(badge) > 0 then return badge end
    return { { ui.host.label(where, available) or where.label or "Remote", "accent" } }
  end
  local name = rates and rates.host and rates.host ~= "" and rates.host or "This machine"
  local badge = ui.host and ui.host.badge(ui.host.here(), available, rex.args.icons ~= false, name)
  if badge and ui.measure(badge) > 0 then return badge end
  if ui.measure({ { name } }) <= available then return { { name, "accent" } } end
end
for _, id in ipairs({ "overview", "cpu", "memory", "network", "cycles", "events", "wall" }) do
  tab_badges[id] = machine_badge
end
local tab_items = {
  { id = "overview", label = "&Overview", short = "Ovw" },
  { id = "processes", label = "P&rocesses", short = "Procs" }, { id = "ports", label = "&Ports" },
  { id = "cpu", label = "&CPU" }, { id = "memory", label = "&Memory", short = "Mem" },
  { id = "network", label = "&Network", short = "Net" }, { id = "cycles", label = "C&ycles", short = "Cyc" },
  { id = "events", label = "&Events", short = "Ev" }, { id = "wall", label = "&Wall" },
}
local active
local function list_tabs()
  for i = #pages, 1, -1 do tabs.items[i], page_index[pages[i]], pages[i] = nil, nil, nil end
  for _, item in ipairs(tab_items) do
    local linux = shared.system == "Linux" and item.id ~= "cycles"
    if shared.system == "Darwin" or linux or item.id == "processes" or item.id == "ports" then
      tabs.items[#tabs.items + 1] = item
      pages[#pages + 1] = item.id
      page_index[item.id] = #pages
    end
  end
  active = active or pages[1]
  tabs.index = page_index[active]
end

local header = ui.status{
  left = function()
    if not rates then return { { "Terminal Activity", "title" } } end
    local m = rates.memory
    return { { "Terminal Activity", "title" }, { "  " .. dotted(rates.cpu_model, rates.logical_cpus .. " cores", size_text(m.total, 1024),
      "up " .. uptime_text(rates.uptime)), "muted" } }
  end,
  right = function()
    if sampler.paused then return { { "paused", "warning" } } end
    if sampler.problem then return { { rates and "not updating" or "no readings", "warning" } } end
    if not rates or rates.interval == 0 then return { { "measuring", "muted" } } end
    return { { G.running:pad(), "success" }, { "live", "muted" } }
  end,
}

-- Overview cards
local function sample_chips()
  local chips = {}
  -- Linux reports every core, so show the cores side by side instead of history.
  if rates and rates.linux and rates.cores and #rates.cores > 0 then
    for i, u in ipairs(rates.cores) do
      chips[i] = { label = ("%d"):format(math.floor(u * 100 + 0.5)), fill = u < 0.08 and fills.dim or u >= 0.5 and fills.coral or fills.cream }
    end
    return chips
  end
  for i = math.max(1, #hist.samples - 39), #hist.samples do
    local u = hist.samples[i]
    local fill = u < 0.08 and fills.dim or u >= 0.5 and fills.coral or fills.cream
    chips[#chips + 1] = { label = ("%d"):format(math.floor(u * 100 + 0.5)), fill = fill }
  end
  return chips
end

local cpu_chips = ui.chip_grid{ chip_width = 5, center = false }
-- Newest samples last, keeping only as many as fit.
function cpu_chips.chips(self, w, h)
  local all = sample_chips()
  local keep = self:layout(w, #all) * h
  local chips = {}
  for i = math.max(1, #all - keep + 1), #all do chips[#chips + 1] = all[i] end
  return chips
end
local function memory_chips(self, w, h)
  if not rates then return {} end
  local m = rates.memory
  local parts = { fills.coral, fills.maroon, fills.salmon, fills.cream, fills.dim }
  local chips = {}
  -- Forty slices of RAM, or as many as the card can show.
  local capacity = self:layout(w, 40) * h
  for i, part in ipairs(ui.proportion({ m.app, m.wired, m.compressed, m.cached, m.free }, math.max(1, math.min(40, capacity)))) do
    chips[i] = { fill = parts[part] }
  end
  return chips
end

local mem_chips = ui.chip_grid{ chips = memory_chips, chip_width = 2 }
local memory_legend = {
  { "app", fills.coral }, { "wired", fills.maroon }, { "compressed", fills.salmon },
  { "cached", fills.cream }, { "free", fills.dim },
}

local function card(title, right, body, page)
  local function press()
    if page_index[page] then switch(page_index[page]) end
  end
  return ui.card{ title = title, right = right, body = body, on_press = page and press }
end

local cpu_card_mac = card(function() return "CPU  " .. percent_text(rates and rates.cpu) end, nil, ui.column{
  cpu_chips,
  ui.rows(function()
    if not rates then return { faint(unread()) } end
    local unit = rates.linux and rates.cores and #rates.cores > 0 and "core" or "sample"
    return { faint(dotted(("one chip per %s"):format(unit), ("load %.1f"):format(rates.load[1]))) }
  end, { height = 1 }),
}, "cpu")
-- Linux shows every core, so the history moves into a plot below the chips.
local cpu_card_linux = card(function() return "CPU  " .. percent_text(rates and rates.cpu) end, nil, ui.column{
  cpu_chips,
  plot(function() return { { values = hist.cpu, style = "red", fill = true }, { values = hist.sys, style = "yellow" } } end, { ceiling = 1 }),
  ui.rows(function()
    if not rates then return { faint(unread()) } end
    return { faint(dotted("one chip per core", ("load %.1f"):format(rates.load[1]), "red busy, yellow system")) }
  end, { height = 1 }),
}, "cpu")

local mem_card = card(function()
  return "Memory  " .. (rates and size_text(rates.memory.used, 1024) .. " used" or "")
end, nil, ui.column{
  mem_chips,
  ui.rows(function(w)
    if not rates then return {} end
    -- Linux has no wired or compressed memory.
    local items = rates.linux and { memory_legend[1], memory_legend[4], memory_legend[5] } or memory_legend
    local legend = ui.legend(items)
    if ui.measure(legend) <= w then
      return { legend, faint("swap " .. size_text(rates.memory.swap_used, 1024)) }
    end
    local half = math.ceil(#items / 2)
    local second = ui.legend({ unpack(items, half + 1, #items) })
    second[#second + 1] = { "  swap " .. size_text(rates.memory.swap_used, 1024), "muted" }
    return { ui.legend({ unpack(items, 1, half) }), second }
  end, { height = 2 }),
}, "memory")

local function throughput()
  if not rates then return {} end
  return { { G.arrow_down + size_text(rates.rx) .. "/s", "accent" }, { "   " .. (G.arrow_up + size_text(rates.tx)) .. "/s", "danger" } }
end

local net_card = card("Network", nil, ui.column{
  ui.rows(function() return { throughput() } end, { height = 1 }),
  plot(function() return { { values = hist.rx, style = "cyan", fill = true }, { values = hist.tx, style = "red", fill = true } } end),
  ui.rows(function()
    if not network then return { faint("Process network disabled") } end
    if rates and not rates.nettop and not rates.linux then return { faint("Waiting for nettop") } end
    local top = rates and rates.interfaces[1]
    if not top then return { faint("No interface traffic") } end
    return { faint(top.name .. "  " .. (G.arrow_down + size_text(top["in"])) .. "/s  " .. (G.arrow_up + size_text(top.out)) .. "/s") }
  end, { height = 1 }),
}, "network")

local cyc_card = card("Cycles", nil, ui.column{
  ui.rows(function()
    if not rates then return {} end
    return { { { count_text(rates.cycles) .. " cycles/s", "danger" }, { ("   IPC %.2f"):format(rates.ipc), "text" } } }
  end, { height = 1 }),
  plot(function() return { { values = hist.cycles, style = "red", fill = true } } end),
  ui.rows(function()
    if not rates then return {} end
    return { faint(dotted("page-ins " .. count_text(rates.pageins) .. "/s", span_text(#hist.cycles))) }
  end, { height = 1 }),
}, "cycles")

-- Linux has no cycle counters to read; the fourth card shows the root disk instead.
local function root_fraction()
  local d = rates and rates.disk_root
  return d and d.total > 0 and d.used / d.total or 0
end
local disk_card = card(function()
  return "Disk  " .. (rates and rates.disk_root and percent_text(root_fraction()) .. " used" or "")
end, nil, ui.column{
  ui.rows(function(w)
    local d = rates and rates.disk_root
    if not d then return { faint(rates and "No root filesystem reading" or unread()) } end
    return { ui.gauge_spans(w, root_fraction(), { label = "/", value = size_text(d.total - d.used, 1024) .. " free",
      ramp = true, brackets = w >= 24 }) }
  end, { height = 1 }),
  plot(function() return { { values = hist.disk_read, style = "cyan", fill = true }, { values = hist.disk_write, style = "magenta" } } end),
  ui.rows(function()
    if not rates then return {} end
    return { { { "read " .. size_text(rates.disk_read) .. "/s", "accent" }, { gap() .. "write " .. size_text(rates.disk_write) .. "/s", "special" } } }
  end, { height = 1 }),
})
local wide_cards = ui.row{ gap = 1, cpu_card_mac, mem_card, net_card, cyc_card }
local cards_loader = ui.loader{}
local grid_cards = ui.column{ ui.row{ gap = 1, cpu_card_mac, mem_card }, ui.row{ gap = 1, net_card, cyc_card } }

-- Narrow and short panes: one gauge per resource, filled with eased meters.
local function gauge(label, fraction, detail)
  return ui.gauge{ height = 1, label = label, label_width = 4, value_width = 9, ramp = true, animate = true,
    value = function() return rates and math.max(0, math.min(1, fraction() or 0)) or 0 end,
    detail = function() return rates and detail() or "" end }
end
local cpu_gauge = gauge("CPU", function() return rates.cpu end, function() return percent_text(rates.cpu) end)
local mem_gauge = gauge("Mem", function() return rates.memory.used / math.max(1, rates.memory.total) end,
  function() return size_text(rates.memory.used, 1024) end)
local swap_gauge = gauge("Swap", function() return rates.memory.swap_used / math.max(1, rates.memory.swap_total) end,
  function() return size_text(rates.memory.swap_used, 1024) end)
local load_gauge = gauge("Load", function() return rates.load[1] / math.max(1, rates.logical_cpus or 1) end,
  function() return ("%.1f"):format(rates.load[1]) end)
local disk_gauge = gauge("Disk", root_fraction, function() return percent_text(root_fraction()) end)
disk_gauge.hidden = function() return not (rates and rates.disk_root) end
local net_line = ui.rows(function()
  if not rates then return {} end
  return { { { "Net  ", "muted" }, unpack(throughput()) } }
end, { height = 1 })
local cpu_plot = plot(function() return { { values = hist.cpu, style = "red", fill = true } } end, { ceiling = 1 })
local plot_caption = ui.rows(function()
  return { { { "CPU history", "muted" }, { "  100% ceiling" .. gap() .. span_text(#hist.cpu), "faint" } } }
end, { height = 1 })
local narrow_cards = ui.column{ cpu_gauge, mem_gauge, swap_gauge, load_gauge, disk_gauge, net_line, plot_caption, cpu_plot }
local short_cards = ui.row{ gap = 2, height = 1, cpu_gauge, mem_gauge, load_gauge, disk_gauge }

-- Overview layout by pane size: narrow (< 60 cols) stacks gauges, short (< 16 rows)
-- keeps one row of gauges above the processes, otherwise cards in a grid or a row.
local function overview_mode(w, h)
  if h < 16 then return "short" end
  if w < 60 then return "narrow" end
  return w >= 105 and "wide" or "grid"
end

-- Processes
-- Follow the top-ranked process until the user picks one; Home resumes following.
local pinned = false
local sort_names = { cpu = "CPU", footprint = "memory", cycles = "cycles", ipc = "IPC", net = "network", pid = "PID" }
local function none(selected) return { { "–", selected and "selected_muted" or "muted" } } end
local procs = ui.table{
  items = {}, wheel_select = true,
  id_of = function(p) return tostring(p.pid) end,
  search_text = function(p) return p.name .. " " .. p.pid end,
  empty = { text = "Waiting for the first sample", short = "Measuring" }, center_empty = true,
  columns = {
    { title = "Process", key = "name", min = 10, weight = 1, format = process_name,
      style = function(_, _, selected) return selected and "selected" or "bright" end },
    -- Numbers take their widest value; the names and commands share the rest.
    { title = "PID", key = "pid", fit = 8, align = "right", sort_key = "pid",
      style = function(_, _, selected) return selected and "selected_muted" or "muted" end },
    { title = "CPU %", key = "cpu", fit = 7, align = "right", sort_key = "cpu",
      format = function(v) return ("%.1f"):format(v) end,
      style = function(_, v, selected) return v >= 50 and "danger" or v >= 5 and (selected and "selected" or "text") or "muted" end },
    { title = "Memory", key = "footprint", fit = 9, align = "right", sort_key = "footprint",
      format = function(v) return size_text(v, 1024) end },
    { title = "Cycles/s", key = "cycles", width = 9, align = "right", sort_key = "cycles", min_columns = 44,
      format = function(v, _, _, selected) if v <= 0 then return none(selected) end return count_text(v) end },
    { title = "IPC", key = "ipc", width = 5, align = "right", sort_key = "ipc", min_columns = 54,
      format = function(v, _, _, selected) if v <= 0 then return none(selected) end return ("%.2f"):format(v) end },
    { title = "Net/s", key = "net", width = 19, align = "right", sort_key = "net", min_columns = 76,
      format = function(_, p, _, selected)
        if not p.has_net or p.net <= 0 then return none(selected) end
        return { { (G.arrow_down + size_text(p.net_in)) .. "  " .. (G.arrow_up + size_text(p.net_out)), "accent" } }
      end },
    { title = "User", key = "user", fit = 12, sort_key = "user", min_columns = 120,
      format = function(v, _, _, selected) if not v then return none(selected) end return v end },
    { title = "Command", key = "args", min = 20, weight = 4, sortable = false, min_columns = 140,
      format = function(v, _, _, selected) if not v then return none(selected) end return v end,
      style = function(_, _, selected) return selected and "selected_muted" or "muted" end },
  },
  on_open = function(_, p) open_process(p.pid, p.name) end,
}
-- Metrics sort largest first on the first click; a second click reverses.
local table_sort = procs.sort
function procs:sort(i, desc)
  if desc == nil and self.sorted ~= i then desc = i ~= 1 end
  return table_sort(self, i, desc)
end
local cpu_column = 1

local procs_title = ui.section{
  title = "Processes",
  detail = function()
    local col = procs.columns[procs.sorted or cpu_column]
    local current = procs:current()
    local state = pinned and current and (("Pinned " .. current.pid) + G.sep + "Resume") or "Following top"
    return (state + G.sep + tostring(#procs.rows)) .. gap() .. "by " .. (sort_names[col.sort_key] or col.title:lower())
  end,
}

local no_connections = {
  text = network and "No established connections visible" or "Connections disabled", short = "None",
}
local conns = ui.list{
  items = {}, wheel_select = true, center_empty = true,
  empty = no_connections,
  format = function(c)
    -- Another user's socket has no visible owner without root: a muted dash.
    return { label = c.process or "—", style = not c.process and "muted" or nil,
      detail = c["local"] .. "  " .. G.arrow_right .. "  " .. c.remote .. "   " .. c.protocol, icon = ui.program_kind(c.process) and ui.identity_glyph(c.process, rex.args.icons) or tostring(G.running),
      icon_style = c.process and "success" or "muted" }
  end,
  id_of = function(c) return c.pid .. " " .. c["local"] .. " " .. c.remote end,
  on_open = function(_, c) if c.pid > 0 then open_process(c.pid, c.process) end end,
}
local conns_title = ui.section{
  title = "Connections",
  detail = function()
    if not rates then return end
    local hidden = 0
    for _, c in ipairs(conns.items or {}) do if not c.process then hidden = hidden + 1 end end
    local text = dotted(("%d established"):format(rates.established), ("%d listening"):format(rates.listening))
    if hidden > 0 then text = text .. gap() .. ("%d owners hidden (needs root)"):format(hidden) end
    return text
  end,
}

local overview = ui.column{ tabs, header, wide_cards, procs_title, procs, conns_title, conns }

-- The first five ranks are visible together. Keep the chosen PID as the
-- ranking changes, and follow the leader until the user moves in the list.
local function leaders(by, render)
  local view = ui.list{
    height = 5, wheel_select = true, empty = unread(),
    id_of = function(p) return tostring(p.pid) end,
    format = function(p)
      local value = render(p)
      return { label = process_name(p.name),
        detail = { ("PID %d  "):format(p.pid), { value, width = math.max(9, ui.width(value)), align = "right" } } }
    end,
    on_open = function(_, p) open_process(p.pid, p.name) end,
  }
  function view:refresh()
    self.empty = unread()
    self:set_items(ranked(by))
    if not self.pinned then self:select(1) end
  end
  return view
end
local rankings = {
  cpu = leaders("cpu", function(p) return ("%.1f%%"):format(p.cpu) end),
  memory = leaders("footprint", function(p) return size_text(p.footprint, 1024) end),
}

local cpu_page = ui.column{
  tabs,
  ui.stats_card("CPU", function()
    if not rates then return { faint(unread()) } end
    return {
      { { "Busy " .. percent_text(rates.cpu), "title" }, { "   user " .. percent_text(rates.user), "danger" },
        { "   system " .. percent_text(rates.sys), "warning" } },
      dotted(("Load %.2f  %.2f  %.2f"):format(rates.load[1], rates.load[2], rates.load[3]), ("%d cores"):format(rates.logical_cpus)),
      faint(dotted(("%d processes"):format(rates.tasks), ("%d running"):format(rates.running), ("%d threads"):format(rates.threads))),
    }
  end, 5),
  ui.chart_card("CPU activity", function()
    return { { values = hist.cpu, style = "red", fill = true }, { values = hist.sys, style = "yellow" } }
  end, function(_, n) return ("red busy" + G.sep + "yellow system") .. gap() .. "0–100%" .. gap() .. span_text(n) end, { ceiling = 1 }),
  ui.section{ title = "Busiest processes" }, rankings.cpu,
  ui.label{ text = "System-wide CPU. macOS reports per-core load only to native code.", style = "muted",
    hidden = function() return rates and rates.linux end },
}

local mem_page = ui.column{
  tabs,
  ui.stats_card("Breakdown", function(w)
    if not rates then return { faint(unread()) } end
    local m = rates.memory
    local strip = {}
    local parts = { fills.coral, fills.maroon, fills.salmon, fills.cream, fills.dim }
    for _, part in ipairs(ui.proportion({ m.app, m.wired, m.compressed, m.cached, m.free }, math.max(1, w))) do
      strip[#strip + 1] = { "█", { fg = parts[part] } }
    end
    return {
      strip,
      { { G.square:pad(), { fg = fills.coral } }, { "app " .. size_text(m.app, 1024) }, { "   " .. G.square:pad(), { fg = fills.maroon } },
        { "wired " .. size_text(m.wired, 1024) }, { "   " .. G.square:pad(), { fg = fills.salmon } }, { "compressed " .. size_text(m.compressed, 1024) } },
      { { G.square:pad(), { fg = fills.cream } }, { "cached " .. size_text(m.cached, 1024) }, { "   " .. G.square:pad(), { fg = fills.dim } },
        { "free " .. size_text(m.free, 1024) }, { "   swap " .. size_text(m.swap_used, 1024) .. " of " .. size_text(m.swap_total, 1024), "muted" } },
    }
  end, 5),
  ui.chart_card("Page-ins / second", function() return { { values = hist.pageins, style = "red", fill = true } } end,
    function(peak, n) return dotted(span_text(n), "auto scale from 0", "peak " .. count_text(peak)) end),
  ui.section{ title = "Largest processes" }, rankings.memory,
}

local net_page = ui.column{
  tabs,
  ui.stats_card("Throughput", function()
    if not rates then return { faint(unread()) } end
    return {
      { { "Download " .. size_text(rates.rx) .. "/s", "accent" }, { gap(), "muted" }, { "upload " .. size_text(rates.tx) .. "/s", "danger" } },
      sampler.network_problem and { { "Per-process network is not updating", "warning" } }
        or faint(not network and "Per-process network and connections disabled"
        or rates.nettop and "Per-process network from nettop" or "Per-process network unavailable"),
    }
  end, 4),
  ui.row{ gap = 1,
    ui.chart_card("Download / second", function() return { { values = hist.rx, style = "cyan", fill = true } } end,
      function(peak, n) return dotted(span_text(n), "peak " .. size_text(peak) .. "/s") end),
    ui.chart_card("Upload / second", function() return { { values = hist.tx, style = "red", fill = true } } end,
      function(peak, n) return dotted(span_text(n), "peak " .. size_text(peak) .. "/s") end),
  },
  ui.stats_card("Interfaces", function()
    local lines = {}
    for _, i in ipairs(rates and rates.interfaces or {}) do
      lines[#lines + 1] = { { i.name, "bright" }, { "  " .. (G.arrow_down + size_text(i["in"])) .. "/s  " .. (G.arrow_up + size_text(i.out)) .. "/s", "muted" } }
    end
    if #lines == 0 then lines[1] = faint(rates and "No active interface traffic" or unread()) end
    return lines
  end, 6),
}

local cycles_page = ui.column{
  tabs,
  ui.stats_card("Current", function()
    if not rates then return { faint(unread()) } end
    return {
      { { count_text(rates.cycles) .. " cycles/s", "danger" }, { gap() .. dotted(("IPC %.2f"):format(rates.ipc), ("%s instructions/s"):format(count_text(rates.instructions))) } },
      { { "Disk read " .. size_text(rates.disk_read) .. "/s", "accent" }, { gap() .. "write " .. size_text(rates.disk_write) .. "/s", "special" } },
      faint("Summed from readable process counters"),
    }
  end, 5),
  ui.chart_card("Cycles / second", function() return { { values = hist.cycles, style = "red", fill = true } } end,
    function(peak, n) return dotted(span_text(n), "peak " .. count_text(peak)) end),
  ui.row{ gap = 1,
    ui.chart_card("Instructions per cycle", function() return { { values = hist.ipc, style = "cyan", fill = true } } end,
      function(peak, n) return dotted(span_text(n), "peak " .. ("%.2f"):format(peak)) end),
    ui.chart_card("Disk / second", function()
      return { { values = hist.disk_read, style = "cyan", fill = true }, { values = hist.disk_write, style = "magenta" } }
    end, function(_, n) return ("cyan read" + G.sep + "magenta write") .. gap() .. span_text(n) end),
  },
}

local no_events = { text = dotted("No threshold crossings yet", "CPU " .. G.gte .. "80%", "network " .. G.gte .. "10 MB/s", "swap growth >64 MB"),
  short = "No events yet" }
local event_list = ui.list{
  items = {}, center_empty = true, empty = { text = "Waiting for the first sample", short = "Measuring" },
  format = function(e)
    local ago = rates and math.max(0, rates.at - e.at) or 0
    return { label = e.label or e.description, detail = dotted(("%.0fs ago"):format(ago), e.clock), icon = tostring(G.lane_open),
      icon_style = e.pid > 0 and "danger" or "warning" }
  end,
  id_of = function(e) return e.at .. e.description end,
  on_open = function(_, e) if e.pid > 0 then open_process(e.pid, e.name) end end,
}
local events_page = ui.column{
  tabs,
  ui.status{ left = { { "Activity events", "title" }, { gap() .. "Enter opens the process involved", "muted" } } },
  event_list,
  ui.rows(function() return { faint(dotted("CPU " .. G.gte .. "80%", "network " .. G.gte .. "10 MB/s", "swap growth >64 MB")) } end, { height = 1 }),
}

-- Wall --------------------------------------------------------------------

local wall_state = { focus = 0, legend = shared.prefs:get("wall_legend", true) }
local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local ln10 = math.log(10)
local function short_name(name)
  local s = name:match("^[^ (]+") or name
  return s:sub(1, 10)
end

local function wall_labels()
  local out, seen = {}, {}
  for i, p in ipairs(ranked("cpu")) do
    if i > 40 then break end
    local name = process_name(short_name(p.name))
    if name ~= "" and not seen[name] then
      seen[name] = true
      out[#out + 1] = name
      if #out <= 16 then out[#out + 1] = name end
    end
  end
  local ports = {}
  for _, c in ipairs(rates.connections) do
    local port = c.state == "ESTABLISHED" and c.remote:match(":(%d+)$")
    if port and not ports[port] and #out < 80 then
      ports[port] = true
      out[#out + 1] = ":" .. port
    end
  end
  for _, text in ipairs({
    percent_text(rates.cpu), "usr " .. percent_text(rates.user), "sys " .. percent_text(rates.sys),
    G.arrow_down .. size_text(rates.rx), G.arrow_up .. size_text(rates.tx), count_text(rates.cycles) .. " cyc", ("IPC %.2f"):format(rates.ipc),
    tostring(G.arrow_down), tostring(G.arrow_up), tostring(G.arrow_right), tostring(G.bullet), tostring(G.infinity), tostring(G.plusminus),
    tostring(G.gte), tostring(G.cross), tostring(G.divide), "%",
  }) do out[#out + 1] = text end
  return out
end

local function wall_data()
  if not rates then return end
  local st = wall_state
  if st.labels_at ~= rates.at then st.labels, st.labels_at = wall_labels(), rates.at end
  local m, total = rates.memory, math.max(1, rates.memory.total)
  local net = clamp(math.log(1 + rates.rx + rates.tx) / (7 * ln10), 0, 1)
  local cycles = clamp(math.log(1 + rates.cycles) / (10.5 * ln10), 0, 1)
  local churn = clamp(rates.pageins / 200 + rates.faults / 40000 + (rates.disk_read + rates.disk_write) / 20e6, 0, 1)
  local load = clamp(rates.load[1] / math.max(1, rates.logical_cpus), 0, 1.5)
  local targets = {
    0.25 + 0.9 * rates.cpu, 0.04 + 0.9 * net, 0.30 + 0.8 * m.cached / total,
    0.04 + 2 * (m.wired + (m.swap_used or 0)) / total, 0.04 + 2 * m.compressed / total, 0.2 + 2 * m.free / total,
  }
  if st.focus == 1 then targets[1] = targets[1] * 4 end
  if st.focus == 2 then for i = 3, 5 do targets[i] = targets[i] * 3 end end
  if st.focus == 3 then targets[2] = targets[2] * 6 end
  return {
    seed = table.concat({ rates.cpu_model, rates.memory.total, rates.logical_cpus, rates.boot_time }, "/"),
    revision = rates.at, labels = st.labels, weights = targets, speed = cycles,
    detail = clamp(rates.ipc / 2, 0, 1), intensity = 0.9 * rates.cpu + 0.2 * math.min(load, 1), churn = churn,
  }
end

local wall = ui.chip_wall{
  colors = { fills.coral, fills.cyan, fills.cream, fills.maroon, fills.salmon, fills.dim },
  data = wall_data, pause = function() return sampler.paused end, empty = "Measuring…",
}

local focus_names = { [0] = "all", "CPU", "memory", "network" }
local wall_legend = ui.rows(function()
  return {
    { { "focus: " .. focus_names[wall_state.focus], "accent" }, { gap(), "muted" },
      unpack(ui.legend({ { "CPU", fills.coral }, { "network", fills.cyan }, { "cache", fills.cream },
        { "wired", fills.maroon }, { "compressed", fills.salmon } }, "muted")) },
  }
end, { height = 1 })
wall_legend.hidden = function() return not wall_state.legend end
local wall_summary = ui.status{
  left = function()
    if not rates then return {} end
    return faint(("CPU %s   %s/s  %s/s   %s cycles/s   IPC %.2f"):format(
      percent_text(rates.cpu), G.arrow_down + size_text(rates.rx), G.arrow_up + size_text(rates.tx), count_text(rates.cycles), rates.ipc))
  end,
  right = function() return sampler.paused and { { "paused", "warning" } } or {} end,
}
local wall_page = ui.column{ tabs, wall, wall_legend, wall_summary }

local bodies = { overview = overview, cpu = cpu_page, memory = mem_page, network = net_page,
  cycles = cycles_page, events = events_page, wall = wall_page }
local tools = {}
local function current_app() return tools[active] or app end

-- Process detail ----------------------------------------------------------

local function find_process(pid)
  for _, p in ipairs(rates and rates.processes or {}) do
    if p.pid == pid then return p end
  end
end

local keys = {
  F5 = "pause", F6 = "wall_reroll", F7 = "wall_legend", F8 = "wall_focus",
  ["\6"] = "wall_focus", ["[102;5u"] = "wall_focus",
  ["\12"] = "wall_legend", ["[108;5u"] = "wall_legend",
  ["\14"] = "wall_reroll", ["[110;5u"] = "wall_reroll",
  ["\20"] = "sort_next", ["[116;5u"] = "sort_next",
  ["\2"] = "sort_reverse", ["[98;5u"] = "sort_reverse",
}

function open_process(pid, name)
  if pid <= 0 then return end
  local options = { detail_pid = pid, interval = interval, network = network, source_block = work_block,
    icons = rex.args.icons, host_id = sampler.where_id }
  local h = process_history[tostring(pid)]
  if h then
    local traffic = {}
    for i, value in ipairs(h.network) do traffic[i] = value == value and value or false end
    options.history = { cpu = h.cpu, memory = h.memory, network = traffic }
  end
  local result, err = open_process_pane(pid, options, name)
  if not result then app.edit_notice = err or "Cannot open process details"
  elseif app.focus == procs then pinned = true end
end

local function pause_hint()
  return { "F5", "Sampling", "warning", checked = not sampler.paused, action = "pause" }
end

-- The queries of a page that samples are read again already.
local function refresh_sample(_, reason)
  if reason ~= "manual" then return end
  sampler.asked = true
  if sampler.paused then
    sampler.once, sampler.once_network = true, true
    follow_samples()
    -- A key press reads at once, also during the rest after a failure.
    ui.refetch(sampler.page)
  end
end

local function process_metrics(pid)
  local function history(key)
    return function()
      local h = process_history[tostring(pid)]
      return { { values = h and h[key] or {}, style = key == "cpu" and "red" or key == "memory" and "green" or "magenta", fill = true } }
    end
  end
  local function connections()
    local lines = {}
    for _, c in ipairs(rates and rates.connections or {}) do
      if c.pid == pid and c.remote ~= "" then
        lines[#lines + 1] = { { c["local"] + G.arrow_right + c.remote, "text" }, { "  " .. c.state:lower(), "muted" } }
      end
    end
    if #lines == 0 then lines[1] = faint(network and "No visible remote connections" or "Connections disabled") end
    return lines
  end
  local scale = function(format)
    return function(peak, n, current)
      if not current or current ~= current then
        return sampler.network_problem and "Not updating" or "Measuring…"
      end
      return dotted(format(current), "peak " .. format(peak), span_text(n))
    end
  end
  local traffic = ui.chart_card("Network/s", history("network"), scale(function(v) return size_text(v) .. "/s" end))
  return {
    charts = ui.row{ height = 6, gap = 1,
      ui.chart_card("CPU %", history("cpu"), scale(function(v) return ("%.1f%%"):format(v) end), { min_ceiling = 1 }),
      ui.chart_card("Memory", history("memory"), scale(function(v) return size_text(v, 1024) end)),
      traffic,
    },
    snapshot = function()
      local p = find_process(pid)
      traffic.hidden = not (p and p.has_net)
      return rates, p
    end,
    -- The machine of the process, or nil while it is being looked up.
    place = function() return sampler.where_id and (sampler.where or ui.host.here()) or nil end,
    host_changed = function() return sampler.host_changed end,
    connections = connections, size = size_text, count = count_text,
    follow = start_samples, refresh = refresh_sample, toggle = toggle_sampling,
    pause_hint = pause_hint, paused = function() return sampler.paused end,
    problem = function() return sampler.problem or sampler.network_problem end,
  }
end

if metrics_pid then
  shared.metrics = process_metrics(metrics_pid)
  return load_tab("processes"):run({ id = "process-details", app = "rex-activity" })
end

-- Application -------------------------------------------------------------

local function navigate(key, y, x)
  if key == "tab" or key == "backtab" or (key == "click" and y <= tabs.height) then
    tabs:handle(key, y, x)
    return true
  end
  return false
end

local help
-- Take over what depends on the system. The tab in use stays.
local function fit_system()
  list_tabs()
  local linux = shared.system == "Linux"
  if linux then
    wide_cards[1], wide_cards[4] = cpu_card_linux, disk_card
    grid_cards[1][1], grid_cards[2][2] = cpu_card_linux, disk_card
    -- No per-process cycle counters or nettop there; keep only columns with data.
    for i = #procs.columns, 1, -1 do
      local key = procs.columns[i].sort_key
      if key == "cycles" or key == "ipc" or key == "net" then table.remove(procs.columns, i) end
    end
  end
  -- Default to CPU, wherever the platform's columns put it.
  for i, column in ipairs(procs.columns) do if column.sort_key == "cpu" then cpu_column = i end end
  procs:sort(cpu_column, true)
  for _, entry in ipairs(linux and help.linux or shared.system == "Darwin" and help.mac or {}) do
    help[#help + 1] = entry
  end
end

-- The tabs of every system work meanwhile. The others follow the answer.
local function ask_system(page)
  if shared.system then return end
  page:observe("system", { key = { "activity", "system" }, fetch = function(exec)
    local result, err = exec({ "uname", "-s" }, { timeout = 5 })
    local name = result and result.ok and result.stdout:match("%S+")
    if name then return name end
    return nil, failure(result, err)
  end }, function(name)
    if not name then return end
    page:unobserve("system")
    if shared.system then return end
    shared.system = name
    fit_system()
  end)
end

function switch(index)
  local previous = current_app()
  previous:end_source()
  previous.grab, previous.edit_notice = nil, nil

  tabs.index, active = index, pages[index]
  if bodies[active] then
    app.body = bodies[active]
    app.focus = active == "overview" and procs or active == "events" and event_list or rankings[active]
    if rankings[active] then rankings[active]:refresh() end
  elseif not tools[active] then
    local page = load_tab(active, tabs, navigate)
    -- The dashboard samples only while one of its tabs is on screen, so the
    -- Processes and Ports tabs cost only their own refresh.
    tools[active] = page
    ask_system(page)
  end
end
tabs.on_change = function(_, _, index) switch(index) end

local function refresh_views()
  if rankings[active] then rankings[active]:refresh() end
  local waiting = sampler.problem and { text = "No readings", short = "None" }
    or { text = "Waiting for the first sample", short = "Measuring" }
  conns.empty = rates and no_connections or waiting
  event_list.empty = rates and no_events or waiting
  wall.empty = unread()
  if not rates then
    event_list:set_items({})
    -- No readings (a remote host down or refusing): no stale rows either.
    procs:set_items({})
    conns:set_items({})
    procs.empty = sampler.problem and { title = sampler.problem, short = "Unreachable", key = "Ctrl+R", hint = "Retry" }
      or waiting
    return
  end
  procs.empty = waiting
  procs:set_items(rates.processes)
  if not pinned then procs:select(1) end
  local open = {}
  for _, c in ipairs(rates.connections) do
    if c.state == "ESTABLISHED" and c.remote ~= "" then open[#open + 1] = c end
  end
  conns:set_items(open)
  local recent = {}
  for i = #events, 1, -1 do recent[#recent + 1] = events[i] end
  event_list:set_items(recent)
end

help = {
  title = "Terminal Activity",
  { section = "Pages" },
  { "Tab Shift+Tab", "Switch tabs" },
  { "Click", "Open a card or tab, or select a row", short = "Open or select" },
  { section = "Processes" },
  { G.arrow_up .. " " .. G.arrow_down, "Select a process. The list follows the busiest process until you move", short = "Select process" },
  { "Home", "Follow the busiest process again", short = "Follow busiest" },
  { "Enter", "Open live process details in a pane below", short = "Open details", alias = "Double-click" },
  { "Type", "Filter processes by name or PID", short = "Filter processes" },
  { "Ctrl+T", "Sort by the next column", short = "Next sort column" },
  { "Ctrl+B", "Reverse the sort" },
  { "Click heading", "Sort by that column, again to reverse", short = "Sort / reverse" },
  { "Ctrl+C", "Copy the selected PID", short = "Copy PID" },
  { section = "Wall" },
  { "F8", "Cycle through all, CPU, memory and network", short = "Cycle focus", alias = "Ctrl+F" },
  { "F7", "Show or hide the legend", short = "Toggle legend", alias = "Ctrl+L" },
  { "F6", "Generate a new wall pattern", short = "New pattern", alias = "Ctrl+N" },
  { section = "Pane" },
  { "F5", "Pause or resume sampling", short = "Toggle sampling" },
  { "Ctrl+R", "Sample now" },
  { "Ctrl+Space" + G.arrow_right + "A", "Toggle Activity" },
  { "Esc", "Clear the filter or close Activity", short = "Clear / close" },
  { section = "Reading" },
  { "Machine", "Overview, CPU, Memory, Network, Events and Wall measure the machine Activity runs on, named in the badge", short = "Monitored host" },
  linux = {
    { "CPU", "Busy share from /proc/stat, including steal time on virtual machines", short = "CPU usage" },
    { "Memory", "used, cached and free from /proc/meminfo", short = "Memory usage" },
    { "Events", "CPU crossing 80%, network crossing 10 MB/s and swap growing by 64 MB", short = "Event thresholds" },
  },
  mac = {
    { "CPU card", "One chip per sample, newest last. Coral is 50% or more, dim is under 8%.", short = "CPU history" },
    { "Cycles", "CPU cycles and instructions retired, summed over processes top can read", short = "CPU instructions" },
    { "Memory", "app, wired, compressed, cached and free, as Activity Monitor counts them", short = "Memory usage" },
    { "Events", "CPU crossing 80%, network crossing 10 MB/s and swap growing by 64 MB", short = "Event thresholds" },
  },
}

app = ui.app{
  body = overview,
  focus = procs,
  keys = keys,
  shortcuts = help,
  copy_label = "Copy PID",
  before_frame = function(self)
    self.footer_order = self:selection_value() and shared.footer_order or sampling_order
  end,
  search = function() if active == "overview" then return procs end end,
  selection_value = function(self)
    local item = self.focus and self.focus.current and self.focus:current()
    if item and item.pid and item.pid > 0 then return tostring(item.pid) end
  end,
  counter = function()
    if active == "overview" then return procs:counter() end
    if active == "events" then return event_list:counter() end
  end,
  message = function()
    if sampler.problem then return sampler.problem end
    if sampler.network_problem and (active == "overview" or active == "network") then return sampler.network_problem end
    local item = app.focus and app.focus.current and app.focus:current()
    if item and item.pid and item.pid <= 0 then return "No process" end
  end,
  fit_message = ui.fit_head,
  hints = function(self)
    local hints = { ui.views_hint }
    if active == "overview" or active == "events" or rankings[active] then
      if self:selection_value() then
        hints[#hints + 1] = { tostring(G.key_enter), "Inspect", action = "open" }
      end
      hints[#hints + 1] = ui.move_hint
      if active == "overview" and self.focus == procs then hints[#hints + 1] = { G.key_ctrl + "T", "Sort", "accent", menu_only = true } end
    elseif active == "wall" then
      hints[#hints + 1] = { "F7", "Legend", "accent", checked = wall_state.legend, action = "wall_legend" }
      hints[#hints + 1] = { "F8", "Focus " .. focus_names[wall_state.focus], "accent", action = "wall_focus" }
      hints[#hints + 1] = { "F6", "New pattern", "accent", menu_only = true }
    end
    hints[#hints + 1] = pause_hint()
    hints[#hints + 1] = ui.refresh_hint
    hints[#hints + 1] = ui.close_hint
    return hints
  end,
  on_refresh = refresh_sample,
  on_layout = function(self, w, h)
    if rankings[active] then
      local page = bodies[active]
      page[2].hidden = h < 12
      page[3].hidden = h < 16
      rankings[active].height = math.max(1, math.min(5, h - tabs.height - 1))
      return
    end
    if active ~= "overview" then return end
    -- Only wide panes read users and command lines, for the extra columns.
    sampler.wide = w >= 120
    local wide = w >= 105
    local room = h - 4
    local mode = overview_mode(w, h)
    if mode == "narrow" or mode == "short" then
      local cards = mode == "narrow" and narrow_cards or short_cards
      overview[3] = cards
      cards.hidden = false
      local fixed = 6 + (disk_gauge.hidden() and 0 or 1)
      cards.height = mode == "narrow" and fixed + clamp(room - fixed - 12, 3, 6) or 1
      cpu_plot.height = mode == "narrow" and cards.height - fixed or nil
      local show_conns = mode == "narrow" and self.height >= 48
      conns.hidden, conns_title.hidden = not show_conns, not show_conns
      header.hidden = h < 10
      procs.height = nil
      return
    end
    overview[3] = wide and wide_cards or grid_cards
    -- Tall panes give the plots more rows instead of leaving card bodies short.
    local card_height = wide and clamp(math.floor(room * 0.32), 6, 13) or clamp(math.floor(room * 0.4), 10, 14)
    -- Until the first sample lands, a still "Loading…" line holds the cards' place.
    if not rates then overview[3] = cards_loader end
    procs.loading = not rates and not sampler.problem
    -- Without readings and with a reason nothing is loading.
    if not rates and sampler.problem then card_height = 0 end
    overview[3].height = card_height
    overview[3].hidden = room < 12 or card_height == 0
    if not wide then
      grid_cards[1].height = math.floor(card_height / 2)
    end
    -- Allow for the divider and up to three footer rows at this pane height.
    local show_conns = self.height >= 40
    conns.hidden, conns_title.hidden = not show_conns, not show_conns
    header.hidden = h < 10
    -- Anchor Connections in the bottom quarter so a wrapping footer cannot move a row between clicks.
    local above_table = tabs.height + header.height + card_height + procs_title.height
    procs.height = show_conns and math.floor(self.height * 0.75) - above_table or nil
  end,
  on_key = function(self, key, value, x)
    if key == "idle" then return false end
    if navigate(key, value, x) then return true end
    if key == "pause" then
      toggle_sampling()
      return true
    end
    local ranking = rankings[active]
    if ranking then
      if key == "first" then ranking.pinned = false
      elseif key == "up" or key == "down" or key == "page_up" or key == "page_down" or key == "last"
        or key == "click" or key == "wheel_up" or key == "wheel_down" then ranking.pinned = true end
    end
    if active == "overview" then
      if key == "click" and pinned then
        for _, box in ipairs(self.boxes) do
          if box.node == procs_title and value == box.y then
            pinned, self.focus = false, procs
            procs:select(1)
            return true
          end
        end
      end
      if key == "first" then pinned = false
      elseif key == "up" or key == "down" or key == "page_up" or key == "page_down" or key == "last"
        or key == "click" or key == "wheel_up" or key == "wheel_down" then pinned = true end
    end
    if active == "overview" and (key == "sort_next" or key == "sort_reverse") then
      if key == "sort_reverse" then return procs:sort(procs.sorted or cpu_column) end
      local column = (procs.sorted or 1) % #procs.columns + 1
      while procs.columns[column].sortable == false do column = column % #procs.columns + 1 end
      procs:sort(column, column ~= 1)
      return true
    end
    if active == "wall" then
      if key == "wall_focus" then wall_state.focus = (wall_state.focus + 1) % 4
      elseif key == "wall_legend" then
        wall_state.legend = not wall_state.legend
        shared.prefs:set("wall_legend", wall_state.legend)
      elseif key == "wall_reroll" then wall:reroll()
      else return false end
      return true
    end
    return false
  end,
}

fit_system()
switch(1)
start_samples(app, refresh_views)
app:run({ id = "activity", app = "rex-activity" }, current_app)
