-- The standalone Lua helpers share these POSIX process and filesystem operations,
-- all through dot.sys (luaposix): commands start directly from argument lists,
-- never through a shell.
require("rocks")
do
  -- dot.* lives in lib/ beside the plugins, or beside this file in a bundled copy.
  local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
  for _, dir in ipairs({ here .. "/../../lib", here }) do
    if not package.path:find(dir .. "/?.lua", 1, true) then package.path = dir .. "/?.lua;" .. package.path end
  end
end
local sys = require("dot.sys")
local lock = require("dot.tools.lock")
local sha256_tool = require("dot.tools.sha256")
local inotify = require("dot.tools.inotify")
local M = {}

local os_ = sys.at("posix")
M.os = os_

function M.read(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local data, err = file:read("*a")
  file:close()
  return assert(data, err)
end

local function message(result, argv)
  local text = (result.stderr or ""):gsub("%s+$", "")
  if text ~= "" then return text end
  return "Command failed (" .. tostring(result.code) .. "): " .. argv[1]
end

-- stdout of argv, or nil and a message. input is written to stdin; timeout in
-- seconds ends the command (and its children) with TERM, then KILL.
function M.run(argv, input, timeout)
  local result = os_:run(argv, { stdin = input, timeout = timeout })
  if not result.ok then return nil, message(result, argv) end
  return result.stdout
end

-- Several commands at once; each item is { argv, input, timeout }. Returns
-- the dot.sys results ({ ok, code, stdout, stderr }) in order.
function M.run_all(items)
  local jobs = {}
  for i, item in ipairs(items) do jobs[i] = { item[1], { stdin = item[2], timeout = item[3] } } end
  return os_:run_all(jobs)
end

-- Starts argv in its own session, detached from this process.
function M.detach(argv, opts) return os_:detach(argv, opts) end

function M.sleep(seconds) os_:sleep(seconds) end
function M.hostname() return os_:hostname() end
function M.sysname() return os_:sysname() end
function M.lstat(path) return os_:lstat(path) end
function M.which(name) return os_:which(name) end
function M.pid() return os_:pid() end
function M.cwd() return assert(os_:realpath(".")) end

function M.is_dir(path)
  local s = os_:stat(path)
  return s ~= nil and s.type == "dir"
end

function M.is_link(path)
  local s = os_:lstat(path)
  return s ~= nil and s.type == "link"
end

-- mkdir -p; mode (octal string) applies to directories it creates.
function M.mkdir(path, mode)
  return os_:mkdir(path, { parents = true, mode = mode })
end

-- SHA-256 of one file with sha256sum or shasum (one process); nil when neither exists.
function M.file_digest(path)
  local ok, digest = pcall(sha256_tool.file, os_, path)
  return ok and digest or nil
end

-- Blocks until something in dir changes or up to seconds pass, with one
-- inotifywait process instead of a sleep process every few hundred ms.
-- Returns false without waiting when inotifywait is unavailable.
function M.wait_change(dir, seconds)
  return inotify.wait(os_, dir, seconds)
end

-- Replaces path with data: a temporary file beside it, flushed, renamed over
-- path, then the directory flushed, so a crash leaves the old or new copy.
function M.atomic(path, data)
  local dir = assert(path:match("^(.*)/[^/]+$"), "Expected a file path")
  local temp, fd = os_:tempfile(dir .. "/.write-XXXXXXXX")
  if not temp then error("Cannot create a temporary file in " .. dir .. ": " .. tostring(fd), 0) end
  local ok, why = pcall(function()
    assert(os_:write_fd(fd, data))
    assert(os_:fsync_fd(fd))
    os_:close_fd(fd)
    fd = nil
    assert(os.rename(temp, path))
    assert(os_:fsync(dir))
  end)
  if not ok then
    if fd then os_:close_fd(fd) end
    os.remove(temp)
    error(why, 0)
  end
end

-- Flushes a file or directory to disk.
function M.fsync(path) return os_:fsync(path) end

function M.realpath(path) return os_:realpath(path) end
function M.list(dir) return os_:list(dir) end

-- The OS holds the same advisory lock as older file-board clients (flock(1)
-- or lockf(1)). The lock goes with the helper process, so it is released
-- even when this Lua process dies unexpectedly.
function M.lock(path, fn)
  return lock.with(os_, path, fn, { wait = 12 })
end

function M.expand(path)
  if path == "~" or path:sub(1, 2) == "~/" then return assert(os.getenv("HOME")) .. path:sub(2) end
  return path
end

function M.uuid(text)
  if type(text) ~= "string" then return false end
  local a,b,c,d,e = text:match("^(%x+)%-(%x+)%-(%x+)%-(%x+)%-(%x+)$")
  return a and #a == 8 and #b == 4 and #c == 4 and #d == 4 and #e == 12
end

function M.block(id)
  return type(id) == "string" and id:sub(1,6) == "block:" and M.uuid(id:sub(7))
end

function M.cli(fn)
  local ok, value = pcall(fn)
  if not ok then
    io.stderr:write(tostring(value), "\n")
    os.exit(1)
  end
  io.write(require("json").encode(value), "\n")
end

return M
