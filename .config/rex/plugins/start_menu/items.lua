-- Rows of the start menu: what to list before a search, and what a search finds.
-- Plain Lua on the backend's data, so tests need no Rex.
local M = {}

local function repo_row(repo) return { kind = "repo", group = "folders", id = "repo:" .. repo.path, name = repo.name, repo = repo } end
local function command_row(command, index)
  return { kind = "cmd", group = "folders", id = "cmd:" .. index, name = command.name, command = command }
end
local function session_row(session)
  return { kind = "session", group = "sessions", id = "session:" .. session.agent .. ":" .. session.id,
    name = session.title, session = session }
end
local function worktree_row(tree, parent, guide)
  return { kind = "worktree", group = "folders", id = "repo:" .. tree.path, name = tree.name, repo = tree,
    parent = parent, guide = guide }
end

-- 1-9 open the first rows; worktrees have no number.
local function number(rows)
  local n = 0
  for _, row in ipairs(rows) do
    if row.kind ~= "worktree" and n < 9 then n = n + 1; row.key = tostring(n) end
  end
  return rows
end

-- Recent repositories with up to trees worktrees each, then commands, then sessions.
function M.recent(data, trees)
  local rows = {}
  for i = 1, math.min(#data.repos, data.limits.repos) do
    local repo = data.repos[i]
    rows[#rows + 1] = repo_row(repo)
    local shown = math.min(#repo.worktrees, trees)
    for j = 1, shown do
      local row = worktree_row(repo.worktrees[j], repo, j == shown and "└ " or "├ ")
      if j == shown and #repo.worktrees > shown then row.more = #repo.worktrees - shown end
      rows[#rows + 1] = row
    end
  end
  for i, command in ipairs(data.commands) do rows[#rows + 1] = command_row(command, i) end
  for i = 1, math.min(#data.sessions, data.limits.sessions) do rows[#rows + 1] = session_row(data.sessions[i]) end
  return number(rows)
end

-- The most worktrees per repository (3 at most) that fit in height rows with the headings.
function M.worktrees_that_fit(data, height, side_by_side)
  for trees = 3, 1, -1 do
    local folders, sessions = 0, 0
    for _, row in ipairs(M.recent(data, trees)) do
      if row.group == "folders" then folders = folders + 1 else sessions = sessions + 1 end
    end
    local below = not side_by_side and sessions > 0 and sessions + 3 or 0
    if folders + 2 + below <= height then return trees end
  end
  return 0
end

-- fzf-style subsequence score, or nil. Rewards runs and word starts.
function M.fuzzy(query, text)
  local q, t = query:lower(), text:lower()
  if q == "" then return 0 end
  local best
  local start = t:find(q:sub(1, 1), 1, true)
  while start do
    local at, first, last, score = start, start, nil, 0
    for i = 1, #q do
      at = t:find(q:sub(i, i), at, true)
      if not at then return best end -- later starts can't match either
      score = score + 10
      if last and at == last + 1 then score = score + 8 end
      local before, here = text:sub(at - 1, at - 1), text:sub(at, at)
      if at == 1 or before:find("^[^%w\128-\255]") or (here:find("%u") and before:find("%l")) then score = score + 6 end
      last, at = at, at + 1
    end
    score = score - (last - first + 1 - #q) - math.floor((first - 1) / 4)
    if not best or score > best then best = score end
    start = t:find(q:sub(1, 1), start + 1, true)
  end
  return best
end

-- The name first; the other fields count for less.
local function score(query, name, ...)
  local best = M.fuzzy(query, name)
  if best then return best end
  for _, other in ipairs({ ... }) do
    local found = M.fuzzy(query, other)
    if found and (not best or found - 15 > best) then best = found - 15 end
  end
  return best
end

-- Every repository, worktree, command and session that matches, best first in each group.
function M.search(data, text)
  local query = text:gsub("%s", "")
  if query == "" then return M.recent(data, 0) end
  local folders, sessions = {}, {}
  local function add(rows, row, points)
    if points then rows[#rows + 1] = { row = row, points = points, order = #rows } end
  end
  for _, repo in ipairs(data.repos) do
    add(folders, repo_row(repo), score(query, repo.name, repo.folder .. "/" .. repo.name, repo.branch))
    for _, tree in ipairs(repo.worktrees) do
      add(folders, worktree_row(tree, repo), score(query, tree.name, repo.name .. "/" .. tree.name, tree.branch))
    end
  end
  local path = text:match("^%s*(.-)%s*$"):gsub("^~", function() return data.home end)
  for i, command in ipairs(data.commands) do
    -- A typed folder path beats fuzzy matches in repository paths.
    local exact = command.run == "" and command.cwd == path
    add(folders, command_row(command, i), exact and math.huge or M.fuzzy(query, command.name))
  end
  if data.limits.sessions > 0 then
    for _, session in ipairs(data.sessions) do
      add(sessions, session_row(session), score(query, session.title,
        table.concat({ session.cwd:match("([^/]*)$"), session.branch, session.agent }, " ")))
    end
  end
  local rows = {}
  for _, found in ipairs({ folders, sessions }) do
    table.sort(found, function(a, b)
      if a.points ~= b.points then return a.points > b.points end
      return a.order < b.order
    end)
    for _, entry in ipairs(found) do rows[#rows + 1] = entry.row end
  end
  return rows
end

-- What the backend needs to open a row.
function M.choice(row)
  if row.kind == "session" then
    return { kind = "session", agent = row.session.agent, id = row.session.id, cwd = row.session.cwd }
  elseif row.kind == "cmd" then
    return { kind = "cmd", cwd = row.command.cwd, run = row.command.run }
  end
  return { kind = "repo", path = row.repo.path }
end

return M
