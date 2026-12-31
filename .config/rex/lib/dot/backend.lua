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
--
-- In a viewer nothing may wait, also not the build, the SSH check or the
-- upload before the request. Give the page a request, or bind a target to the
-- exec of a query, effect or mutation:
--
--   page:read_async(backend.request(target, "files", args, { timeout = 30 }), nil, done, true)
--   fetch = function(exec) return backend.run(backend.through(target, exec), "files", args) end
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

-- { sha, b64_path } of the shippable zipapp, built once per process. nil and a
-- reason when it cannot be built. The next call tries again.
local blob
function M.blob(exec)
  if blob then return blob end
  local result = exec({ "python3", M.dir() .. "/build.py" }, { timeout = 30 })
  local sha, encoded
  if result and result.ok then sha, encoded = result.stdout:match("^(%x+) ([^\n]+)") end
  if not sha or not encoded then
    return nil, "Cannot build the Rex backend: " .. tostring(result and result.stderr or "python3 failed")
  end
  blob = { sha = sha, b64_path = encoded }
  return blob
end

local function append(argv, args)
  for _, word in ipairs(args) do argv[#argv + 1] = tostring(word) end
  return argv
end

-- target: { exec = function(argv, opts), host = ui.host, where = place,
-- command_opts = { connect_timeout = … } }. No where: this machine.
local function built(target)
  -- The blob is built on this machine for real, also when exec is a test's fake.
  return M.blob(target.build_exec or function(argv, o) return require("dot.sys").at():run(argv, o) end)
end

local function remote_argv(target, words)
  local host = assert(target.host, "Pass ui.host to reach a remote backend")
  return host.command(target.where, words, target.command_opts)
end

-- Only boot.py's own answer counts, which it gives before any plugin runs: exit
-- 75, nothing on stdout and the marker as the last line. SSH may print a banner
-- or a warning above it. A plugin that just mentions the marker has run.
local function missing(result)
  return result ~= nil and result.code == 75 and (result.stdout or "") == ""
    and ("\n" .. (result.stderr or "")):find("\nrex%-backend%-missing%s*$") ~= nil
end

-- The far side's argv for boot.py with these words, or nil and a reason.
local function boot_argv(target, words)
  local shipped, problem = built(target)
  if not shipped then return nil, problem end
  return remote_argv(target, append({ "python3", "-c", M.boot(), shipped.sha }, words))
end

local function install(target, exec)
  local argv, problem = boot_argv(target, { "--install" })
  if not argv then return nil, problem end
  local data = read(built(target).b64_path)
  if not data then
    blob = nil
    return nil, "Cannot read the built Rex backend"
  end
  local installed, err = exec(argv, { stdin = data, timeout = 60 })
  if not installed or not installed.ok then
    return nil, err or (installed and installed.stderr) or "Cannot install the Rex backend"
  end
  return true
end

local function where_key(where)
  return where.id or (where.ssh and ((where.ssh.dest or "?") .. ":" .. tostring(where.ssh.port or ""))) or tostring(where)
end

-- Hosts known to hold the current blob, so async callers check once.
local ready = {}

-- Makes sure the far side of target.where holds the blob: one round trip the
-- first time per host and process, plus the upload when it is missing.
function M.ensure(target)
  if not target.where then return true end
  local key = where_key(target.where)
  if ready[key] then return true end
  local exec = target.exec or rex.exec
  local argv, problem = boot_argv(target, { "--check" })
  if not argv then return nil, problem end
  local checked, err = exec(argv, { timeout = 15 })
  if missing(checked) then
    local ok, failure = install(target, exec)
    if not ok then return nil, failure end
  elseif not checked or not checked.ok then
    return nil, err or (checked and checked.stderr) or "Cannot reach the Rex backend"
  end
  ready[key] = true
  return true
end

-- The argument list that runs plugin with args, for callers that start the
-- process themselves (rex.exec.start, ui.read_search_json). Remote targets
-- are ensured first.
function M.command(target, plugin, args)
  if not target.where then return append({ "python3", M.dir(), plugin }, args) end
  local ok, problem = M.ensure(target)
  if not ok then return nil, problem end
  return boot_argv(target, append({ plugin }, args))
end

-- target with every step on exec: the build, the look for a live SSH master,
-- the check, the upload and the request.
function M.through(target, exec)
  assert(exec, "Pass the exec of the query, effect or mutation")
  local bound, options = {}, { exec = exec }
  for key, value in pairs(target) do bound[key] = value end
  for key, value in pairs(target.command_opts or {}) do options[key] = value end
  options.exec = exec
  bound.exec, bound.build_exec, bound.command_opts = exec, exec, options
  return bound
end

-- Runs plugin with args and returns exec's result, or nil and a reason. Only
-- boot.py's own answer that the blob is missing, given before the plugin
-- starts, leads to an upload and one more try. So a write never runs twice.
function M.run(target, plugin, args, opts)
  local exec = target.exec or rex.exec
  if not target.where then
    return exec(append({ "python3", M.dir(), plugin }, args), opts)
  end
  local function request()
    local argv, problem = boot_argv(target, append({ plugin }, args))
    if not argv then return nil, problem end
    return exec(argv, opts)
  end
  local result, err = request()
  if missing(result) then
    ready[where_key(target.where)] = nil
    local ok, problem = install(target, exec)
    if not ok then return nil, problem end
    result, err = request()
    if missing(result) then return nil, "The Rex backend could not be installed on that host" end
  end
  if result and result.ok then ready[where_key(target.where)] = true end
  return result, err
end

-- The same run as a function of exec, for page:read_async and
-- ui.read_search_json.
function M.request(target, plugin, args, opts)
  return function(exec) return M.run(M.through(target, exec), plugin, args, opts) end
end

return M
