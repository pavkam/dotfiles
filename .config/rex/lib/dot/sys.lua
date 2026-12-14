-- dot.sys: one way to reach the operating system from every place plugin code runs.
--
--   local sys = require("dot.sys")
--   local here = sys.at()                 -- this machine, through the best backend
--   here:which("git")                     -- absolute path or nil
--   here:run({ "git", "status" }, { timeout = 5 })
--
-- Backends, picked from the runtime:
--   posix  a plain lua process with luaposix: system calls, processes started
--          directly (fork/exec) with timeouts handled in Lua.
--   rex    Rex's built-in Lua (no C modules): plain Lua where that is enough,
--          rex.exec with an argument list otherwise. Never a shell.
-- Commands are always argument lists. Results look like rex.exec's:
-- { ok, code, stdout, stderr[, timed_out] }.
--
-- Tool-specific knowledge (git, flock, sha256sum, stty, clipboards) lives in
-- dot.tools.*, which call into a backend and never build shell strings.
local sys = {}

-- Every module, for bundling into viewers that run on another Rex host.
sys.modules = {
  "dot.backend", "dot.sys", "dot.sys.posix", "dot.sys.rex",
  "dot.tools.clipboard", "dot.tools.git", "dot.tools.inotify", "dot.tools.lock",
  "dot.tools.sha256", "dot.tools.tty",
}

-- Folders programs are often installed in but that a GUI-started Rex or a
-- non-login SSH command may leave off PATH.
sys.extra_path = { "$HOME/.local/bin", "/opt/homebrew/bin", "/usr/local/bin" }

function sys.extra_dirs()
  local home = os.getenv("HOME") or ""
  local dirs = {}
  for _, dir in ipairs(sys.extra_path) do dirs[#dirs + 1] = (dir:gsub("%$HOME", home)) end
  return dirs
end

-- The directories to search for a program: PATH, then the extra folders.
function sys.search_dirs(extra)
  local dirs, seen = {}, {}
  local function add(dir)
    if dir ~= "" and not seen[dir] then seen[dir] = true; dirs[#dirs + 1] = dir end
  end
  for dir in (os.getenv("PATH") or ""):gmatch("[^:]+") do add(dir) end
  for _, dir in ipairs(extra or sys.extra_dirs()) do add(dir) end
  return dirs
end

-- PATH with the extra folders appended, for child processes.
function sys.extended_path()
  return table.concat(sys.search_dirs(), ":")
end

function sys.check_argv(argv)
  if type(argv) ~= "table" or type(argv[1]) ~= "string" or argv[1] == "" then
    error("Expected a command as a list of words", 3)
  end
  for i = 1, #argv do
    if type(argv[i]) ~= "string" or argv[i]:find("%z") then error("Invalid command argument", 3) end
  end
end

-- Rex (or a test's fake rex) first, then luaposix, else the plain-Lua subset
-- of the rex backend (lookups work, commands report that they cannot run).
local function runtime()
  if type(rex) == "table" and rex.exec ~= nil then return "rex" end
  if pcall(require, "posix.unistd") then return "posix" end
  return "rex"
end

local backends = {}

-- The backend for this machine. name forces one ("posix" or "rex").
function sys.at(name)
  name = name or runtime()
  if name == "posix" and not pcall(require, "posix.unistd") then
    error("Lua module posix.unistd is missing for " .. _VERSION ..
      ". Run ~/.dotfiles/install.sh --rex-only (luarocks install luaposix)", 2)
  end
  if not backends[name] then backends[name] = require("dot.sys." .. name).new(sys) end
  return backends[name]
end

-- A rex backend that runs commands through host (a rex table a plugin was
-- given, or a test's fake) instead of the global rex.
local bound = setmetatable({}, { __mode = "k" })
function sys.bind(host)
  if host == nil or host == rex then return sys.at() end
  if not bound[host] then bound[host] = require("dot.sys.rex").new(sys, host) end
  return bound[host]
end

return sys
