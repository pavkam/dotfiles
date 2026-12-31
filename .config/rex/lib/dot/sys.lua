-- dot.sys: one way to reach the operating system from every place plugin code runs.
--
--   local sys = require("dot.sys")
--   local here = sys.at()                 -- this machine, through the best backend
--   here:which("git")                     -- absolute path or nil
--   here:run({ "git", "status" }, { timeout = 5 })
--
-- The backend (dot.sys.rex) serves Rex's built-in Lua (no C modules): plain
-- Lua where that is enough, rex.exec with an argument list otherwise. Never a
-- shell. Outside Rex (plain-Lua tests) lookups work and commands report that
-- they need Rex. Work on a pane's machine belongs in the Python backend
-- (dot.backend), not here.
-- Commands are always argument lists. Results look like rex.exec's:
-- { ok, code, stdout, stderr[, timed_out] }.
--
-- Tool-specific knowledge (stty, clipboards, inotifywait) lives in
-- dot.tools.*, which call into a backend and never build shell strings.
local sys = {}

-- Every module, for bundling into viewers that run on another Rex host.
sys.modules = {
  "dot.backend", "dot.sys", "dot.sys.rex",
  "dot.tools.clipboard", "dot.tools.inotify", "dot.tools.tty",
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

-- Text of any origin as one line that a terminal shows and never obeys. Control
-- and broken bytes read as \x1b, so that a path can still be recognised.
local function hex(byte) return ("\\x%02x"):format(byte:byte()) end
function sys.printable(text)
  return (tostring(text):gsub("[%z\1-\31\127-\255][\128-\191]*", function(bytes)
    local lead, second, n = bytes:byte(1), bytes:byte(2), #bytes
    if n == 2 and lead >= 194 and lead <= 223 and (lead ~= 194 or second >= 160) then return bytes end
    if n == 3 and lead >= 224 and lead <= 239 and (lead ~= 224 or second >= 160)
      and (lead ~= 237 or second < 160) then return bytes end
    if n == 4 and lead >= 240 and lead <= 244 and (lead ~= 240 or second >= 144)
      and (lead ~= 244 or second < 144) then return bytes end
    return (bytes:gsub(".", hex))
  end))
end

-- Leaves a message on the terminal after the viewer has closed, one line each.
function sys.report(lines, out)
  for _, line in ipairs(lines) do (out or io.stderr):write(sys.printable(line), "\n") end
end

local backend

-- The backend for this machine.
function sys.at()
  backend = backend or require("dot.sys.rex").new(sys)
  return backend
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
