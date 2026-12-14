-- dot.sys backend for plain lua processes with luaposix. See dot/sys.lua.
local unistd = require("posix.unistd")
local stat = require("posix.sys.stat")
local stdlib = require("posix.stdlib")
local fcntl = require("posix.fcntl")
local poll = require("posix.poll")
local wait = require("posix.sys.wait")
local signal = require("posix.signal")
local ptime = require("posix.time")
local dirent = require("posix.dirent")
local utsname = require("posix.sys.utsname")
local errno = require("posix.errno")

local unpack = table.unpack or unpack
local M = {}
M.__index = M

function M.new(sys)
  -- A child that exits while we still write its stdin must not kill this process.
  signal.signal(signal.SIGPIPE, signal.SIG_IGN)
  return setmetatable({ sys = sys, name = "posix" }, M)
end

local function now()
  local t = ptime.clock_gettime(ptime.CLOCK_MONOTONIC)
  return t.tv_sec + t.tv_nsec / 1e9
end

function M:sleep(seconds)
  assert(type(seconds) == "number" and seconds >= 0, "Expected seconds")
  local whole = math.floor(seconds)
  ptime.nanosleep({ tv_sec = whole, tv_nsec = math.floor((seconds - whole) * 1e9) })
end

function M:clock() return now() end

-- Wall-clock time as seconds and nanoseconds.
function M:time()
  local t = ptime.clock_gettime(ptime.CLOCK_REALTIME)
  return t.tv_sec, t.tv_nsec
end

-- Current UTC time as 2026-01-02T03:04:05.123456789Z.
function M:utc_stamp()
  local sec, nsec = self:time()
  return os.date("!%Y-%m-%dT%H:%M:%S", sec) .. ("." .. ("%09d"):format(nsec)) .. "Z"
end

function M:sysname() return utsname.uname().sysname end
function M:hostname() return utsname.uname().nodename end
function M:uid() return unistd.geteuid() end
function M:pid() return unistd.getpid() end
function M:getenv(name) return os.getenv(name) end

-- File status without following links: { type, mode, ino, dev, size, mtime, mtime_nsec, uid }.
-- type is "dir", "file", "link" or "special". nil and a message when missing.
local function describe(s)
  local kind = stat.S_ISDIR(s.st_mode) ~= 0 and "dir" or stat.S_ISREG(s.st_mode) ~= 0 and "file"
    or stat.S_ISLNK(s.st_mode) ~= 0 and "link" or "special"
  return { type = kind, mode = s.st_mode % 4096, raw_mode = s.st_mode, ino = s.st_ino, dev = s.st_dev,
    size = s.st_size, mtime = s.st_mtime, mtime_nsec = s.st_mtime_nsec or 0, uid = s.st_uid }
end

function M:lstat(path)
  local s, err = stat.lstat(path)
  if not s then return nil, err end
  return describe(s)
end

function M:stat(path)
  local s, err = stat.stat(path)
  if not s then return nil, err end
  return describe(s)
end

function M:exists(path) return stat.lstat(path) ~= nil end

function M:realpath(path) return stdlib.realpath(path) end

-- Names in a directory, without . and .., unsorted.
function M:list(dir)
  local ok, names = pcall(function()
    local out = {}
    for name in dirent.files(dir) do
      if name ~= "." and name ~= ".." then out[#out + 1] = name end
    end
    return out
  end)
  if not ok then return nil, tostring(names) end
  return names
end

-- opts.parents creates missing parents, opts.mode is the octal string or number
-- for new directories (default 755 minus umask). Never follows a link at path.
function M:mkdir(path, opts)
  opts = opts or {}
  local mode = type(opts.mode) == "string" and tonumber(opts.mode, 8) or opts.mode or tonumber("777", 8)
  local function make(p)
    local ok, err, code = stat.mkdir(p, mode)
    if ok then return true end
    if code == errno.EEXIST then
      local s = stat.lstat(p)
      if s and stat.S_ISDIR(s.st_mode) ~= 0 then return true end
      return nil, p .. " exists and is not a directory"
    end
    if code == errno.ENOENT and opts.parents then
      local parent = p:match("^(.+)/[^/]+/*$")
      if parent and parent ~= p then
        local made, why = make(parent)
        if not made then return nil, why end
        return make(p)
      end
    end
    return nil, err
  end
  return make((path:gsub("/+$", "")))
end

function M:umask(mask)
  return stat.umask(type(mask) == "string" and tonumber(mask, 8) or mask)
end

-- Runs fn with the process umask set to mask, then restores it.
function M:with_umask(mask, fn, ...)
  local old = self:umask(mask)
  local result = table.pack(pcall(fn, ...))
  stat.umask(old)
  if not result[1] then error(result[2], 0) end
  return unpack(result, 2, result.n)
end

-- Creates path only if it does not exist yet (O_EXCL), with data and mode.
-- Returns true, or nil, a message and "exists" when it was already there.
function M:create_new(path, data, mode)
  mode = type(mode) == "string" and tonumber(mode, 8) or mode or tonumber("600", 8)
  local fd, err, code = fcntl.open(path, fcntl.O_WRONLY + fcntl.O_CREAT + fcntl.O_EXCL, mode)
  if not fd then return nil, err, code == errno.EEXIST and "exists" or nil end
  local ok, why = self:write_fd(fd, data or "")
  unistd.close(fd)
  if not ok then return nil, why end
  return true
end

-- A new file from a mkstemp template ending in XXXXXX: path, fd.
function M:tempfile(template)
  local fd, path = stdlib.mkstemp(template)
  if not fd then return nil, path end
  return path, fd
end

function M:write_fd(fd, data)
  local pos = 1
  while pos <= #data do
    local n, err = unistd.write(fd, data:sub(pos, pos + 65535))
    if not n then return nil, err end
    pos = pos + n
  end
  return true
end

function M:close_fd(fd) return unistd.close(fd) end
function M:fsync_fd(fd) return unistd.fsync(fd) end

-- Flushes one file or directory to disk.
function M:fsync(path)
  local fd, err = fcntl.open(path, fcntl.O_RDONLY)
  if not fd then return nil, err end
  local ok, why = unistd.fsync(fd)
  unistd.close(fd)
  if not ok then return nil, why end
  return true
end

function M:access(path, how) return unistd.access(path, how or "f") == 0 end

function M:is_executable(path)
  local s = stat.stat(path)
  return s ~= nil and stat.S_ISREG(s.st_mode) ~= 0 and unistd.access(path, "x") == 0
end

-- Absolute path of a program on PATH or in the extra folders, or nil.
function M:which(name, extra)
  if type(name) ~= "string" or name == "" then return nil end
  if name:find("/", 1, true) then return self:is_executable(name) and name or nil end
  for _, dir in ipairs(self.sys.search_dirs(extra)) do
    local path = dir .. "/" .. name
    if self:is_executable(path) then return path end
  end
end

-- Processes --------------------------------------------------------------

local function child_exec(argv, opts, fds, extra)
  -- Runs in the forked child only. Never returns. extra: the parent's pipe
  -- ends, closed here so the child sees EOF when the parent closes its side.
  local ok, err = pcall(function()
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    -- Its own process group, so a timeout reaches the command's children too.
    if opts.detach then unistd.setpid("s") elseif opts.group ~= false then unistd.setpid("p", 0, 0) end
    for target, fd in pairs(fds) do
      if fd ~= target then unistd.dup2(fd, target) end
    end
    for _, fd in pairs(fds) do if fd > 2 then unistd.close(fd) end end
    for _, fd in ipairs(extra or {}) do if fd > 2 then unistd.close(fd) end end
    if opts.umask then stat.umask(type(opts.umask) == "string" and tonumber(opts.umask, 8) or opts.umask) end
    if opts.cwd then assert(unistd.chdir(opts.cwd)) end
    if opts.path ~= false then stdlib.setenv("PATH", opts.path_value) end
    for k, v in pairs(opts.env or {}) do stdlib.setenv(k, v) end
    local args = {}
    for i = 2, #argv do args[#args + 1] = argv[i] end
    args[0] = argv[1]
    local _, why = unistd.execp(opts.program, args)
    error(why or "exec failed", 0)
  end)
  pcall(unistd.write, 2, tostring(err) .. "\n")
  unistd._exit(127)
end

local function prepare(self, argv, opts)
  self.sys.check_argv(argv)
  opts = opts or {}
  local o = {}
  for k, v in pairs(opts) do o[k] = v end
  o.path_value = self.sys.extended_path()
  o.program = self:which(argv[1]) or argv[1]
  return o
end

-- A started process: :write(data), :close_stdin(), :read_line(timeout),
-- :read_all(), :wait(), :kill(sig), :running().
local Process = {}
Process.__index = Process

function M:spawn(argv, opts)
  local o = prepare(self, argv, opts)
  local in_r, in_w = unistd.pipe()
  local out_r, out_w = unistd.pipe()
  local err_r, err_w = unistd.pipe()
  local pid, why = unistd.fork()
  if not pid then
    for _, fd in ipairs({ in_r, in_w, out_r, out_w, err_r, err_w }) do unistd.close(fd) end
    return nil, why
  end
  if pid == 0 then child_exec(argv, o, { [0] = in_r, [1] = out_w, [2] = err_w }, { in_w, out_r, err_r }) end
  unistd.close(in_r); unistd.close(out_w); unistd.close(err_w)
  return setmetatable({ pid = pid, stdin = in_w, stdout = out_r, stderr = err_r,
    out = {}, err = {}, buffer = "" }, Process)
end

function Process:write(data)
  if not self.stdin then return nil, "stdin is closed" end
  return M.write_fd(nil, self.stdin, data)
end

function Process:close_stdin()
  if self.stdin then unistd.close(self.stdin); self.stdin = nil end
end

-- Reads available output for up to timeout seconds; returns false at EOF on both streams.
function Process:pump(timeout)
  local fds = {}
  if self.stdout then fds[self.stdout] = { events = { IN = true } } end
  if self.stderr then fds[self.stderr] = { events = { IN = true } } end
  if not next(fds) then return false end
  local n = poll.poll(fds, math.max(0, math.floor((timeout or 0) * 1000)))
  if n and n > 0 then
    for fd, entry in pairs(fds) do
      local r = entry.revents or {}
      if r.IN or r.HUP or r.ERR then
        local data = unistd.read(fd, 65536)
        if data and #data > 0 then
          if fd == self.stdout then self.buffer = self.buffer .. data; self.out[#self.out + 1] = data
          else self.err[#self.err + 1] = data end
        else
          unistd.close(fd)
          if fd == self.stdout then self.stdout = nil else self.stderr = nil end
        end
      end
    end
  end
  return self.stdout ~= nil or self.stderr ~= nil
end

-- The next line of stdout (without the newline) within timeout seconds, or nil.
function Process:read_line(timeout)
  local deadline = now() + (timeout or 0)
  while true do
    local line, rest = self.buffer:match("^([^\n]*)\n(.*)$")
    if line then self.buffer = rest; return line end
    local left = deadline - now()
    if left <= 0 or not self:pump(left) then return nil end
  end
end

function Process:running()
  if self.status then return false end
  local pid, how, code = wait.wait(self.pid, wait.WNOHANG)
  if pid == self.pid then self.status, self.code = how, code; return false end
  return true
end

-- Signals the command and its children (its process group).
function Process:kill(sig)
  if self:running() then
    if not signal.killpg(self.pid, sig or signal.SIGTERM) then signal.kill(self.pid, sig or signal.SIGTERM) end
  end
end

function Process:wait()
  if not self.status then
    local _, how, code = wait.wait(self.pid)
    self.status, self.code = how, code
  end
  return self.status == "exited" and self.code or 128 + (self.code or 0), self.status
end

function Process:result(timed_out)
  self:close_stdin()
  while self:pump(1) do end
  local code, how = self:wait()
  local stderr = table.concat(self.err)
  if timed_out then stderr = stderr .. (stderr ~= "" and "\n" or "") .. "Timed out" end
  return { ok = how == "exited" and code == 0 and not timed_out, code = code, stdout = table.concat(self.out),
    stderr = stderr, timed_out = timed_out or nil }
end

-- Runs several commands at once. Each item is { argv, opts }; opts.stdin is
-- written in full, opts.timeout (seconds) ends one command with SIGTERM and,
-- two seconds later, SIGKILL. Returns results in order.
function M:run_all(items, shared)
  local procs = {}
  for i, item in ipairs(items) do
    local opts = item[2] or shared or {}
    local p, why = self:spawn(item[1], opts)
    if p then
      p.input, p.sent = opts.stdin or "", 1
      p.deadline = opts.timeout and now() + opts.timeout
      if p.input == "" then p:close_stdin() end
    end
    procs[i] = p or { failed = why }
  end
  local active = true
  while active do
    active = false
    local fds, owners = {}, {}
    for _, p in ipairs(procs) do
      if not p.failed and not p.finished then
        if p.stdin then fds[p.stdin] = { events = { OUT = true } }; owners[p.stdin] = p end
        if p.stdout then fds[p.stdout] = { events = { IN = true } }; owners[p.stdout] = p end
        if p.stderr then fds[p.stderr] = { events = { IN = true } }; owners[p.stderr] = p end
        if not (p.stdin or p.stdout or p.stderr) then p.finished = true else active = true end
      end
    end
    if not active then break end
    local n = poll.poll(fds, 100)
    if n and n > 0 then
      for fd, entry in pairs(fds) do
        local p, r = owners[fd], entry.revents or {}
        if fd == p.stdin and (r.OUT or r.ERR or r.HUP) then
          local wrote = r.OUT and unistd.write(fd, p.input:sub(p.sent, p.sent + 65535))
          if wrote and wrote > 0 then p.sent = p.sent + wrote end
          if not wrote or p.sent > #p.input then p:close_stdin() end
        elseif fd ~= p.stdin and (r.IN or r.HUP or r.ERR) then
          local data = unistd.read(fd, 65536)
          if data and #data > 0 then
            if fd == p.stdout then p.out[#p.out + 1] = data else p.err[#p.err + 1] = data end
          else
            unistd.close(fd)
            if fd == p.stdout then p.stdout = nil else p.stderr = nil end
          end
        end
      end
    end
    local t = now()
    for _, p in ipairs(procs) do
      if not p.failed and not p.finished and p.deadline and t >= p.deadline then
        if not p.timed_out then
          p.timed_out = true
          p:kill(signal.SIGTERM)
          p.deadline = t + 2
        else
          -- Stop waiting on pipes an orphaned grandchild may still hold.
          p:kill(signal.SIGKILL)
          p:close_stdin()
          for _, name in ipairs({ "stdout", "stderr" }) do
            if p[name] then unistd.close(p[name]); p[name] = nil end
          end
          p.finished = true
        end
      end
    end
  end
  local results = {}
  for i, p in ipairs(procs) do
    if p.failed then
      results[i] = { ok = false, code = 127, stdout = "", stderr = tostring(p.failed) }
    else
      if p.timed_out then p:kill(signal.SIGKILL) end
      results[i] = p:result(p.timed_out)
    end
  end
  return results
end

-- One command, like rex.exec: { ok, code, stdout, stderr[, timed_out] }.
function M:run(argv, opts)
  return self:run_all({ { argv, opts or {} } })[1]
end

-- Starts a command that outlives this process: its own session, stdio on
-- /dev/null. Returns once it has started.
function M:detach(argv, opts)
  local o = prepare(self, argv, opts)
  o.detach = true
  local pid, why = unistd.fork()
  if not pid then return nil, why end
  if pid == 0 then
    local ok = pcall(function()
      unistd.setpid("s")
      local grandchild = unistd.fork()
      if grandchild ~= 0 then unistd._exit(0) end
      local null = assert(fcntl.open("/dev/null", fcntl.O_RDWR))
      o.detach = false
      child_exec(argv, o, { [0] = null, [1] = null, [2] = null })
    end)
    unistd._exit(ok and 0 or 127)
  end
  wait.wait(pid)
  return true
end

return M
