-- Git queries plugins need, as argument lists with parsed results. Every call
-- passes --no-optional-locks so a read never blocks or rewrites the index.
local M = {}

local function git(sys_backend, root, args, opts)
  local argv = { "git", "--no-pager", "--no-optional-locks", "-C", root }
  for _, word in ipairs(args) do argv[#argv + 1] = word end
  return sys_backend:run(argv, opts or { timeout = 10 })
end
M.run = git

-- remote.origin.url, or nil when there is none.
function M.origin_url(sys_backend, root)
  local result = git(sys_backend, root, { "config", "--get", "remote.origin.url" })
  return result.ok and result.stdout:match("^%s*(.-)%s*$") or nil
end

-- The repository's root commits (no parents), sorted.
function M.root_commits(sys_backend, root)
  local result = git(sys_backend, root, { "rev-list", "--max-parents=0", "HEAD" })
  if not result.ok then return nil, result.stderr end
  local commits = {}
  for sha in result.stdout:gmatch("%x+") do commits[#commits + 1] = sha end
  table.sort(commits)
  return commits
end

return M
