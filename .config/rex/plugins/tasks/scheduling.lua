-- Ready work and repo-relative reservations on the board that owns the claim.
local json = require("json")
local v = require("task_values")
local M = {}

local function scope_key(args)
  local repo, path = args.repo, args.path
  local bad_repo = "repo must be a repository name or a slash-separated repository label"
  if type(repo) ~= "string" or repo == "" then v.fail(bad_repo) end
  for part in (repo .. "/"):gmatch("([^/]*)/") do
    if not part:match("^[A-Za-z0-9_.-]+$") or part == "." or part == ".." then v.fail(bad_repo) end
  end
  if type(path) ~= "string" or path == "" or path:sub(1, 1) == "/" or path:find("\\", 1, true) then
    v.fail("path must be a repo-relative POSIX path or '.' for the repo root")
  end
  if v.has_control(path) then v.fail("path must be a single repo-relative POSIX path") end
  local parts = {}
  for part in path:gmatch("[^/]+") do
    if part == ".." then v.fail("path cannot contain '..'") end
    if part ~= "." then parts[#parts + 1] = part end
  end
  path = #parts > 0 and table.concat(parts, "/") or "."
  if path:match("^[A-Za-z]:") or path == "~" or path:match("^~/") then v.fail("path must be repo-relative") end
  return repo:lower(), path
end

local active = { ["in progress"] = true, ["in review"] = true, integrating = true }
local function holding(item)
  return item and (item.deleted or 0) == 0 and (active[item.status]
    or item.status == "blocked" and (item.owner_block or "") ~= "")
end

local function overlaps(a, b)
  return a == b or a == "." or b == "." or a:sub(1, #b + 1) == b .. "/" or b:sub(1, #a + 1) == a .. "/"
end

local function conflicts(t, task, first_only)
  local wanted, result = {}, {}
  for _, scope in ipairs(t.db.state.task_scopes) do
    if scope.task == task then wanted[#wanted + 1] = scope end
  end
  if #wanted == 0 then return result end
  for _, scope in ipairs(t.db.state.task_scopes) do
    local item = t.db.items[scope.task]
    if scope.task ~= task and holding(item) then
      for _, w in ipairs(wanted) do
        if scope.repo == w.repo and overlaps(scope.path, w.path) then
          local row = v.copy(scope)
          row.project, row.lane, row.status, row.title = item.project, item.lane, item.status, item.title
          local has_owner = (item.owner_block or "") ~= ""
          row.owner_block = has_owner and item.owner_block or item.block_id
          row.owner_agent = (item.owner_agent or "") ~= "" and item.owner_agent or item.agent
          row.owner_pane_name = has_owner and (item.owner_pane_name or "") or (item.pane_name or "")
          result[#result + 1] = row
          if first_only then return result end
          break
        end
      end
    end
  end
  return result
end

function M.check_reservation(t, item)
  if not holding(item) then return end
  local blocker = conflicts(t, item.id, true)[1]
  if blocker then
    v.fail(("File scope conflict with #%d at %s:%s held by %s (%s)"):format(
      blocker.task, blocker.repo, blocker.path, blocker.owner_agent, blocker.owner_block))
  end
end

local function priority_event(event)
  return event.kind == "task" and (event.action == "created" or event.action == "prioritized"
    or event.action == "updated" and (event.changes or {}).priority ~= nil)
end

local function ready_rows(t, args, limit)
  local filters = { effective_status = "todo" }
  for _, k in ipairs({ "project", "lane" }) do
    if args[k] ~= nil then filters[k] = t:item(args[k], { [k] = true }).id end
  end
  if filters.project and filters.lane and t.db.items[filters.lane].project ~= filters.project then
    v.fail("Lane belongs to another project")
  end
  local priority, boundary
  if args.cursor ~= nil then
    local e = t.db.events[v.number(args.cursor, "cursor")]
    if not e or not priority_event(e) or filters.project and e.project ~= filters.project
      or filters.lane and e.lane ~= filters.lane then
      v.fail("Cursor does not belong to this queue")
    end
    priority, boundary = v.scalar(((e.changes or {}).priority or {})[2]) or 0, e.item
  end
  local candidates = t:rows("task", filters)
  table.sort(candidates, function(a, b)
    if a.priority ~= b.priority then return a.priority > b.priority end
    return a.id < b.id
  end)
  local rows = json.array()
  for _, row in ipairs(candidates) do
    if (not boundary or row.priority < priority or row.priority == priority and row.id > boundary)
      and not conflicts(t, row.id, true)[1] then
      rows[#rows + 1] = row
      if #rows == limit then break end
    end
  end
  return rows
end

function M.ready_page(t, args)
  local limit, revision = v.page_size(args), t.db.revision
  if args.revision ~= nil and (math.type(args.revision) ~= "integer" or args.revision ~= revision) then
    v.fail("Queue revision changed. Restart at the first page")
  end
  local rows = ready_rows(t, args, limit + 1)
  local page = { items = rows, count = math.min(limit, #rows), revision = revision }
  if #rows > limit then
    rows[#rows] = nil
    local events = v.events(t.db, rows[limit].id)
    for i = #events, 1, -1 do
      if priority_event(events[i]) then page.next_cursor = events[i].id; break end
    end
    if not page.next_cursor then v.fail("No priority history for queue cursor") end
  end
  return page
end

local function change_scope(t, op, item, args)
  local repo, path = scope_key(args)
  local scopes, found = t.db.state.task_scopes, nil
  local last = t.db.state.scope_floor or 0
  for index, s in ipairs(scopes) do
    last = math.max(last, s.id)
    if s.repo == repo and s.path == path and s.task == item.id then found = index end
  end
  if op == "scope" then
    if found then return end
    local id = v.next_id(last)
    scopes[#scopes + 1] = { id = id, task = item.id, repo = repo, path = path }
    M.check_reservation(t, item)
    t.db.state.scope_floor = id
    t:log(item, op, { repo = v.pair(nil, repo), path = v.pair(nil, path) })
  elseif found then
    table.remove(scopes, found)
    t:log(item, op, { repo = v.pair(repo, nil), path = v.pair(path, nil) })
  end
end

function M.run(t, op, args)
  if op == "queue" or op == "claim" then
    if args.project == nil then v.fail("Specify the project") end
    if op == "queue" then return M.ready_page(t, args) end
    local task = ready_rows(t, args, 1)[1]
    if not task then return { claimed = false } end
    t:change(task, { status = "in progress", owner_block = t.block, owner_agent = t.agent,
      owner_pane_name = t.pane_name }, "claimed")
    t:refresh({ task.id })
    return { claimed = true, task = t:item(task.id) }
  end
  local item = t:item(args.id, { task = true })
  if op == "scopes" then
    local rows = {}
    for _, s in ipairs(t.db.state.task_scopes) do
      if s.task == item.id then rows[#rows + 1] = s end
    end
    return t:page(rows, args)
  elseif op == "conflicts" then
    return t:page(conflicts(t, item.id), args)
  end
  v.version(item, args)
  if op == "prioritize" then
    local priority = args.priority
    if math.type(priority) ~= "integer" or priority < -2147483648 or priority > 2147483647 then
      v.fail("priority must be a signed 32-bit integer")
    end
    t:change(item, { priority = priority }, "prioritized")
  elseif op == "scope" or op == "unscope" then
    change_scope(t, op, item, args)
  else
    v.fail("Unknown scheduling operation")
  end
  return t:item(item.id)
end

return M
