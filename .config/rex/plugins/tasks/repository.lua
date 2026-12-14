local system = require("tasks_system")
local rocks = require("rocks")
local stdlib = rocks.require("posix.stdlib", "luaposix")
local path = rocks.require("pl.path", "penlight")
local file = rocks.require("pl.file", "penlight")
local M = {}

local function absolute(value, base)
  return path.isabs(value) and value or path.join(base, value)
end

-- The main worktree of the Git checkout containing dir (a physical path), or nil
-- outside Git. A linked worktree's .git file names its private git directory,
-- whose commondir file points at the shared .git directory of the main worktree.
local function main_worktree(dir)
  local current = dir
  while true do
    local dotgit = path.join(current, ".git")
    if path.isdir(dotgit) then return current end
    if path.isfile(dotgit) then
      local gitdir = (file.read(dotgit) or ""):match("^gitdir:%s*(.-)%s*$")
      local common = gitdir and file.read(path.join(absolute(gitdir, current), "commondir"))
      -- No commondir: a submodule or another single-worktree layout.
      if not common then return current end
      common = absolute(common:match("^%s*(.-)%s*$"), absolute(gitdir, current))
      common = stdlib.realpath(common) or path.normpath(common)
      -- A bare repository's worktrees share the repository directory itself.
      return path.basename(common) == ".git" and path.dirname(common) or common
    end
    local parent = path.dirname(current)
    if parent == current then return nil end
    current = parent
  end
end

-- The directory holding the board for directory (default: $REX_TASK_REPOSITORY
-- or the working directory). Inside Git it is always the main worktree, so
-- subdirectories and linked worktrees share one board even when a checkout
-- carries its own .tasks copy. Outside Git it is the nearest directory above
-- with a .tasks board, else the directory itself.
function M.root(directory)
  local wanted = directory or os.getenv("REX_TASK_REPOSITORY") or "."
  assert(type(wanted) == "string" and wanted ~= "", "Expected a repository directory")
  wanted = system.expand(wanted)
  -- realpath resolves symlinks and /var vs /private/var on macOS.
  local dir, problem = stdlib.realpath(wanted)
  if dir and not path.isdir(dir) then dir, problem = nil, "Not a directory" end
  if not dir then error(("Cannot resolve the board for %s: %s"):format(wanted, problem), 0) end
  local main = main_worktree(dir)
  if main then return main end
  local current = dir
  while not path.isdir(path.join(current, ".tasks")) do
    local parent = path.dirname(current)
    if parent == current then return dir end
    current = parent
  end
  return current
end

function M.portable(dir)
  local path, home = M.root(dir), assert(os.getenv("HOME"))
  if path == home or path:sub(1,#home+1) == home.."/" then return "~"..path:sub(#home+1) end
  return path
end

function M.board(dir)
  return M.root(dir):gsub("/$", "") .. "/.tasks"
end

-- Repository identity for cross-host boards: clones of one repository on any
-- host map to the same key. Additive: nothing above depends on it.

-- "git@GitHub.com:Org/Repo.git", "ssh://git@github.com:22/Org/Repo",
-- "https://user:token@github.com/Org/Repo/" all become "github.com/Org/Repo".
-- Local paths become "file:/abs/path". Returns nil for an empty value.
function M.normalize_origin(url)
  if type(url) ~= "string" then return nil end
  url = url:match("^%s*(.-)%s*$")
  if url == "" then return nil end
  local host, path
  local scheme, rest = url:match("^(%a[%w+.-]*)://(.*)$")
  if scheme and scheme:lower() == "file" then
    path = rest
  elseif scheme then
    local authority
    authority, path = rest:match("^([^/]*)(.*)$")
    host = authority:gsub("^.*@", ""):gsub(":%d*$", "")
  elseif url:match("^[^/:]+:[^/]") or url:match("^[^/:]+:/[^/]") then
    -- scp-like: [user@]host:path (a Windows drive letter would need a scheme)
    host, path = url:match("^([^:]+):(.*)$")
    host = host:gsub("^.*@", "")
  else
    path = url
  end
  path = path:gsub("/+", "/"):gsub("/$", ""):gsub("%.git$", ""):gsub("/$", "")
  if not host then return "file:" .. path end
  path = path:gsub("^/", ""):gsub("^~/", "")
  return host:lower() .. "/" .. path
end

-- { origin, root, path, key } for the checkout containing dir. key prefers
-- origin + root commit, then the root commit alone, then the home-relative
-- path (the board each host used before identities existed).
function M.identity(dir)
  local root = M.root(dir)
  local origin = M.normalize_origin(system.run({ "git", "-C", root, "config", "--get", "remote.origin.url" }))
  local roots = system.run({ "git", "-C", root, "rev-list", "--max-parents=0", "HEAD" })
  local commit
  for line in (roots or ""):gmatch("%x+") do
    if #line >= 40 and (not commit or line < commit) then commit = line end
  end
  local portable = M.portable(root)
  local key = origin and commit and ("git:" .. origin .. "#" .. commit)
    or commit and ("root:" .. commit) or ("path:" .. portable)
  return { origin = origin, root = commit, path = portable, key = key }
end

return M
