-- dot.sys backend for Rex's built-in Lua (Lua 5.1, no C modules). See dot/sys.lua.
-- Without Rex (plain Lua, as in toolkit tests) the lookups
-- still work and commands fail with a message.
-- Plain Lua answers what it can (PATH lookup, OS name, uid, hostname); other
-- work runs one program through rex.exec with an argument list, never a shell.
local M = {}
M.__index = M

-- host: the rex table to run commands through (default: the global rex).
function M.new(sys, host)
  return setmetatable({ sys = sys, name = "rex", cache = {}, host = host }, M)
end

function M:rex() return self.host or rex end

local function read(path)
  local file = io.open(path, "r")
  if not file then return nil end
  local data = file:read("*a")
  file:close()
  return data
end

-- True for a readable regular file; directories fail the read.
local function is_file(path)
  local file = io.open(path, "r")
  if not file then return false end
  local ok = file:read(0) ~= nil or file:read("*a") ~= nil
  file:close()
  return ok
end

function M:run(argv, opts)
  self.sys.check_argv(argv)
  local host = self:rex()
  if type(host) ~= "table" or host.exec == nil then
    return { ok = false, code = nil, stdout = "", stderr = "Commands need Rex" }
  end
  local result, err = host.exec(argv, opts or {})
  if not result then
    return { ok = false, code = nil, stdout = "", stderr = tostring(err or "Command failed") }, err
  end
  return result, err
end

-- A background job (rex.exec.start), when Rex offers it.
function M:start(argv, opts)
  self.sys.check_argv(argv)
  local host = self:rex()
  if type(host) ~= "table" or type(host.exec) ~= "table" or not host.exec.start then
    return nil, "Background commands are unavailable"
  end
  return host.exec.start(argv, opts or {})
end

function M:sleep(seconds)
  local host = self:rex()
  if type(host) == "table" and host.sleep then return host.sleep(seconds) end
  local stop = os.clock() + seconds
  repeat until os.clock() >= stop
end
function M:getenv(name) return os.getenv(name) end

-- Absolute path of a program on PATH or in the extra folders, or nil. Plain
-- Lua cannot read the executable bit, so a readable file counts.
function M:which(name, extra)
  if type(name) ~= "string" or name == "" then return nil end
  if name:find("/", 1, true) then return is_file(name) and name or nil end
  local key = "which:" .. name .. ":" .. table.concat(extra or {}, ":")
  if self.cache[key] ~= nil then return self.cache[key] or nil end
  local found = false
  for _, dir in ipairs(self.sys.search_dirs(extra)) do
    if is_file(dir .. "/" .. name) then found = dir .. "/" .. name break end
  end
  self.cache[key] = found
  return found or nil
end

-- The system name if a file tells it, as on macOS and Linux. Otherwise nil: it
-- never runs a command, so a viewer can ask before its first frame.
function M:known_sysname()
  if not self.cache.sysname then
    local kind = read("/proc/sys/kernel/ostype")
    if is_file("/System/Library/CoreServices/SystemVersion.plist") then self.cache.sysname = "Darwin"
    elseif kind then self.cache.sysname = kind:match("%S+") end
  end
  return self.cache.sysname
end

function M:sysname()
  if not self:known_sysname() then
    local result = self:run({ "uname", "-s" }, { timeout = 2 })
    self.cache.sysname = result.ok and (result.stdout:gsub("%s+$", "")) or "unknown"
  end
  return self.cache.sysname
end

-- The host name if a file tells it, as on Linux. Otherwise nil, as on a Mac: it
-- never runs a command, so a frame can ask.
function M:known_hostname()
  if self.cache.host_file == nil then
    local name = read("/proc/sys/kernel/hostname") or read("/etc/hostname")
    self.cache.host_file = name and name:match("^%s*(%S+)") or false
  end
  return self.cache.host_file or self.cache.hostname or nil
end

function M:hostname()
  if not self:known_hostname() and self.cache.hostname == nil then
    local result = self:run({ "hostname" }, { timeout = 2 })
    self.cache.hostname = result.ok and result.stdout:match("^(%S+)") or false
  end
  return self:known_hostname()
end

function M:uid()
  if self.cache.uid == nil then
    local status = read("/proc/self/status")
    local uid = status and tonumber(status:match("\nUid:%s+%d+%s+(%d+)"))
    if not uid then
      local result = self:run({ "id", "-u" }, { timeout = 2 })
      uid = result.ok and tonumber(result.stdout:match("%d+")) or false
    end
    self.cache.uid = uid
  end
  return self.cache.uid or nil
end

-- Names in a directory, without . and .., unsorted.
function M:list(dir)
  local result = self:run({ "ls", "-1A", "--", dir }, { timeout = 5 })
  if not result.ok then return nil, result.stderr end
  local names = {}
  for name in result.stdout:gmatch("[^\n]+") do names[#names + 1] = name end
  return names
end

-- opts.parents creates missing parents; opts.mode (octal string) applies to
-- the directory itself, also when it already exists.
-- With a mode, one install -d run creates the parents and sets the mode on
-- the directory, also when it already exists (GNU and BSD install).
function M:mkdir(path, opts)
  opts = opts or {}
  local argv
  if opts.mode then
    argv = { "install", "-d", "-m", tostring(opts.mode), "--", path }
  else
    argv = { "mkdir", opts.parents and "-p" or nil }
    argv[#argv + 1] = "--"
    argv[#argv + 1] = path
  end
  local result = self:run(argv, { timeout = 5 })
  if not result.ok then return nil, result.stderr end
  return true
end

return M
