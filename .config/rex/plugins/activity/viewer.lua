local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local function open_process_pane(pid, options)
  return rex.session.new_split{
    anchor_id = rex.block_id, direction = "vertical", side = "after", ratio = 0.45, focus = true,
    layout = { block = {
      flavor = "com.superlogical.terminal.shell", label = "Process details · " .. pid,
      options = { command = ui.relaunch(options) },
    } },
  }
end

-- Pages register tab-row controls and a divider badge for their tab.
local tab_options, tab_badges = {}, {}
-- State the tabs share, such as the machine the work pane is on.
local shared = {}
local function load_tab(name, tabs, navigate, system)
  -- On another Rex host the plugin's files arrive with the bundle (ui.command).
  local chunk = assert(loadfile(ui.plugin_dir() .. name .. ".lua"))
  return chunk(ui, rex, tabs, navigate, {
    open_process = open_process_pane, system = system, tab_options = tab_options, tab_badges = tab_badges,
    shared = shared,
  })
end

if rex.args.detail_pid then
  return load_tab("processes"):run{ id = "process-details", app = "rex-activity" }
end

-- A live activity monitor for macOS: CPU, memory, network, CPU cycles,
-- processes and connections, plus an animated wall that follows the load.
-- Every reading comes from stock tools run as background jobs, so the pane
-- keeps responding while top takes its one-second sample.
local interval = math.max(1, math.min(60, tonumber(rex.args.interval) or 1))
local network = rex.args.network ~= false
local metrics_pid = tonumber(rex.args.metrics_pid)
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

-- Command lines can carry secrets. Cut everything after the first option
-- that looks like one, and the credentials in a URL.
local function mask_args(line)
  line = line:gsub("(://)[^/%s]+@", "%1…@")
  for pos, word in line:lower():gmatch("()([%w_%-]+)") do
    local key = word:gsub("[-_]", "")
    if key:match("password$") or key:match("passwd$") or key:match("secret$") or key:match("token$")
      or key:match("apikey$") or key:match("authorization$") or key:match("cookie$")
      or key == "bearer" or key == "auth" or key == "key" then
      return line:sub(1, pos + #word - 1) .. " …"
    end
  end
  return line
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

-- One round. top needs two samples for rates, so it runs in the background
-- while the cheap counters are read, then its second sample is appended.
-- nettop can take many seconds on a busy Mac, so it runs as a separate job
-- on its own cadence and never holds back the main round.
local script = [[
export LC_ALL=C
if [ "$(uname -s)" = Linux ] && [ -r /proc/stat ]; then
  echo @@linux
  echo "cpus $(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc)"
  echo "tick $(getconf CLK_TCK 2>/dev/null || echo 100)"
  echo "page $(getconf PAGESIZE 2>/dev/null || echo 4096)"
  echo "host $(uname -n) $(uname -r)"
  sed -n 's/^model name[^:]*: *//p' /proc/cpuinfo | head -n 1 | sed 's/^/model /'
  # A first reading 100 ms earlier lets the very first round report rates.
  echo @@lstat0
  grep -E '^cpu' /proc/stat
  echo @@netdev0
  cat /proc/net/dev
  echo @@diskstats0
  awk '$3 ~ /^([shv]d[a-z]+|xvd[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+)$/ { print $3, $6, $10 }' /proc/diskstats
  echo @@pstat0
  awk '{
    s = $0; last = 0
    while ((k = index(substr(s, last + 1), ")")) > 0) last += k
    n = split(substr(s, last + 2), f, " ")
    if (f[2] != 2 && $1 != 2) print $1, f[20], f[12] + f[13]
  }' /proc/[0-9]*/stat 2>/dev/null
  sleep 0.1 2>/dev/null
  echo @@lstat
  grep -E '^(cpu|procs_running|btime)' /proc/stat
  echo @@meminfo
  cat /proc/meminfo
  echo @@vmstat
  grep -E '^(pgmajfault|pgfault) ' /proc/vmstat
  echo @@loadavg
  cat /proc/loadavg
  echo @@netdev
  cat /proc/net/dev
  echo @@diskstats
  awk '$3 ~ /^([shv]d[a-z]+|xvd[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+)$/ { print $3, $6, $10 }' /proc/diskstats
  echo @@df
  df -Pk / 2>/dev/null
  # "pid ppid ticks threads start rss name": the name may hold spaces and
  # parentheses, so split after its last ")". Output stays small, so the job
  # never blocks on a full pipe.
  echo @@pstat
  awk '{
    s = $0; first = index(s, "("); last = 0
    while ((k = index(substr(s, last + 1), ")")) > 0) last += k
    n = split(substr(s, last + 2), f, " ")
    if (f[2] != 2 && $1 != 2) print $1, f[2], f[12] + f[13], f[18], f[20], f[22], substr(s, first + 1, last - first - 1)
  }' /proc/[0-9]*/stat 2>/dev/null
  if [ "$2" = 1 ]; then
    echo @@lconn
    ss -tanpH 2>/dev/null | head -n 400 | tr -s ' '
  fi
  # Wide panes ($3 = 1) also show each process's user and command line, cut
  # short so the round's output stays small.
  if [ "$3" = 1 ]; then
    echo @@pargs
    ps -eo pid=,user=,args= 2>/dev/null | cut -c1-200
  fi
  exit 0
fi
if [ "$(uname -s)" != Darwin ]; then echo @@unsupported; uname -s; exit 0; fi
tmp=$(/usr/bin/mktemp "${TMPDIR:-/tmp}/rex-activity.XXXXXX") || exit 1
trap 'rm -f "$tmp"' EXIT
/usr/bin/top -l 2 -s "$1" -stats pid,ppid,cpu,mem,cycles,instrs,command > "$tmp" 2>/dev/null &
top_pid=$!
echo @@sysctl
/usr/sbin/sysctl -n hw.memsize hw.logicalcpu kern.boottime machdep.cpu.brand_string 2>/dev/null
/usr/sbin/sysctl vm.swapusage vm.loadavg 2>/dev/null
echo @@vm
/usr/bin/vm_stat
echo @@net
/usr/sbin/netstat -ibn
echo @@disk
/usr/sbin/ioreg -c IOBlockStorageDriver -r -w0 -k Statistics 2>/dev/null | /usr/bin/grep '"Statistics"'
echo @@ps
/bin/ps -axo pid=,comm=
if [ "$2" = 1 ]; then
  echo @@conn
  /usr/sbin/netstat -anv -p tcp 2>/dev/null
fi
wait "$top_pid"
echo @@top
/bin/cat "$tmp"
]]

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
      if more then p.user, p.args = more.user, mask_args(more.args) end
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

local function event(at, text, pid)
  events[#events + 1] = { at = at, description = text, pid = pid or 0, clock = os.date("%H:%M:%S") }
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
    event(at, "CPU above 80%" .. (top and ": " .. top.name or ""), top and top.pid)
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
    push(h.network, p.has_net and p.net or 0 / 0)
    alive[key] = h
  end
  process_history = alive
  previous, previous_at, rates = s, at, r
end

local sampler = { paused = false, input = os.clock() }

-- Collect a finished job without blocking. Returns the result, or nil and
-- "running" while the job is still working.
local function collect(job)
  local result, failure = job:wait(0.001)
  if not result and failure == "timeout" then
    if job:running() then return nil, "running" end
    result, failure = job:wait()
  end
  return result, failure
end

local function due(started, every) return not started or os.clock() - started >= (every or interval) end

-- Start rounds when none is running and the interval has passed. Returns true
-- when a finished round changed the data.
-- The machine the work pane is on, when that is not this one, resolved at
-- most every two seconds.
local function remote(where)
  return where and where.kind ~= "local" and where.kind ~= "unreachable" and where or nil
end
local work_block = rex.args.source_block or rex.args.work_block
local resolved, resolved_at
local function sample_where()
  -- Resolve here rather than borrow Processes' answer, which only updates
  -- while its tab is on screen.
  if not work_block or not (ui.host and ui.host.where) then return nil end
  if not resolved_at or os.clock() - resolved_at >= 2 then
    resolved, resolved_at = ui.host.where(rex, work_block, resolved, { discover = false }), os.clock()
  end
  return remote(resolved)
end

-- A different machine starts fresh: its history, rates, events and process
-- counters say nothing about the one before.
local function reset_samples()
  if sampler.job then sampler.job:kill() end
  if sampler.net_job then sampler.net_job:kill() end
  sampler.job, sampler.net_job, sampler.started, sampler.net_started = nil, nil, nil, nil
  sampler.problem, sampler.unsupported = nil, nil
  rates, previous, previous_at, net_rates, net_previous, net_previous_at = nil, nil, nil, nil, nil, nil
  process_history, linux_previous = {}, {}
  for _, list in pairs(hist) do for i = #list, 1, -1 do list[i] = nil end end
  for i = #events, 1, -1 do events[i] = nil end
end

local function poll()
  local changed = false
  local where = sample_where()
  local where_id = where and where.id or "local"
  if sampler.where_id and sampler.where_id ~= where_id then
    reset_samples()
    changed = true
  end
  sampler.where_id, sampler.where = where_id, where
  if sampler.net_job then
    local result = collect(sampler.net_job)
    if result ~= nil or not sampler.net_job:running() then
      sampler.net_job = nil
      local net = result and result.stdout and parse_nettop(result.stdout)
      if net then ingest_net(net, sampler.net_job_at) end
    end
  end
  local job = sampler.job
  if job then
    local result, failure = collect(job)
    if failure == "running" then return changed end
    sampler.job = nil
    changed = true
    if sampler.job_where ~= where_id then
      -- A round from the machine before the switch: drop it.
    elseif result and (result.ok or (result.stdout or ""):find("\n@@top\n", 1, true)) then
      local s, problem = snapshot(result.stdout or "")
      if s then
        ingest(s, sampler.started)
        sampler.problem = nil
      else
        sampler.problem, sampler.unsupported = problem, problem and problem:match("^Activity reads") ~= nil
      end
    else
      local detail = result and ((result.stderr or ""):gsub("%s+$", "")) or ""
      if result and detail == "" then detail = "exit " .. tostring(result.code) end
      local _, message = where and ui.host.classify(result, failure)
      if where then
        -- Never keep another machine's readings up: say which and why.
        rates = nil
        sampler.problem = (ui.host.label(where, 40) or where.label or "Remote host") .. ": " .. (message or detail)
      else
        sampler.problem = "Sampling failed: " .. (failure and tostring(failure) or detail)
      end
    end
  end
  if sampler.paused or sampler.unsupported then return changed end
  -- Over SSH sample every two seconds at most: one batched pass per round.
  -- After 15 s without keys sample five times less often, and every
  -- 30 s while the pane's window is not the one on screen.
  local every = where and math.max(2, interval) or interval
  if os.clock() - (sampler.input or 0) >= 15 then every = every * 5 end
  if not sampler.hidden_at or os.clock() - sampler.hidden_at >= 5 then
    sampler.hidden_at, sampler.hidden = os.clock(), ui.pane_hidden and ui.pane_hidden() or false
  end
  if sampler.hidden then every = math.max(every, 30) end
  if not sampler.job and due(sampler.started, every) then
    local argv = { "/bin/sh", "-c", script, "rex-activity", tostring(interval), network and "1" or "0",
      sampler.wide and "1" or "0" }
    if where then argv = ui.host.command(where, argv) end
    sampler.job_where = where_id
    local started, err
    if type(rex.exec) == "table" and rex.exec.start then
      started, err = rex.exec.start(argv, { timeout = 30 })
    else
      -- Hosts without background jobs run the round in place.
      local result, failure = rex.exec(argv, { timeout = 30 })
      started = { running = function() return false end, wait = function() return result, failure end, kill = function() end }
    end
    if started then
      sampler.job, sampler.started = started, os.clock()
    else
      sampler.problem, sampler.started = "Cannot start sampling: " .. tostring(err), os.clock()
    end
  end
  -- Wait for the first main round, so a Linux host never runs nettop.
  -- nettop only ever describes this Mac.
  if network and rates and not rates.linux and not where and not sampler.net_job and due(sampler.net_started) then
    sampler.net_job = rex.exec.start(nettop_argv, { timeout = 60 })
    sampler.net_started = os.clock()
    sampler.net_job_at = sampler.net_started
  end
  return changed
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

-- Rows of styled spans from a function of the width.
local function rows_view(render, opts)
  opts = opts or {}
  opts.draw = function(self, w, h)
    local rows, lines = render(w, h) or {}, {}
    for i = 1, h do lines[i] = ui.line(w, rows[i] or {}) end
    return lines
  end
  return opts
end

local function plot(series, opts)
  opts = opts or {}
  opts.series = series
  -- Fresh histories span the whole plot instead of a sliver at the right edge.
  if opts.stretch == nil then opts.stretch = true end
  return ui.plot(opts)
end

local function faint(text) return { { text, "muted" } } end

-- Pages -------------------------------------------------------------------

local app, tabs, switch, open_process, update
local host = rex.exec({ "uname", "-s" }, { timeout = 2 })
local system = host and host.ok and host.stdout:match("%S+")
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
  local badge = ui.host and ui.host.badge(ui.host.here(rex), available, rex.args.icons ~= false, name)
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
-- On Linux the process tree stays the first view; the dashboard follows Ports.
if system == "Linux" then table.insert(tab_items, 3, table.remove(tab_items, 1)) end
for _, item in ipairs(tab_items) do
  local linux = system == "Linux" and item.id ~= "cycles"
  if not system or system == "Darwin" or linux or item.id == "processes" or item.id == "ports" then
    tabs.items[#tabs.items + 1] = item
    pages[#pages + 1] = item.id
    page_index[item.id] = #pages
  end
end
local active = pages[1]

local header = ui.status{
  left = function()
    if not rates then return { { "Terminal Activity", "title" } } end
    local m = rates.memory
    return { { "Terminal Activity", "title" }, { "  " .. rates.cpu_model .. "  ·  " .. rates.logical_cpus
      .. " cores  ·  " .. size_text(m.total, 1024) .. "  ·  up " .. uptime_text(rates.uptime), "muted" } }
  end,
  right = function()
    if sampler.paused then return { { "paused", "warning" } } end
    if not rates or rates.interval == 0 then return { { "measuring", "muted" } } end
    return { { "● ", "success" }, { "live", "muted" } }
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
function cpu_chips.chips(self)
  local all = sample_chips()
  local keep = math.max(1, math.floor(((self.width or 20) + 1) / 6)) * (self.rows or 2)
  local chips = {}
  for i = math.max(1, #all - keep + 1), #all do chips[#chips + 1] = all[i] end
  return chips
end
local grid_draw = cpu_chips.draw
function cpu_chips:draw(w, h)
  self.width, self.rows = w, h
  return grid_draw(self, w, h)
end

local function memory_chips(self)
  if not rates then return {} end
  local m = rates.memory
  local parts = { fills.coral, fills.maroon, fills.salmon, fills.cream, fills.dim }
  local chips = {}
  -- Forty slices of RAM, or as many as the card can show.
  local capacity = math.floor(((self.width or 60) + 1) / 3) * (self.rows or 2)
  for i, part in ipairs(ui.proportion({ m.app, m.wired, m.compressed, m.cached, m.free }, math.max(1, math.min(40, capacity)))) do
    chips[i] = { fill = parts[part] }
  end
  return chips
end

local mem_chips = ui.chip_grid{ chips = memory_chips, chip_width = 2 }
mem_chips.draw = function(self, w, h)
  self.width, self.rows = w, h
  return grid_draw(self, w, h)
end

local memory_legend = {
  { "app", fills.coral }, { "wired", fills.maroon }, { "compressed", fills.salmon },
  { "cached", fills.cream }, { "free", fills.dim },
}

local function card(title, right, body, page)
  return ui.card{ title = title, right = right, body = body, on_press = page and function() switch(page_index[page]) end }
end

local cpu_card_mac = card(function() return "CPU  " .. percent_text(rates and rates.cpu) end, nil, ui.column{
  cpu_chips,
  rows_view(function()
    if not rates then return { faint("Measuring…") } end
    local unit = rates.linux and rates.cores and #rates.cores > 0 and "core" or "sample"
    return { faint(("one chip per %s  ·  load %.1f"):format(unit, rates.load[1])) }
  end, { height = 1 }),
}, "cpu")
-- Linux shows every core, so the history moves into a plot below the chips.
local cpu_card_linux = card(function() return "CPU  " .. percent_text(rates and rates.cpu) end, nil, ui.column{
  cpu_chips,
  plot(function() return { { values = hist.cpu, style = "red", fill = true }, { values = hist.sys, style = "yellow" } } end, { ceiling = 1 }),
  rows_view(function()
    if not rates then return { faint("Measuring…") } end
    return { faint(("one chip per core  ·  load %.1f  ·  red busy, yellow system"):format(rates.load[1])) }
  end, { height = 1 }),
}, "cpu")
local cpu_card = system == "Linux" and cpu_card_linux or cpu_card_mac

local mem_card = card(function()
  return "Memory  " .. (rates and size_text(rates.memory.used, 1024) .. " used" or "")
end, nil, ui.column{
  mem_chips,
  rows_view(function(w)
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
  return { { "↓ " .. size_text(rates.rx) .. "/s", "accent" }, { "   ↑ " .. size_text(rates.tx) .. "/s", "danger" } }
end

local net_card = card("Network", nil, ui.column{
  rows_view(function() return { throughput() } end, { height = 1 }),
  plot(function() return { { values = hist.rx, style = "cyan", fill = true }, { values = hist.tx, style = "red", fill = true } } end),
  rows_view(function()
    if not network then return { faint("Process network disabled") } end
    if rates and not rates.nettop and not rates.linux then return { faint("Waiting for nettop") } end
    local top = rates and rates.interfaces[1]
    if not top then return { faint("No interface traffic") } end
    return { faint(top.name .. "  ↓ " .. size_text(top["in"]) .. "/s  ↑ " .. size_text(top.out) .. "/s") }
  end, { height = 1 }),
}, "network")

local cyc_card = card("Cycles", nil, ui.column{
  rows_view(function()
    if not rates then return {} end
    return { { { count_text(rates.cycles) .. " cycles/s", "danger" }, { ("   IPC %.2f"):format(rates.ipc), "text" } } }
  end, { height = 1 }),
  plot(function() return { { values = hist.cycles, style = "red", fill = true } } end),
  rows_view(function()
    if not rates then return {} end
    return { faint("page-ins " .. count_text(rates.pageins) .. "/s  ·  " .. span_text(#hist.cycles)) }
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
  rows_view(function(w)
    local d = rates and rates.disk_root
    if not d then return { faint(rates and "No root filesystem reading" or "Measuring…") } end
    return { ui.gauge_spans(w, root_fraction(), { label = "/", value = size_text(d.total - d.used, 1024) .. " free",
      ramp = true, brackets = w >= 24 }) }
  end, { height = 1 }),
  plot(function() return { { values = hist.disk_read, style = "cyan", fill = true }, { values = hist.disk_write, style = "magenta" } } end),
  rows_view(function()
    if not rates then return {} end
    return { { { "read " .. size_text(rates.disk_read) .. "/s", "accent" }, { "  ·  write " .. size_text(rates.disk_write) .. "/s", "special" } } }
  end, { height = 1 }),
}, "cycles")
local fourth_card = system == "Linux" and disk_card or cyc_card
local wide_cards = ui.row{ gap = 1, cpu_card, mem_card, net_card, fourth_card }
local cards_loader = ui.loader{}
local grid_cards = ui.column{ ui.row{ gap = 1, cpu_card, mem_card }, ui.row{ gap = 1, net_card, fourth_card } }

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
local net_line = rows_view(function()
  if not rates then return {} end
  return { { { "Net  ", "muted" }, unpack(throughput()) } }
end, { height = 1 })
local cpu_plot = plot(function() return { { values = hist.cpu, style = "red", fill = true } } end, { ceiling = 1 })
local plot_caption = rows_view(function()
  return { { { "CPU history", "muted" }, { "  100% ceiling  ·  " .. span_text(#hist.cpu), "faint" } } }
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
    { title = "Process", key = "name", min = 10, weight = 1,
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
        return { { "↓ " .. size_text(p.net_in) .. "  ↑ " .. size_text(p.net_out), "accent" } }
      end },
    { title = "User", key = "user", fit = 12, sort_key = "user", min_columns = 120,
      format = function(v, _, _, selected) if not v then return none(selected) end return v end },
    { title = "Command", key = "args", min = 20, weight = 4, sortable = false, min_columns = 140,
      format = function(v, _, _, selected) if not v then return none(selected) end return v end,
      style = function(_, _, selected) return selected and "selected_muted" or "muted" end },
  },
  on_open = function(_, p) open_process(p.pid) end,
}
-- Metrics sort largest first on the first click; a second click reverses.
local table_sort = procs.sort
function procs:sort(i, desc)
  if desc == nil and self.sorted ~= i then desc = i ~= 1 end
  return table_sort(self, i, desc)
end
-- Linux has no per-process cycle counters or nettop; keep only columns with data.
if system == "Linux" then
  for i = #procs.columns, 1, -1 do
    local key = procs.columns[i].sort_key
    if key == "cycles" or key == "ipc" or key == "net" then table.remove(procs.columns, i) end
  end
end
-- Default to CPU, wherever the platform's columns put it.
local cpu_column = 1
for i, column in ipairs(procs.columns) do if column.sort_key == "cpu" then cpu_column = i end end
procs:sort(cpu_column, true)

local procs_title = ui.section{
  title = "Processes",
  detail = function()
    local col = procs.columns[procs.sorted or cpu_column]
    return #procs.rows .. "  ·  by " .. (sort_names[col.sort_key] or col.title:lower())
  end,
}

local conns = ui.list{
  items = {}, wheel_select = true, center_empty = true,
  empty = { text = network and "No established connections visible" or "Connections disabled", short = "None" },
  format = function(c)
    -- Another user's socket has no visible owner without root: a muted dash.
    return { label = c.process or "—", style = not c.process and "muted" or nil,
      detail = c["local"] .. "  →  " .. c.remote .. "   " .. c.protocol, icon = "●",
      icon_style = c.process and "success" or "muted" }
  end,
  id_of = function(c) return c.pid .. " " .. c["local"] .. " " .. c.remote end,
  on_open = function(_, c) if c.pid > 0 then open_process(c.pid) end end,
}
local conns_title = ui.section{
  title = "Connections", height = 2,
  detail = function()
    if not rates then return end
    local hidden = 0
    for _, c in ipairs(conns.items or {}) do if not c.process then hidden = hidden + 1 end end
    local text = ("%d established  ·  %d listening"):format(rates.established, rates.listening)
    if hidden > 0 then text = text .. ("  ·  %d owners hidden (needs root)"):format(hidden) end
    return text
  end,
}

local overview = ui.column{ tabs, header, wide_cards, procs_title, procs, conns_title, conns }

-- Detail pages
local function stats(title, lines, height)
  return ui.card{ title = title, height = height, body = rows_view(function(w)
    local rows = {}
    for _, line in ipairs(lines(w) or {}) do
      rows[#rows + 1] = type(line) == "string" and { line } or line
    end
    return rows
  end) }
end

local function chart_card(title, series, scale, opts)
  opts = opts or {}
  return ui.card{ title = title, weight = opts.weight, body = ui.column{
    plot(series, { ceiling = opts.ceiling, min_ceiling = opts.min_ceiling }),
    rows_view(function()
      local values = series()[1].values
      local peak = 0
      for _, v in ipairs(values) do if v == v then peak = math.max(peak, v) end end
      return { faint(scale(peak, #values)) }
    end, { height = 1 }),
  } }
end

local function leaders(by, render)
  return function()
    if not rates then return { faint("Measuring…") } end
    local lines = {}
    for i, p in ipairs(ranked(by)) do
      if i > 5 then break end
      lines[#lines + 1] = { { p.name, "bright" }, { "  " .. render(p), "muted" } }
    end
    return lines
  end
end

local cpu_page = ui.column{
  tabs,
  stats("CPU", function()
    if not rates then return { faint("Measuring…") } end
    return {
      { { "Busy " .. percent_text(rates.cpu), "title" }, { "   user " .. percent_text(rates.user), "danger" },
        { "   system " .. percent_text(rates.sys), "warning" } },
      ("Load %.2f  %.2f  %.2f  ·  %d cores"):format(rates.load[1], rates.load[2], rates.load[3], rates.logical_cpus),
      faint(("%d processes  ·  %d running  ·  %d threads"):format(rates.tasks, rates.running, rates.threads)),
    }
  end, 5),
  chart_card("CPU activity", function()
    return { { values = hist.cpu, style = "red", fill = true }, { values = hist.sys, style = "yellow" } }
  end, function(_, n) return "red busy · yellow system  ·  0–100%  ·  " .. span_text(n) end, { ceiling = 1 }),
  stats("Busiest processes", function()
    local lines = leaders("cpu", function(p) return ("%.1f%%"):format(p.cpu) end)()
    if not (rates and rates.linux) then lines[#lines + 1] = faint("System-wide CPU. macOS reports per-core load only to native code.") end
    return lines
  end, 8),
}

local mem_page = ui.column{
  tabs,
  stats("Breakdown", function(w)
    if not rates then return { faint("Measuring…") } end
    local m = rates.memory
    local strip = {}
    local parts = { fills.coral, fills.maroon, fills.salmon, fills.cream, fills.dim }
    for _, part in ipairs(ui.proportion({ m.app, m.wired, m.compressed, m.cached, m.free }, math.max(1, w))) do
      strip[#strip + 1] = { "█", { fg = parts[part] } }
    end
    return {
      strip,
      { { "■ ", { fg = fills.coral } }, { "app " .. size_text(m.app, 1024) }, { "   ■ ", { fg = fills.maroon } },
        { "wired " .. size_text(m.wired, 1024) }, { "   ■ ", { fg = fills.salmon } }, { "compressed " .. size_text(m.compressed, 1024) } },
      { { "■ ", { fg = fills.cream } }, { "cached " .. size_text(m.cached, 1024) }, { "   ■ ", { fg = fills.dim } },
        { "free " .. size_text(m.free, 1024) }, { "   swap " .. size_text(m.swap_used, 1024) .. " of " .. size_text(m.swap_total, 1024), "muted" } },
    }
  end, 5),
  chart_card("Page-ins / second", function() return { { values = hist.pageins, style = "red", fill = true } } end,
    function(peak, n) return span_text(n) .. "  ·  auto scale from 0  ·  peak " .. count_text(peak) end),
  stats("Largest processes", leaders("footprint", function(p) return size_text(p.footprint, 1024) end), 7),
}

local net_page = ui.column{
  tabs,
  stats("Throughput", function()
    if not rates then return { faint("Measuring…") } end
    return {
      { { "Download " .. size_text(rates.rx) .. "/s", "accent" }, { "  ·  ", "muted" }, { "upload " .. size_text(rates.tx) .. "/s", "danger" } },
      faint(not network and "Per-process network and connections disabled"
        or rates.nettop and "Per-process network from nettop" or "Per-process network unavailable"),
    }
  end, 4),
  ui.row{ gap = 1,
    chart_card("Download / second", function() return { { values = hist.rx, style = "cyan", fill = true } } end,
      function(peak, n) return span_text(n) .. "  ·  peak " .. size_text(peak) .. "/s" end),
    chart_card("Upload / second", function() return { { values = hist.tx, style = "red", fill = true } } end,
      function(peak, n) return span_text(n) .. "  ·  peak " .. size_text(peak) .. "/s" end),
  },
  stats("Interfaces", function()
    local lines = {}
    for _, i in ipairs(rates and rates.interfaces or {}) do
      lines[#lines + 1] = { { i.name, "bright" }, { "  ↓ " .. size_text(i["in"]) .. "/s  ↑ " .. size_text(i.out) .. "/s", "muted" } }
    end
    if #lines == 0 then lines[1] = faint("No active interface traffic") end
    return lines
  end, 6),
}

local cycles_page = ui.column{
  tabs,
  stats("Current", function()
    if not rates then return { faint("Measuring…") } end
    return {
      { { count_text(rates.cycles) .. " cycles/s", "danger" }, { ("  ·  IPC %.2f  ·  %s instructions/s"):format(rates.ipc, count_text(rates.instructions)) } },
      { { "Disk read " .. size_text(rates.disk_read) .. "/s", "accent" }, { "  ·  write " .. size_text(rates.disk_write) .. "/s", "special" } },
      faint("Summed from readable process counters"),
    }
  end, 5),
  chart_card("Cycles / second", function() return { { values = hist.cycles, style = "red", fill = true } } end,
    function(peak, n) return span_text(n) .. "  ·  peak " .. count_text(peak) end),
  ui.row{ gap = 1,
    chart_card("Instructions per cycle", function() return { { values = hist.ipc, style = "cyan", fill = true } } end,
      function(peak, n) return span_text(n) .. "  ·  peak " .. ("%.2f"):format(peak) end),
    chart_card("Disk / second", function()
      return { { values = hist.disk_read, style = "cyan", fill = true }, { values = hist.disk_write, style = "magenta" } }
    end, function(_, n) return "cyan read · magenta write  ·  " .. span_text(n) end),
  },
}

local event_list = ui.list{
  items = {}, center_empty = true,
  empty = { text = "No threshold crossings yet  ·  CPU ≥80%  ·  network ≥10 MB/s  ·  swap growth >64 MB", short = "No events yet" },
  format = function(e)
    local ago = rates and math.max(0, rates.at - e.at) or 0
    return { label = e.description, detail = ("%.0fs ago  ·  %s"):format(ago, e.clock), icon = "◆",
      icon_style = e.pid > 0 and "danger" or "warning" }
  end,
  id_of = function(e) return e.at .. e.description end,
  on_open = function(_, e) if e.pid > 0 then open_process(e.pid) end end,
}
local events_page = ui.column{
  tabs,
  ui.status{ left = { { "Activity events", "title" }, { "  ·  Enter opens the process involved", "muted" } } },
  event_list,
  rows_view(function() return { faint("CPU ≥80%  ·  network ≥10 MB/s  ·  swap growth >64 MB") } end, { height = 1 }),
}

-- Wall --------------------------------------------------------------------

-- Integer hashing that stays exact in doubles. A chip's numbers come from its
-- place on the wall and the seed, so they never change until the seed does.
local M31 = 2147483647
local function mix(x)
  x = (x * 48271 + 12345) % M31
  x = (x * 48271 + 67891) % M31
  return (x * 69621) % M31
end
local function H(a, b, c, d)
  local h = mix(math.floor(a or 0) % M31 + 1)
  h = mix((h + math.floor(b or 0) * 7919) % M31)
  h = mix((h + math.floor(c or 0) * 104729) % M31)
  return mix((h + math.floor(d or 0) * 15485863) % M31)
end
local function U(h) return (h % 16777216) / 16777216 end
local function hash_text(s)
  local h = 5381
  for i = 1, #s do h = (h * 33 + s:byte(i)) % M31 end
  return h
end

local wall_state = { seed = nil, clock = 0, phase = 0, focus = 0, legend = true, settled = false,
  cpu = 0, cycles = 0, detail = 0, churn = 0, load = 0, weights = { 0, 0, 0, 0, 0, 0 }, labels = {} }
local kinds = { fills.coral, fills.cyan, fills.cream, fills.maroon, fills.salmon, fills.dim }
local two_pi = 2 * math.pi

local function shape_of(seed)
  local function range(k, lo, hi) return lo + (hi - lo) * U(H(seed, k)) end
  return {
    a1 = range(1, 0.8, 2.2), a2 = range(2, 0.8, 2.2), a3 = range(3, 1, 3), a4 = range(4, 1, 3),
    p1 = range(5, 0, two_pi), p2 = range(6, 0, two_pi), p3 = range(7, 0, two_pi),
    cx = range(8, 0.38, 0.62), cy = range(9, 0.38, 0.6), sx = range(10, 0.14, 0.24), sy = range(11, 0.2, 0.34),
  }
end

-- How lit a point of the wall is: a few waves and a drifting blob.
local function field(s, u, v, phase, detail)
  local f = 0.55 * math.sin(s.a1 * u * two_pi + s.p1 + 0.9 * phase) * math.cos(s.a2 * v * two_pi + s.p2 - 0.6 * phase)
  f = f + 0.35 * math.sin((s.a3 * u + s.a4 * v) * two_pi + s.p3 + 0.5 * phase)
  local cx = s.cx + 0.08 * math.sin(0.35 * phase + s.p3)
  local cy = s.cy + 0.06 * math.cos(0.27 * phase + s.p1)
  local dx, dy = (u - cx) / s.sx, (v - cy) / s.sy
  f = f + 1.2 * math.exp(-(dx * dx + dy * dy))
  return f + detail * math.sin(17 * u + 11 * v + 2 * phase)
end

local function pick_lit(weights, roll)
  local total = 0
  for i = 1, 5 do total = total + weights[i] end
  local at = roll * total
  for i = 1, 5 do
    if at < weights[i] then return i end
    at = at - weights[i]
  end
  return 5
end

local function short_name(name)
  local s = name:match("^[^ (]+") or name
  return s:sub(1, 10)
end

local function wall_labels()
  local out, seen = {}, {}
  for i, p in ipairs(ranked("cpu")) do
    if i > 40 then break end
    local name = short_name(p.name)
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
    "↓" .. size_text(rates.rx), "↑" .. size_text(rates.tx), count_text(rates.cycles) .. " cyc", ("IPC %.2f"):format(rates.ipc),
    "↓", "↑", "→", "•", "∞", "±", "≥", "×", "÷", "%",
  }) do out[#out + 1] = text end
  return out
end

local function reroll()
  local h = H(wall_state.seed or 1, math.floor(os.clock() * 1000))
  for _, p in ipairs(rates and rates.processes or {}) do h = H(h, hash_text(p.name), p.pid) end
  wall_state.seed = h
end

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local ln10 = math.log(10)

-- Ease towards the latest reading so the wall never jumps.
local function advance_wall(now)
  local st = wall_state
  local dt = st.last_frame and clamp(now - st.last_frame, 0, 0.25) or 0
  st.last_frame = now
  if not rates then return end
  if not st.seed then
    st.seed = H(hash_text(rates.cpu_model), math.floor(rates.memory.total / 1048576), rates.logical_cpus, rates.boot_time % M31)
  end
  if st.labels_at ~= rates.at then
    st.labels, st.labels_at = wall_labels(), rates.at
    -- Chips pick from the labels that fit their width, so short symbols
    -- don't crowd out names on wide chips.
    st.fits = {}
    for room = 1, 8 do
      local fit = {}
      for _, label in ipairs(st.labels) do
        if ui.width(label) <= room and ui.width(label) * 2 >= room - 1 then fit[#fit + 1] = label end
      end
      st.fits[room] = fit
    end
  end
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
  local sum = 0
  for _, w in ipairs(targets) do sum = sum + w end
  local k = st.settled and 1 - math.exp(-dt / 0.7) or 1
  local function ease(key, target) st[key] = st[key] + (target - st[key]) * k end
  ease("cpu", rates.cpu)
  ease("cycles", cycles)
  ease("detail", clamp(rates.ipc / 2, 0, 1))
  ease("churn", churn)
  ease("load", load)
  for i = 1, 6 do st.weights[i] = st.weights[i] + (targets[i] / sum - st.weights[i]) * k end
  st.settled = true
  if not sampler.paused then
    st.clock = st.clock + dt
    st.phase = st.phase + dt * (0.25 + 0.9 * st.cycles)
  end
end

local wall = { focusable = false }
function wall:draw(w, h)
  local st, lines = wall_state, {}
  if rates and not st.seed then advance_wall(os.clock()) end
  if not rates or not st.seed or w < 4 then
    for y = 1, h do lines[y] = ui.line(w, y == math.floor(h / 2) and { { "Measuring…", "muted" } } or {}, { align = "center" }) end
    return lines
  end
  local shape = shape_of(st.seed)
  local scan = (st.clock * (0.05 + 0.1 * st.cycles)) % 1
  local speed = 1 + st.churn
  local detail = 0.3 * st.detail
  for row = 1, h do
    local v = (row - 0.5) / h
    local spans, x, k = {}, 0, 0
    while x < w do
      local id = H(st.seed, row, k)
      k = k + 1
      local size = math.min(3 + id % 6, w - x)
      if size < 2 then break end
      local x0 = x
      local u = (x0 + size / 2) / w
      local period = 0.6 + 2.2 * U(H(id, 1))
      local offset = U(H(id, 2)) * period
      local tick = math.floor((st.clock * speed + offset) / period)
      local roll = H(id, tick, 3)
      local threshold = 0.56 - 0.9 * st.cpu - 0.2 * math.min(st.load, 1)
      local sweeping = math.abs(u - scan) < 0.03
      local lit = sweeping or field(shape, u, v, st.phase, detail) > threshold
      local kind = 6
      if lit then kind = sweeping and 3 or pick_lit(st.weights, U(roll)) end
      if x0 > 0 then spans[#spans + 1] = " " end
      if lit or U(H(roll, 5)) < 0.3 then
        local label = ""
        local fit = lit and st.fits and st.fits[math.min(8, size - 2)]
        if fit and #fit > 0 then label = fit[H(roll, 9) % #fit + 1] end
        for _, span in ipairs(ui.chip(label, kinds[kind], size)) do spans[#spans + 1] = span end
      else
        spans[#spans + 1] = string.rep(" ", size)
      end
      x = x0 + size + 1
    end
    lines[row] = ui.line(w, spans)
  end
  return lines
end

local focus_names = { [0] = "all", "CPU", "memory", "network" }
local wall_legend = rows_view(function()
  return {
    { { "focus: " .. focus_names[wall_state.focus], "accent" }, { "  ·  ", "muted" },
      unpack(ui.legend({ { "CPU", fills.coral }, { "network", fills.cyan }, { "cache", fills.cream },
        { "wired", fills.maroon }, { "compressed", fills.salmon } }, "muted")) },
  }
end, { height = 1 })
wall_legend.hidden = function() return not wall_state.legend end
local wall_summary = ui.status{
  left = function()
    if not rates then return {} end
    return faint(("CPU %s   ↓ %s/s  ↑ %s/s   %s cycles/s   IPC %.2f"):format(
      percent_text(rates.cpu), size_text(rates.rx), size_text(rates.tx), count_text(rates.cycles), rates.ipc))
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
  ["\16"] = "pause", ["[112;5u"] = "pause",
  ["\6"] = "wall_focus", ["[102;5u"] = "wall_focus",
  ["\12"] = "wall_legend", ["[108;5u"] = "wall_legend",
  ["\14"] = "wall_reroll", ["[110;5u"] = "wall_reroll",
  ["\20"] = "sort_next", ["[116;5u"] = "sort_next",
  ["\2"] = "sort_reverse", ["[98;5u"] = "sort_reverse",
}

function open_process(pid)
  local options = { metrics_pid = pid, interval = interval, network = network, source_block = work_block }
  local h = process_history[tostring(pid)]
  if h then
    local traffic = {}
    for i, value in ipairs(h.network) do traffic[i] = value == value and value or false end
    options.history = { cpu = h.cpu, memory = h.memory, network = traffic }
  end
  local result, err = open_process_pane(pid, options)
  if not result then app.edit_notice = err or "Cannot open process details"
  elseif app.focus == procs then pinned = true end
end

local function pause_hint()
  return { "F5", "Sampling", "warning", checked = not sampler.paused, action = "pause" }
end

local function refresh_sample()
  if sampler.job then return end
  sampler.started, sampler.net_started, sampler.paused = nil, nil, false
  poll()
end

local function process_metrics(pid)
  local function history(key)
    return function()
      local h = process_history[tostring(pid)]
      return { { values = h and h[key] or {}, style = key == "cpu" and "red" or key == "memory" and "green" or "magenta", fill = true } }
    end
  end
  local header_line = ui.status{
    left = function()
      local p = find_process(pid)
      return { { p and p.name or "Process", "title" }, { "  PID " .. pid, "muted" } }
    end,
    right = function()
      if not rates then return faint("measuring") end
      if not find_process(pid) then return { { "exited", "warning" } } end
      return sampler.paused and { { "paused", "warning" } } or { { "● ", "success" }, { "live", "muted" } }
    end,
  }
  local summary = stats("Process", function()
    local p = find_process(pid)
    if not p then return { faint(rates and "This process is no longer visible." or "Measuring…") } end
    return {
      { { ("CPU %.1f%%"):format(p.cpu), "danger" }, { "  ·  memory " .. size_text(p.footprint, 1024), "text" } },
      { { p.cycles > 0 and (count_text(p.cycles) .. " cycles/s  ·  IPC " .. ("%.2f"):format(p.ipc)) or "No cycles counted this sample", "text" } },
      p.has_net and { { "Network ↓ " .. size_text(p.net_in) .. "/s  ↑ " .. size_text(p.net_out) .. "/s", "accent" } }
        or faint(network and "Per-process network unavailable" or "Process network disabled"),
    }
  end, 5)
  local related = stats("Related processes", function()
    local p = find_process(pid)
    local lines = {}
    for _, other in ipairs(rates and rates.processes or {}) do
      if p and other.pid == p.ppid then
        table.insert(lines, 1, { { "Parent  ", "muted" }, { other.name, "bright" }, { "  " .. other.pid, "muted" } })
      elseif other.ppid == pid and #lines < 5 then
        lines[#lines + 1] = { { "Child   ", "muted" }, { other.name, "bright" }, { "  " .. other.pid, "muted" } }
      end
    end
    if #lines == 0 then lines[1] = faint("No visible parent or child processes") end
    return lines
  end)
  local sockets = stats("Connections", function()
    local lines = {}
    for _, c in ipairs(rates and rates.connections or {}) do
      if c.pid == pid and c.remote ~= "" and #lines < 6 then
        lines[#lines + 1] = { { c["local"] .. " → " .. c.remote, "text" }, { "  " .. c.state:lower(), "muted" } }
      end
    end
    if #lines == 0 then lines[1] = faint(network and "No visible remote connections" or "Connections disabled") end
    return lines
  end)
  local scale = function(format)
    return function(peak, n) return span_text(n) .. "  ·  peak " .. format(peak) end
  end
  return ui.app{
    body = ui.column{
      header_line, ui.rule(), summary,
      ui.row{ gap = 1,
        chart_card("CPU %", history("cpu"), scale(function(v) return ("%.1f%%"):format(v) end), { min_ceiling = 1 }),
        chart_card("Memory", history("memory"), scale(function(v) return size_text(v, 1024) end)),
      },
      ui.row{ gap = 1,
        chart_card("Network/s", history("network"), scale(function(v) return size_text(v) .. "/s" end)),
        ui.column{ related, sockets },
      },
    },
    keys = { F5 = "pause", ["\16"] = "pause", ["[112;5u"] = "pause" },
    hints = function() return { ui.keys_hint, pause_hint(), ui.refresh_hint, ui.close_hint } end,
    message = function() return sampler.problem end,
    on_refresh = refresh_sample,
    shortcuts = {
      title = "Process",
      { "Esc", "Close this details pane" },
      { "F5", "Pause or resume sampling", alias = "Ctrl+P" },
      { "F3", "Refresh process metrics" },
      { "Ctrl+C", "Copy the PID" },
    },
    selection_value = function() return tostring(pid) end,
    on_tick = poll,
    on_key = function(_, key)
      if key == "idle" then return poll() end
      if key == "pause" then
        sampler.paused = not sampler.paused
        return true
      end
      return false
    end,
  }
end

local function run_sampled(viewer, id, current)
  local ok, err = pcall(viewer.run, viewer, { id = id, app = "rex-activity" }, current)
  if sampler.job then sampler.job:kill() end
  if sampler.net_job then sampler.net_job:kill() end
  if not ok then error(err, 0) end
end

if metrics_pid then
  poll()
  return run_sampled(process_metrics(metrics_pid), "process-metrics")
end

-- Application -------------------------------------------------------------

local function navigate(key, y, x)
  if key == "tab" or key == "backtab" or (key == "click" and y <= tabs.height) then
    tabs:handle(key, y, x)
    return true
  end
  return false
end

function switch(index)
  local previous = current_app()
  previous:end_source()
  previous.grab, previous.edit_notice = nil, nil

  tabs.index, active = index, pages[index]
  if bodies[active] then
    app.body = bodies[active]
    app.focus = active == "overview" and procs or active == "events" and event_list or nil
    update()
  elseif not tools[active] then
    local page = load_tab(active, tabs, navigate, system)
    local tick = page.on_tick
    function page:on_tick(now)
      -- The dashboard samples only while one of its tabs is on screen, so the
      -- Processes and Ports tabs cost only their own refresh.
      if tools.ports and self ~= tools.ports then tools.ports:poll_mapping(now) end
      if tick then return tick(self, now) end
    end
    tools[active] = page
  end
end
tabs.on_change = function(_, _, index) switch(index) end

local function refresh_views()
  if not rates then
    -- No readings (a remote host down or refusing): no stale rows either.
    procs:set_items({})
    conns:set_items({})
    procs.empty = sampler.problem and { title = sampler.problem, short = "Unreachable", key = "F3", hint = "Retry" }
      or { text = "Waiting for the first sample", short = "Measuring" }
    return
  end
  procs.empty = { text = "Waiting for the first sample", short = "Measuring" }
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

function update()
  if tools.ports and active ~= "ports" then tools.ports:poll_mapping(os.time()) end
  if poll() then
    refresh_views()
    return true
  end
  return false
end

local shortcuts = {
  title = "Terminal Activity",
  { section = "Pages" },
  { "Tab Shift+Tab", "Switch Activity tabs" },
  { "Click", "Open a card's page, a tab or a process" },
  { section = "Processes" },
  { "↑ ↓", "Select a process. The list follows the busiest process until you move" },
  { "Home", "Follow the busiest process again" },
  { "Enter", "Open live process details in a pane below", alias = "Double-click" },
  { "Type", "Filter processes by name or PID" },
  { "Ctrl+T", "Sort by the next column" },
  { "Ctrl+B", "Reverse the sort" },
  { "Click heading", "Sort by that column, again to reverse" },
  { "Ctrl+C", "Copy the selected PID" },
  { section = "Wall" },
  { "F8", "Cycle through all, CPU, memory and network", alias = "Ctrl+F" },
  { "F7", "Show or hide the legend", alias = "Ctrl+L" },
  { "F6", "Generate a new wall pattern", alias = "Ctrl+N" },
  { section = "Pane" },
  { "F5", "Pause or resume sampling", alias = "Ctrl+P" },
  { "F3", "Sample now" },
  { "Ctrl+Space → A", "Toggle Activity in this tab" },
  { "F1", "Show or hide shortcuts" },
  { "Esc", "Clear the filter or close Activity" },
  { section = "Reading" },
  { "Machine", "Overview, CPU, Memory, Network, Events and Wall measure the machine Activity runs on, named in the badge" },
  (table.unpack or unpack)(system == "Linux" and {
    { "CPU", "Busy share from /proc/stat, including steal time on virtual machines" },
    { "Memory", "used, cached and free from /proc/meminfo" },
    { "Events", "CPU crossing 80%, network crossing 10 MB/s and swap growing by 64 MB" },
  } or {
    { "CPU card", "One chip per sample, newest last. Coral is 50% or more, dim is under 8%." },
    { "Cycles", "CPU cycles and instructions retired, summed over processes top can read" },
    { "Memory", "app, wired, compressed, cached and free, as Activity Monitor counts them" },
    { "Events", "CPU crossing 80%, network crossing 10 MB/s and swap growing by 64 MB" },
  }),
}

app = ui.app{
  body = overview,
  focus = procs,
  keys = keys,
  shortcuts = shortcuts,
  search = function() if active == "overview" then return procs end end,
  selection_value = function(self)
    local item = self.focus and self.focus.current and self.focus:current()
    if item and item.pid and (self.focus == procs or item.pid > 0) then return tostring(item.pid) end
  end,
  counter = function()
    if active == "overview" then return procs:counter() end
    if active == "events" then return event_list:counter() end
  end,
  message = function()
    return sampler.problem
  end,
  fit_message = ui.fit_head,
  hints = function(self)
    local hints = { ui.keys_hint, ui.views_hint }
    if active == "overview" or active == "events" then
      if self:selection_value() then hints[#hints + 1] = ui.details_hint end
      hints[#hints + 1] = ui.move_hint
      if active == "overview" and self.focus == procs then hints[#hints + 1] = { "⌃T", "Sort", "accent" } end
    elseif active == "wall" then
      hints[#hints + 1] = { "F7", "Legend", "accent", checked = wall_state.legend, action = "wall_legend" }
      hints[#hints + 1] = { "F8", "Focus", "accent" }
      hints[#hints + 1] = { "F6", "New pattern", "accent" }
    end
    hints[#hints + 1] = pause_hint()
    hints[#hints + 1] = ui.refresh_hint
    hints[#hints + 1] = ui.close_hint
    return hints
  end,
  on_refresh = refresh_sample,
  on_tick = function() return update() end,
  on_layout = function(self, w, h)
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
      procs_title.height = 1
      procs.height = nil
      return
    end
    overview[3] = wide and wide_cards or grid_cards
    -- Tall panes give the plots more rows instead of leaving card bodies short.
    local card_height = wide and clamp(math.floor(room * 0.32), 6, 13) or clamp(math.floor(room * 0.4), 10, 14)
    -- Until the first sample lands, skeletons hold the cards' and the table's place,
    -- shaped like the cards (four across, or two by two).
    if not rates then
      overview[3] = cards_loader
      local across = wide and 4 or 2
      local column = math.floor((w - 2) / across)
      cards_loader.columns = {}
      for i = 1, across do cards_loader.columns[i] = column end
    end
    procs.loading = not rates
    overview[3].height = card_height
    overview[3].hidden = room < 12
    if not wide then
      grid_cards[1].height = math.floor(card_height / 2)
    end
    -- Allow for the divider and up to three footer rows at this pane height.
    local show_conns = self.height >= 40
    conns.hidden, conns_title.hidden = not show_conns, not show_conns
    header.hidden = h < 10
    -- Leave room for the table header and at least three processes before adding a gap.
    local table_room = room - (overview[3].hidden and 0 or card_height)
    procs_title.height = not header.hidden and table_room >= 5 and 2 or 1
    -- Anchor Connections in the bottom quarter so a wrapping footer cannot move a row between clicks.
    local above_table = tabs.height + header.height + card_height + procs_title.height
    procs.height = show_conns and math.floor(self.height * 0.75) - above_table or nil
  end,
  on_key = function(self, key, value, x)
    if key ~= "idle" then sampler.input = os.clock() end
    if key == "idle" then
      local changed = update()
      if active == "wall" and not sampler.paused then
        advance_wall(os.clock())
        return true
      end
      return changed
    end
    if navigate(key, value, x) then return true end
    if key == "pause" then
      sampler.paused = not sampler.paused
      wall_state.last_frame = os.clock()
      return true
    end
    if active == "overview" then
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
      elseif key == "wall_legend" then wall_state.legend = not wall_state.legend
      elseif key == "wall_reroll" then reroll()
      else return false end
      return true
    end
    return false
  end,
}

switch(1)
run_sampled(app, "activity", current_app)
