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

return M
