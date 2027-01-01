-- Rows of the start menu: what to list before a search, and what a search finds.
-- Plain Lua on the backend's data, so tests need no Rex.
local M = {}

local function repo_row(repo) return { kind = "repo", group = "folders", id = "repo:" .. repo.path, name = repo.name, repo = repo } end
-- Home is built in and lists with the folders. The menu's own entries belong to a group of theirs.
local function pinned_row(command, index)
  return { kind = "cmd", group = "folders", id = "cmd:" .. index, name = command.name, command = command }
end
local function item_row(command, group, index)
  return { kind = "cmd", group = group.id, id = group.id .. ":" .. index, name = command.name, command = command,
    section = group }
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

-- Panes wide enough put the groups side by side: two groups from this many cells, three from more.
function M.columns_from(groups) return groups == 2 and 120 or 168 end

-- The groups in the order the menu draws them: the menu's own above the repositories, the folders,
-- the sessions, then the menu's own below. Only the ones with rows.
function M.groups(data, sessions)
  local result = {}
  local function custom(position)
    for _, group in ipairs(data.groups or {}) do
      if group.position == position and #group.items > 0 then result[#result + 1] = group end
    end
  end
  custom("top")
  result[#result + 1] = { id = "folders", builtin = true }
  if sessions == nil then sessions = #data.sessions > 0 and data.limits.sessions[2] > 0 end
  if sessions then result[#result + 1] = { id = "sessions", builtin = true } end
  custom("bottom")
  return result
end

-- What to list before a search: the fewest rows the settings ask for, or as many as height rows
-- hold with every entry of the menu in view. More repositories and sessions come before worktrees,
-- up to 3 per repository. width is the pane's, for whether the groups sit side by side.
function M.plan(data, height, width)
  -- The dotfiles come on top of the limits.
  local pinned = data.repos[1] and data.repos[1].pinned and 1 or 0
  local plan = { repos = data.limits.repos[1] + pinned, sessions = data.limits.sessions[1], trees = 0 }
  local most = { repos = math.min(#data.repos, data.limits.repos[2] + pinned),
    sessions = math.min(#data.sessions, data.limits.sessions[2]), trees = 3 }
  local function fits()
    local groups, heights = M.groups(data, math.min(#data.sessions, plan.sessions) > 0), {}
    for i, group in ipairs(groups) do
      local rows = 0
      if group.id == "folders" then
        rows = #data.pinned
        for r = 1, math.min(#data.repos, plan.repos) do
          rows = rows + 1 + math.min(#data.repos[r].worktrees, plan.trees)
        end
      elseif group.id == "sessions" then
        rows = math.min(#data.sessions, plan.sessions)
      else
        rows = #group.items
      end
      heights[i] = rows + 2 -- heading and a blank line
    end
    local n, total, tallest = #groups, #groups - 1, 0 -- a blank line between groups
    for _, h in ipairs(heights) do total, tallest = total + h, math.max(tallest, h) end
    if width and n >= 2 and n <= 3 and width >= M.columns_from(n) then return tallest <= height end
    return total <= height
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

-- The rows in the order the groups are drawn, so the digits run down the screen.
function M.recent(data, plan)
  local rows = {}
  local function custom(group)
    for i, item in ipairs(group.items) do rows[#rows + 1] = item_row(item, group, i) end
  end
  for _, group in ipairs(M.groups(data, plan.sessions > 0 and #data.sessions > 0)) do
    if group.id == "folders" then
      for i, command in ipairs(data.pinned) do rows[#rows + 1] = pinned_row(command, i) end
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
    elseif group.id == "sessions" then
      for i = 1, math.min(#data.sessions, plan.sessions) do rows[#rows + 1] = session_row(data.sessions[i]) end
    else
      custom(group)
    end
  end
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

-- Every repository, worktree, entry and session that matches, best first in each group.
function M.search(data, text)
  local query = text:gsub("%s", "")
  local found = {}
  local function add(group, row, points)
    if not points then return end
    found[group] = found[group] or {}
    table.insert(found[group], { row = row, points = points, order = #found[group] })
  end
  for _, repo in ipairs(data.repos) do
    add("folders", repo_row(repo), score(query, repo.name, repo.folder .. "/" .. repo.name, repo.branch))
    for _, tree in ipairs(repo.worktrees) do
      add("folders", worktree_row(tree, repo), score(query, tree.name, repo.name .. "/" .. tree.name, tree.branch))
    end
  end
  local path = text:match("^%s*(.-)%s*$"):gsub("^~", function() return data.home end)
  for i, command in ipairs(data.pinned) do
    -- A typed folder path beats fuzzy matches in repository paths.
    local exact = command.run == "" and command.cwd == path
    add("folders", pinned_row(command, i), exact and math.huge or M.fuzzy(query, command.name))
  end
  for _, group in ipairs(data.groups or {}) do
    for i, item in ipairs(group.items) do
      local exact = item.run == "" and item.cwd == path
      add(group.id, item_row(item, group, i), exact and math.huge
        or score(query, item.name, item.description, group.title, item.run))
    end
  end
  if data.limits.sessions[2] > 0 then
    for _, session in ipairs(data.sessions) do
      add("sessions", session_row(session), score(query, session.title,
        table.concat({ session.cwd:match("([^/]*)$"), session.branch, session.agent }, " ")))
    end
  end
  local rows = {}
  for _, group in ipairs(M.groups(data, true)) do
    local entries = found[group.id] or {}
    table.sort(entries, function(a, b)
      if a.points ~= b.points then return a.points > b.points end
      return a.order < b.order
    end)
    for _, entry in ipairs(entries) do rows[#rows + 1] = entry.row end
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
