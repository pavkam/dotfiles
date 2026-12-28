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

-- What to list before a search: the fewest rows the settings ask for, or as many as height rows
-- hold with every command in view. More repositories and sessions come before worktrees, up to
-- 3 per repository.
function M.plan(data, height, side_by_side)
  -- The dotfiles come on top of the limits.
  local pinned = data.repos[1] and data.repos[1].pinned and 1 or 0
  local plan = { repos = data.limits.repos[1] + pinned, sessions = data.limits.sessions[1], trees = 0 }
  local most = { repos = math.min(#data.repos, data.limits.repos[2] + pinned),
    sessions = math.min(#data.sessions, data.limits.sessions[2]), trees = 3 }
  local function fits()
    local folders, sessions = #data.commands, math.min(#data.sessions, plan.sessions)
    for i = 1, math.min(#data.repos, plan.repos) do
      folders = folders + 1 + math.min(#data.repos[i].worktrees, plan.trees)
    end
    folders, sessions = folders + 2, sessions > 0 and sessions + 2 or 0 -- headings
    if side_by_side then return math.max(folders, sessions) <= height end
    return folders + (sessions > 0 and sessions + 1 or 0) <= height
  end
  local function grow(part)
    if plan[part] >= most[part] then return false end
    plan[part] = plan[part] + 1
    if fits() then return true end
    plan[part] = plan[part] - 1
    return false
  end
  local more
  repeat
    more = grow("repos")
    more = grow("sessions") or more
  until not more
  repeat until not grow("trees")
  return plan
end

-- Home, the planned repositories (the dotfiles first) with their worktrees, commands, then sessions.
function M.recent(data, plan)
  local rows = {}
  local function commands(pinned)
    for i, command in ipairs(data.commands) do
      if (command.pinned or false) == pinned then rows[#rows + 1] = command_row(command, i) end
    end
  end
  commands(true)
  for i = 1, math.min(#data.repos, plan.repos) do
    local repo = data.repos[i]
    rows[#rows + 1] = repo_row(repo)
    local shown = math.min(#repo.worktrees, plan.trees)
    for j = 1, shown do
      local row = worktree_row(repo.worktrees[j], repo, j == shown and "└ " or "├ ")
      if j == shown and #repo.worktrees > shown then row.more = #repo.worktrees - shown end
      rows[#rows + 1] = row
    end
  end
  commands(false)
  for i = 1, math.min(#data.sessions, plan.sessions) do rows[#rows + 1] = session_row(data.sessions[i]) end
  -- Before the first scan the numbers would move under the user's finger.
  return data.scanned and number(rows) or rows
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
  if data.limits.sessions[2] > 0 then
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

-- The folder whose agent a row opens with. Worktrees share their repository's. Commands and
-- sessions bring their own, so they have none.
function M.folder(row)
  if row.kind == "session" or row.kind == "cmd" and row.command.run ~= "" then return nil end
  return row.kind == "cmd" and row.command.cwd or (row.parent or row.repo).path
end

-- What the backend needs to open a row.
function M.choice(row)
  if row.kind == "session" then
    return { kind = "session", agent = row.session.agent, id = row.session.id, cwd = row.session.cwd }
  elseif row.kind == "cmd" then
    return { kind = "cmd", cwd = row.command.cwd, run = row.command.run }
  end
  return { kind = "repo", path = row.repo.path, repo = M.folder(row) }
end

return M
