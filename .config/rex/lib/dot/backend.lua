-- dot.backend: run a plugin's Python backend (.config/rex/backend) where its
-- data lives. See docs/backend.md.
--
--   local backend = require("dot.backend")
--   backend.run({ exec = rex.exec }, "notes", { path, "list" })            -- this machine
--   backend.run({ exec = rex.exec, host = ui.host, where = place }, …)    -- over SSH
--
-- Here (and on another Rex host, which receives the folder in the bundle) it
-- runs python3 <backend folder> <plugin> <args…>. Over SSH it sends only the
-- small boot.py with the blob's SHA; the first call on a host gets exit 75,
-- uploads the SHA-named zipapp once, and retries.
local M = {}

-- Rex's Lua reports the path without the "@" that stock Lua adds.
local here_dir = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/[^/]+$") or "."

-- The backend source folder. A bundled viewer sets M.locate to its cache.
M.locate = nil
function M.dir()
  if M.locate then return M.locate() end
  return here_dir .. "/../../backend"
end

local function read(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local data = file:read("*a")
  file:close()
  return data
end

local boot
function M.boot()
  boot = boot or assert(read(M.dir() .. "/boot.py"), "Cannot read the Rex backend's boot.py")
  return boot
end

-- { sha, b64 } of the shippable zipapp, built once per process.
local blob
function M.blob(exec)
  if blob then return blob end
  local result = exec({ "python3", M.dir() .. "/build.py" }, { timeout = 30 })
  local sha, encoded
  if result and result.ok then sha, encoded = result.stdout:match("^(%x+) ([^\n]+)") end
  if not sha or not encoded then error("Cannot build the Rex backend: " .. tostring(result and result.stderr or "python3 failed"), 0) end
  blob = { sha = sha, b64_path = encoded }
  return blob
end

local function append(argv, args)
  for _, word in ipairs(args) do argv[#argv + 1] = tostring(word) end
  return argv
end

-- target: { exec = function(argv, opts), host = ui.host, where = place,
-- command_opts = { connect_timeout = … } }. No where: this machine.
function M.run(target, plugin, args, opts)
  local exec = target.exec or rex.exec
  if not target.where then
    return exec(append({ "python3", M.dir(), plugin }, args), opts)
  end
  local host, where = assert(target.host, "Pass ui.host to reach a remote backend"), target.where
  -- The blob is built on this machine for real, also when exec is a test's fake.
  local built = M.blob(target.build_exec or function(argv, o) return require("dot.sys").at():run(argv, o) end)
  local function remote(words, run_opts)
    local argv, problem = host.command(where, words, target.command_opts)
    if not argv then return nil, problem end
    return exec(argv, run_opts)
  end
  local result, err = remote(append({ "python3", "-c", M.boot(), built.sha, plugin }, args), opts)
  if result and result.code == 75 and (result.stderr or ""):find("rex-backend-missing", 1, true) then
    local data = assert(read(built.b64_path), "Cannot read the built Rex backend")
    local installed, problem = remote({ "python3", "-c", M.boot(), built.sha, "--install" }, { stdin = data, timeout = 60 })
    if not installed or not installed.ok then
      return installed, problem or (installed and installed.stderr) or "Cannot install the Rex backend"
    end
    result, err = remote(append({ "python3", "-c", M.boot(), built.sha, plugin }, args), opts)
  end
  return result, err
end

return M
