local system = require("system")
local M = {}

function M.root(directory)
  local path = directory or os.getenv("REX_TASK_REPOSITORY") or "."
  assert(type(path) == "string" and path ~= "", "Expected a repository directory")
  path = system.expand(path)
  -- Physical pwd handles symlinked directories and /var vs /private/var on macOS.
  local listing = system.run({ "sh", "-c", [=[
    CDPATH= cd -P -- "$1" || exit 1
    base=$(pwd -P)
    while :; do
      if [ -d .tasks ]; then pwd -P; exit; fi
      [ -e .git ] && break
      [ "$(pwd -P)" = / ] && { printf '%s\n' "$base"; exit; }
      cd .. || exit 1
    done
    git -C "$base" worktree list --porcelain -z
  ]=], "sh", path })
  assert(listing, "Board directory does not exist: " .. path)
  return listing:match("^worktree ([^%z]+)%z") or listing:gsub("\n$", "")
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
