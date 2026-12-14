-- The standalone Lua helpers share these POSIX process and filesystem operations.
require("rocks")
local M = {}

function M.quote(value)
  assert(type(value) == "string" and not value:find("%z"), "Invalid process argument")
  return "'" .. value:gsub("'", "'\\''") .. "'"
end

function M.read(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local data, err = file:read("*a")
  file:close()
  return assert(data, err)
end

local function write(path, data)
  local file = assert(io.open(path, "wb"))
  local ok, err = file:write(data)
  local closed, problem = file:close()
  assert(ok and closed, err or problem)
end

-- Bound SSH calls even when a connected authority stops replying to requests.
local deadline = [[
  seconds=$1; shift
  for tool in timeout gtimeout /opt/homebrew/bin/gtimeout /usr/local/bin/gtimeout; do
    if command -v "$tool" >/dev/null 2>&1; then exec "$tool" -k 2 "$seconds" "$@"; fi
  done
  "$@" <&0 & child=$!
  (sleep "$seconds"; kill "$child" 2>/dev/null; sleep 2; kill -KILL "$child" 2>/dev/null) </dev/null >/dev/null 2>&1 &
  timer=$!
  wait "$child"; status=$?
  kill "$timer" 2>/dev/null
  wait "$timer" 2>/dev/null
  exit "$status"
]]

function M.run(argv, input, timeout)
  if timeout then
    argv = { "sh", "-c", deadline, "tasks-timeout", tostring(timeout), table.unpack(argv) }
  end
  local words = {}
  for _, arg in ipairs(argv) do words[#words + 1] = M.quote(arg) end
  local errors, source = os.tmpname(), nil
  local command = 'export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"; ' .. table.concat(words, " ")
  if input ~= nil then
    source = os.tmpname()
    write(source, input)
    command = command .. " <" .. M.quote(source)
  else
    command = command .. " </dev/null"
  end
  local pipe, why = io.popen(command .. " 2>" .. M.quote(errors), "r")
  local output, ok, reason, status
  if pipe then
    output = pipe:read("*a")
    ok, reason, status = pipe:close()
  end
  local message = M.read(errors)
  os.remove(errors)
  if source then os.remove(source) end
  if not ok then
    message = (message or ""):gsub("%s+$", "")
    return nil, why or (message ~= "" and message or ("Command failed (" .. tostring(status) .. "): " .. argv[1]))
  end
  return output
end

function M.sleep(seconds)
  assert(type(seconds) == "number" and seconds >= 0)
  os.execute(("sleep %.3f"):format(seconds))
end

-- SHA-256 of one file with sha256sum or shasum (one process); nil when neither exists.
local file_hasher
function M.file_digest(path)
  if file_hasher == nil then
    file_hasher = (os.execute("command -v sha256sum >/dev/null 2>&1") == true and { "sha256sum" })
      or (os.execute("command -v shasum >/dev/null 2>&1") == true and { "shasum", "-a", "256" }) or false
  end
  if not file_hasher then return nil end
  local argv = {}
  for _, word in ipairs(file_hasher) do argv[#argv + 1] = word end
  argv[#argv + 1] = path
  local out = M.run(argv)
  return out and out:match("^(%x+)") or nil
end

-- Blocks until something in dir changes or up to seconds pass, with one
-- inotifywait process instead of a sleep process every few hundred ms.
-- Returns false without waiting when inotifywait is unavailable.
local inotify
function M.wait_change(dir, seconds)
  if inotify == nil then inotify = os.execute("command -v inotifywait >/dev/null 2>&1") == true end
  if not inotify or seconds < 1 then return false end
  os.execute(("inotifywait -qq -t %d -e close_write -e moved_to -e create -e delete %s >/dev/null 2>&1")
    :format(math.floor(seconds), M.quote(dir)))
  return true
end

local darwin = (M.run({ "uname", "-s" }) or ""):match("Darwin") ~= nil
local sync = "sync"
if darwin then
  sync = nil
  for _, binary in ipairs({ "/opt/homebrew/bin/gsync", "/usr/local/bin/gsync" }) do
    if os.execute("test -x " .. M.quote(binary)) then sync = binary break end
  end
end

local function flush(path)
  if sync then assert(M.run({ sync, "--", path })) else assert(M.run({ "/bin/sync" })) end
end

function M.atomic(path, data)
  local dir = assert(path:match("^(.*)/[^/]+$"), "Expected a file path")
  local temp = assert(M.run({ "mktemp", dir .. "/.write-XXXXXXXX" })):gsub("\n$", "")
  local ok, why = pcall(function()
    write(temp, data)
    flush(temp)
    assert(os.rename(temp, path))
    flush(dir)
  end)
  if not ok then os.remove(temp); error(why, 0) end
end

-- The OS holds the same advisory lock as older file-board clients. Closing the
-- pipe releases it, including when the requesting Lua process dies unexpectedly.
function M.lock(path, fn)
  local ready = os.tmpname()
  local locker = darwin and { "/usr/bin/lockf", "-k", "-t", "12" } or { "flock", "-x", "-w", "12" }
  local command = table.concat(locker, " ") .. " " .. M.quote(path)
    .. " sh -c " .. M.quote('printf 1 > "$1"; exec cat >/dev/null') .. " sh " .. M.quote(ready)
    .. " || printf 0 > " .. M.quote(ready)
  local holder = assert(io.popen("umask 077; " .. command, "w"))
  local acquired
  for _ = 1, 700 do
    acquired = M.read(ready)
    if acquired and acquired ~= "" then break end
    M.sleep(0.02)
  end
  os.remove(ready)
  if acquired ~= "1" then holder:close(); error("Could not acquire Tasks lock: " .. path, 0) end
  local result = table.pack(pcall(fn))
  holder:close()
  if not result[1] then error(result[2], 0) end
  return table.unpack(result, 2, result.n)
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
