-- One request runs against one locked board snapshot. The caller commits on success.
local json = require("json")
local v = require("task_values")
local scheduling = require("scheduling")
local timeline = require("timeline")
local coordination = require("coordination")
local M = {}
local Tracker = {}
Tracker.__index = Tracker

local function set(words)
  local out = {}
  for word in words:gmatch("%S+") do out[word] = true end
  return out
end

local kinds = set("project lane task comment")
local branches = set("project lane task")
local tasks = { task = true }
local projects = { project = true }
local closed = set("done cancelled superseded")
local active = { ["in progress"] = true, ["in review"] = true, integrating = true }
local statuses = { backlog = true, todo = true, blocked = true }
for key in pairs(closed) do statuses[key] = true end
for key in pairs(active) do statuses[key] = true end

local fields = "title description color icon status superseded_by"
local editable = set(fields)
local paging = "limit cursor"
local options = {
  create = "kind parent " .. fields, update = "id version " .. fields, delete = "id version",
  depend = "id requires", undepend = "id requires", get = "id", list = "kind parent project lane status " .. paging,
  dependencies = "id " .. paging, history = "id " .. paging, event = "id live",
  timeline = "id actor_event " .. paging, search = "id tab actor_event query hide_finished " .. paging,
  screen = "id tab since since_watch folded actor_event timeout hide_finished " .. paging,
  revision = "id since timeout",
  claim = "project lane", queue = "project lane revision " .. paging, prioritize = "id priority version",
  scope = "id repo path version", unscope = "id repo path version", scopes = "id " .. paging,
  conflicts = "id " .. paging,
  watch = "id since", unwatch = "id", watches = paging, inbox = paging, wait = "timeout " .. paging,
  ack = "cursor project", attach = "id location kind title description version", detach = "id artifact version",
  artifacts = "id " .. paging, coordinate = "id version", uncoordinate = "id version", brief = "project " .. paging,
  remind = "project due delay description", reminders = "project " .. paging, cancel_reminder = "id",
}
for op, keys in pairs(options) do options[op] = set(keys) end
local writes = set("create update delete depend undepend claim prioritize scope unscope watch unwatch ack "
  .. "attach detach coordinate uncoordinate remind cancel_reminder")
local scheduled = set("claim queue prioritize scope unscope scopes conflicts")
local coordinated = set("watch unwatch watches inbox wait ack attach detach artifacts coordinate uncoordinate brief")
local reminders = set("remind reminders cancel_reminder")

function M.is_write(op) return writes[op] == true end

local function actor(db, block, agent, pane_name)
  if pane_name == nil then pane_name = "" end
  return setmetatable({ db = db, block = block or "", agent = agent or "",
    pane_name = v.clean(pane_name, "pane_name") }, Tracker)
end

function M.new(db, block, agent, pane_name)
  -- A restored item can predate priority, ownership, and snapshot pane names.
  for _, row in pairs(db.items) do
    for key, default in pairs(v.defaults) do
      if row[key] == nil then row[key] = default end
    end
    if row.kind == "task" and row.status == "" then row.status = "backlog" end
  end
  for _, key in ipairs({ "dependencies", "task_scopes", "reminders" }) do
    if db.state[key] == nil then db.state[key] = json.array() end
  end
  return actor(db, block, agent, pane_name)
end

function Tracker:item(id, allowed, archived)
  local row = self.db.items[v.number(id, "id")]
  if not row or not (allowed or kinds)[row.kind] or row.deleted ~= 0 and not archived then
    v.fail("No matching item #" .. id)
  end
  return v.copy(row)
end

local function matches(row, filters)
  for key, value in pairs(filters) do
    if row[key] ~= value then return false end
  end
  return true
end

function Tracker:rows(kind, filters)
  local rows = {}
  for _, row in pairs(self.db.items) do
    if row.kind == kind and row.deleted == 0 and (not filters or matches(row, filters)) then
      rows[#rows + 1] = v.copy(row)
    end
  end
  return rows
end

local function timestamp()
  -- %N is available on GNU and recent BSD date. Older systems still emit a
  -- correctly formatted UTC timestamp, with the precision of their wall clock.
  local stamp = require("tasks_system").run({ "/bin/date", "-u", "+%Y-%m-%dT%H:%M:%S.%NZ" })
  local milliseconds = stamp and stamp:match("^(%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d%.%d%d%d)%d*Z")
  return milliseconds and milliseconds .. "Z" or os.date("!%Y-%m-%dT%H:%M:%S.000Z")
end

function Tracker:log(row, action, changes)
  local id = v.next_id(self.db.revision)
  local event = { project = row.project, lane = row.lane, parent = row.parent, kind = row.kind,
    id = id, item = row.id, action = action, agent = self.agent, pane_name = self.pane_name,
    block_id = self.block, changes = changes, at = timestamp() }
  v.add_event(self.db, event)
  local target = self.db.items[row.id]
  target.version, target.block_id, target.agent, target.pane_name = id, self.block, self.agent, self.pane_name
  return id
end

function Tracker:change(item, values, action)
  local row = self.db.items[item.id]
  local changes = {}
  for key, value in pairs(values) do
    if row[key] ~= v.scalar(value) then changes[key] = v.pair(row[key], value) end
  end
  if not next(changes) then return false end
  for key, pair in pairs(changes) do row[key] = v.scalar(pair[2]) end
  if changes.status or changes.owner_block then scheduling.check_reservation(self, row) end
  self:log(row, action, changes)
  return true
end

local function status(value)
  if value == "superseeded" then return "superseded" end
  if not statuses[value] then
    v.fail("status must be one of backlog, blocked, cancelled, done, in progress, in review, integrating, superseded, todo")
  end
  return value
end

function Tracker:fields(args, item)
  local out = {}
  for key, value in pairs(args) do
    if editable[key] then
      if key == "status" or key == "superseded_by" then
        if item.kind ~= "task" then v.fail(key .. " applies only to tasks") end
        if key == "status" then out.status = status(value)
        else out.superseded_by = self:item(value, tasks).id end
      else
        if item.kind == "comment" and key ~= "description" then v.fail("Comments use description for the body") end
        out[key] = v.clean(value, key)
      end
    end
  end
  if item.kind == "comment" then
    if v.trim(out.description or item.description or "") == "" then v.fail("A comment needs a body") end
  elseif (out.title or item.title or "") == "" then
    v.fail("A title is required")
  end
  if item.kind == "task" then
    if (out.status or item.status) == "superseded" then
      if not (out.superseded_by or item.superseded_by) then v.fail("A superseded task needs superseded_by") end
    elseif out.superseded_by then
      v.fail("Set status to superseded when specifying superseded_by")
    else
      out.superseded_by = json.null
    end
  end
  return out
end

local file_fields = set(fields .. " parent project lane priority")
function Tracker:record_file_edit(row, new)
  local previous, changes = {}, {}
  if not new then
    for _, e in ipairs(v.events(self.db, row.id)) do
      for key, pair in pairs(e.changes or {}) do
        if file_fields[key] then previous[key] = v.scalar(pair[2]) end
      end
    end
  end
  for key in pairs(file_fields) do
    if row[key] ~= previous[key] then changes[key] = v.pair(previous[key], row[key]) end
  end
  local text = { description = row.description }
  if row.kind ~= "comment" then text.title, text.icon, text.color = row.title, row.icon, row.color end
  self:fields(text, row)
  if row.kind == "task" then
    self:fields({ status = status(row.status) }, row)
    if row.superseded_by then self:item(row.superseded_by, tasks, true) end
    scheduling.check_reservation(self, row)
  end
  local author = self
  if new then
    author = actor(self.db, row.block_id ~= "" and row.block_id or "files",
      row.agent ~= "" and row.agent or "File edit", row.pane_name)
  end
  author:log(row, new and "created" or "updated", changes)
end

local function cancel_reminders(db, project)
  for _, r in ipairs(db.state.reminders) do
    if r.project == project and r.status == "scheduled" then r.status = "cancelled" end
  end
end

function Tracker:archive_file(id, index)
  local row = v.copy(v.defaults)
  for _, e in ipairs(v.events(self.db, id)) do
    for key, pair in pairs(e.changes or {}) do
      if v.defaults[key] ~= nil or key == "superseded_by" then row[key] = v.scalar(pair[2]) end
    end
  end
  row.id, row.kind, row.project = id, index[2], v.scalar(index[3])
  row.lane, row.parent, row.title, row.deleted = v.scalar(index[4]), v.scalar(index[5]), index[6], 1
  self.db.items[id] = row
  if row.kind == "project" then cancel_reminders(self.db, id) end
  self:log(row, "deleted", { deleted = v.pair(0, 1) })
  local state = self.db.state
  state.removed_files = state.removed_files or {}
  state.removed_files[tostring(id)] = v.item_record(row)
end

local function sorted_ids(items)
  local ids = {}
  for id in pairs(items) do ids[#ids + 1] = id end
  table.sort(ids)
  return ids
end

-- Directed edges point to inputs. Project prerequisites also constrain each
-- task, while lane/project completion depends on children in the opposite direction.
function Tracker:inputs()
  local items, edges, inherited = self.db.items, {}, {}
  for id in pairs(items) do edges[id] = {} end
  local function link(dependent, row, relation)
    local list = edges[dependent]
    list[#list + 1] = { row = row, relation = relation }
  end
  for _, d in ipairs(self.db.state.dependencies) do
    local dep, req = items[d.dependent], items[d.prerequisite]
    if dep and req and dep.deleted == 0 and req.deleted == 0 then
      link(dep.id, req, "requires")
      if dep.kind == "project" then
        local list = inherited[dep.id] or {}
        list[#list + 1] = req
        inherited[dep.id] = list
      end
    end
  end
  for _, row in pairs(items) do
    if row.deleted == 0 then
      if row.kind == "lane" or row.kind == "task" then link(row.parent, row, "child") end
      if row.kind == "task" then
        for _, req in ipairs(inherited[row.project] or {}) do link(row.id, req, "project requires") end
      end
      local replacement = items[row.superseded_by]
      if replacement and replacement.deleted == 0 then link(row.id, replacement, "replacement") end
    end
  end
  return edges
end

local function recompute(t, item, links)
  if item.deleted ~= 0 or item.kind == "comment" then return end
  local total, completed, unmet, waiting = 0, 0, false, false
  for _, link in ipairs(links) do
    local row = link.row
    if link.relation == "child" then
      total = total + 1
      if closed[row.effective_status] then completed = completed + 1 end
    elseif link.relation == "replacement" then
      waiting = row.satisfied == 0
    elseif row.satisfied == 0 then
      unmet = true
    end
  end
  local state = item.status
  if item.kind == "project" or item.kind == "lane" then
    state = total > 0 and completed == total and "done" or "open"
  end
  if unmet and (item.kind == "project" or not closed[state]) then state = "unmet prerequisites" end
  local satisfied = state == "done" or state == "superseded" and not waiting
  t:change(item, { effective_status = state, satisfied = satisfied and 1 or 0,
    total = total, completed = completed }, "state")
end

function Tracker:refresh(roots)
  local edges = self:inputs()
  local ids = sorted_ids(self.db.items)
  local affected, count, dependents, ready = {}, {}, {}, {}
  for _, id in ipairs(roots) do affected[id] = true end
  for _, id in ipairs(ids) do
    local links = edges[id]
    count[id] = #links
    if #links == 0 then ready[#ready + 1] = id end
    for _, link in ipairs(links) do
      local other = link.row.id
      local list = dependents[other] or {}
      list[#list + 1] = id
      dependents[other] = list
    end
  end
  -- Validate the entire graph before emitting any derived state events.
  local index = 1
  while index <= #ready do
    local id = ready[index]
    index = index + 1
    for _, dependent in ipairs(dependents[id] or {}) do
      if affected[id] then affected[dependent] = true end
      count[dependent] = count[dependent] - 1
      if count[dependent] == 0 then ready[#ready + 1] = dependent end
    end
  end
  if #ready ~= #ids then v.fail("This change creates a dependency cycle") end
  for _, id in ipairs(ready) do
    if affected[id] then recompute(self, self.db.items[id], edges[id]) end
  end
end

function Tracker:create(args)
  local kind = args.kind
  if not kinds[kind] then v.fail("Choose project, lane, task or comment") end
  local row = v.copy(v.defaults)
  row.kind, row.block_id, row.agent = kind, self.block, self.agent
  if kind == "project" then
    if args.parent ~= nil then v.fail("A project has no parent") end
  else
    local parents = { lane = projects, task = { lane = true }, comment = branches }
    local parent = self:item(args.parent, parents[kind])
    row.parent, row.project, row.lane = parent.id, parent.project, parent.lane
  end
  if kind == "task" then row.status = "backlog" end
  for key, value in pairs(self:fields(args, row)) do row[key] = v.scalar(value) end
  if kind == "task" and active[row.status] then
    row.owner_block, row.owner_agent, row.owner_pane_name = self.block, self.agent, self.pane_name
  end
  local last = self.db.state.item_floor or 0
  for id in pairs(self.db.items) do last = math.max(last, id) end
  row.id = v.next_id(last)
  if kind == "project" or kind == "lane" then row[kind] = row.id end
  self.db.items[row.id] = row
  local changes = {}
  for key, value in pairs(row) do
    if value ~= "" and value ~= 0 then changes[key] = v.pair(nil, value) end
  end
  self:log(row, "created", changes)
  if kind ~= "comment" then self:refresh({ row.id }) end
  return self:item(row.id)
end

function Tracker:delete_project(item)
  if item.kind ~= "project" then v.fail("Only projects can be deleted") end
  local db, pid, affected = self.db, item.id, {}
  cancel_reminders(db, pid)
  for id, links in pairs(self:inputs()) do
    if db.items[id].project ~= pid then
      for _, link in ipairs(links) do
        if link.row.project == pid then affected[#affected + 1] = id; break end
      end
    end
  end
  local links = json.array()
  for _, link in ipairs(db.state.dependencies) do
    local dep, req = db.items[link.dependent], db.items[link.prerequisite]
    if dep and req and req.project == pid and dep.project ~= pid and dep.deleted == 0 then
      self:log(dep, "undepend", { requires = v.pair(req.id, nil) })
    else
      links[#links + 1] = link
    end
  end
  db.state.dependencies = links
  for _, id in ipairs(sorted_ids(db.items)) do
    local row = db.items[id]
    if row.project == pid and row.deleted == 0 then self:change(row, { deleted = 1 }, "deleted") end
  end
  self:refresh(affected)
  return { deleted = pid }
end

local function update(t, item, args)
  local has_field
  for key in pairs(args) do if editable[key] then has_field = true; break end end
  if not has_field then v.fail("Specify a field to update") end
  local values = t:fields(args, item)
  local state = values.status
  if state == "todo" or state == "backlog" or state == "blocked" and closed[item.status] then
    values.owner_block, values.owner_agent, values.owner_pane_name = "", "", ""
  elseif active[state] and (item.owner_block == "" or closed[item.status]) then
    values.owner_block, values.owner_agent, values.owner_pane_name = t.block, t.agent, t.pane_name
  end
  if t:change(item, values, "updated") and (args.status or args.superseded_by) then t:refresh({ item.id }) end
end

local function dependency(t, item, op, args)
  if item.kind ~= "task" and item.kind ~= "project" then v.fail("Dependencies belong to tasks or projects") end
  local req = t:item(args.requires, { [item.kind] = true }).id
  local links, found = t.db.state.dependencies, nil
  for i, link in ipairs(links) do
    if link.dependent == item.id and link.prerequisite == req then found = i; break end
  end
  if op == "depend" then
    if found then return end
    links[#links + 1] = { dependent = item.id, prerequisite = req }
    t:log(item, op, { requires = v.pair(nil, req) })
  else
    if not found then return end
    table.remove(links, found)
    t:log(item, op, { requires = v.pair(req, nil) })
  end
  local roots = { item.id }
  if item.kind == "project" then
    for _, task in ipairs(t:rows("task", { project = item.id })) do roots[#roots + 1] = task.id end
  end
  t:refresh(roots)
end

function Tracker:mutate(op, args)
  if op == "create" then return self:create(args) end
  local item = self:item(args.id)
  v.version(item, args)
  if op == "delete" then return self:delete_project(item) end
  if op == "update" then update(self, item, args) else dependency(self, item, op, args) end
  return self:item(item.id)
end

local function ascending(a, b) return a.id < b.id end
local function descending(a, b) return a.id > b.id end

function Tracker:page(rows, args, newest, order)
  local limit = v.page_size(args)
  local before = order or (newest and descending or ascending)
  local boundary
  if args.cursor ~= nil then
    local cursor = v.number(args.cursor, "cursor")
    boundary = order and self:item(cursor, nil, true) or { id = cursor }
  end
  local selected, result = {}, json.array()
  for _, row in ipairs(rows) do
    if not boundary or before(boundary, row) then selected[#selected + 1] = row end
  end
  table.sort(selected, before)
  for i = 1, math.min(limit, #selected) do result[i] = v.copy(selected[i]) end
  local page = { items = result, count = #result }
  if #selected > limit then page.next_cursor = result[limit].id end
  return page
end

local function visible(row, args)
  return not args.hide_finished or not closed[row.effective_status]
end

function Tracker:listing(args)
  if not kinds[args.kind] then v.fail("Specify the kind to list") end
  local filters = {}
  for _, key in ipairs({ "parent", "project", "lane" }) do
    if args[key] ~= nil then filters[key] = v.number(args[key], key) end
  end
  if args.status ~= nil then
    local state = args.status == "superseeded" and "superseded" or args.status
    if not statuses[state] and state ~= "open" and state ~= "unmet prerequisites" then v.fail("Unknown status") end
    filters.effective_status = state
  end
  local rows = {}
  for _, row in ipairs(self:rows(args.kind, filters)) do
    if visible(row, args) then rows[#rows + 1] = row end
  end
  return self:page(rows, args, args.kind == "comment")
end

function Tracker:projects(args)
  local rows = {}
  for _, row in ipairs(self:rows("project")) do
    if visible(row, args) then rows[#rows + 1] = row end
  end
  local page = self:page(rows, args, false, function(a, b)
    if closed[a.effective_status] ~= closed[b.effective_status] then return not closed[a.effective_status] end
    return a.id > b.id
  end)
  coordination.mark_watches(self, page.items)
  return page
end

function Tracker:scoped_events(args)
  local events = v.events(self.db)
  if args.id == nil then return events end
  local item = self:item(args.id, nil, true)
  local container = item.kind == "lane" or item.kind == "project"
  local rows = {}
  for _, e in ipairs(events) do
    if container and e[item.kind] == item.id or not container and (e.parent == item.id or e.item == item.id) then
      rows[#rows + 1] = e
    end
  end
  return rows
end

function Tracker:history(args)
  local page = self:page(self:scoped_events(args), args, true)
  for i, event in ipairs(page.items) do page.items[i] = v.event_record(event) end
  return page
end

function Tracker:prerequisites(item)
  local rows = {}
  for _, link in ipairs(self:inputs()[item.id]) do
    if link.relation == "requires" or link.relation == "project requires" then
      local r = link.row
      rows[#rows + 1] = { id = r.id, kind = r.kind, title = r.title, effective_status = r.effective_status,
        satisfied = r.satisfied, relation = link.relation }
    end
  end
  return rows
end

function Tracker:dependencies(args)
  return self:page(self:prerequisites(self:item(args.id, { task = true, project = true })), args)
end

function Tracker:activity(item)
  local comments = self:page(self:rows("comment", { parent = item.id }), { limit = 2 }, true)
  if comments.count > 0 then
    item.recent_comments = json.array()
    for _, r in ipairs(comments.items) do
      local body, truncated = v.prefix(r.description, 240)
      item.recent_comments[#item.recent_comments + 1] = { agent = r.agent, block_id = r.block_id,
        pane_name = r.pane_name, body = body, truncated = truncated or nil }
    end
  end
  item.recent_history = json.array()
  for _, e in ipairs(self:history({ id = item.id, limit = 2 }).items) do
    local change = e.changes.effective_status or e.changes.status or {}
    local state = v.scalar(change.after)
    item.recent_history[#item.recent_history + 1] = { action = e.action, kind = e.kind, item = e.item,
      agent = e.agent, block_id = e.block_id, pane_name = e.pane_name, at = e.at,
      status = state ~= "" and state or nil }
  end
end

function Tracker:tree_properties(item)
  if item.effective_status == "unmet prerequisites" then
    local first, count = nil, 0
    for _, r in ipairs(self:prerequisites(item)) do
      if r.satisfied == 0 then
        count = count + 1
        if not first or r.kind == "task" and first.kind == "project" or r.kind == first.kind and r.id < first.id then
          first = r
        end
      end
    end
    if first then item.blocker = { id = first.id, kind = first.kind, title = v.prefix(first.title, 160), count = count } end
  end
  if item.kind == "project" then item.coordinator = v.nullable(coordination.coordinator(self, item.id)) end
  self:activity(item)
end

local function tree_order(a, b)
  if a.project ~= b.project then return a.project < b.project end
  if a.lane ~= b.lane then return (a.lane or 0) < (b.lane or 0) end
  if a.kind ~= b.kind then return a.kind ~= "task" end
  return a.id < b.id
end

function Tracker:tree(args, project)
  local folded = {}
  local fold_list = args.folded
  if fold_list == nil then fold_list = "" end
  for token in v.clean(fold_list, "folded"):gmatch("[^,]+") do
    local digits = v.trim(token):match("^%+?(%d+)$")
    folded[v.number(digits and tonumber(digits), "folded ID")] = true
  end
  local rows, last_child = {}, {}
  for _, row in pairs(self.db.items) do
    if row.kind ~= "comment" and row.deleted == 0 and (not project or row.project == project) and visible(row, args)
      and not (row.kind ~= "project" and folded[row.project] or row.kind == "task" and folded[row.lane]) then
      rows[#rows + 1] = row
      if row.parent then last_child[row.parent] = math.max(last_child[row.parent] or 0, row.id) end
    end
  end
  if args.cursor ~= nil then
    local cursor = self:item(args.cursor, branches, true)
    if project and cursor.project ~= project then v.fail("Cursor belongs to another project") end
  end
  local result = self:page(rows, args, false, tree_order)
  local first = result.items[1]
  if first and first.kind ~= "project" then
    result.context = json.array({ self:item(first.project) })
    if first.kind == "task" then result.context[2] = self:item(first.lane) end
  end
  for _, group in ipairs({ result.context or {}, result.items }) do
    for _, item in ipairs(group) do
      self:tree_properties(item)
      if item.parent then item.last_child = last_child[item.parent] == item.id end
    end
    coordination.mark_watches(self, group)
  end
  return result
end

local search_keys = { "title", "description", "kind", "id", "effective_status", "agent", "owner_agent",
  "pane_name", "owner_pane_name", "at", "block_id", "action", "changes", "summary", "detail", "subject_title",
  "category", "notification", "path", "repo", "location", "relation" }

local function contains(text, needle)
  return v.casefold(text):find(needle, 1, true) ~= nil
end

-- History and inbox searches include the displayed dictionary text. Preserve
-- searches such as "'after': 'done'" and "'before': None" across the port.
local function search_literal(value)
  if value == json.null then return "None" end
  if type(value) == "boolean" then return value and "True" or "False" end
  if type(value) == "string" then
    local quote = value:find("'", 1, true) and not value:find('"', 1, true) and '"' or "'"
    local escaped = value:gsub("\\", "\\\\"):gsub(quote, "\\" .. quote)
    escaped = escaped:gsub("[%z\1-\31\127]", function(c)
      return ({ ["\n"] = "\\n", ["\t"] = "\\t", ["\r"] = "\\r" })[c] or ("\\x%02x"):format(c:byte())
    end)
    return quote .. escaped .. quote
  end
  if type(value) ~= "table" then return tostring(value) end
  local parts = {}
  if json.is_array(value) then
    for _, entry in ipairs(value) do parts[#parts + 1] = search_literal(entry) end
    return "[" .. table.concat(parts, ", ") .. "]"
  end
  if getmetatable(value) ~= nil then return tostring(value) end
  local keys = sorted_ids(value)
  if #keys == 2 and value.before ~= nil and value.after ~= nil then keys = { "before", "after" }
  elseif #keys == (value.watch and 3 or 2) and value.subject ~= nil and value.direct ~= nil then
    keys = { "subject", "direct", value.watch and "watch" }
  end
  for _, key in ipairs(keys) do parts[#parts + 1] = search_literal(key) .. ": " .. search_literal(value[key]) end
  return "{" .. table.concat(parts, ", ") .. "}"
end

function Tracker:search(args)
  local needle = v.casefold(v.trim(v.clean(args.query, "query")))
  if needle == "" then v.fail("Enter a search query") end
  if args.tab == "tree" then
    local project = args.id ~= nil and self:item(args.id, projects).id
    local rows = {}
    for _, row in pairs(self.db.items) do
      local subject = row.kind == "comment" and self.db.items[row.parent] or row
      if row.deleted == 0 and (not project or row.project == project) and visible(subject, args) then
        local text = table.concat({ row.kind, "#" .. row.id, row.title, row.description, row.effective_status,
          row.agent, row.owner_agent, row.pane_name, row.owner_pane_name }, " ")
        if contains(text, needle) then rows[#rows + 1] = row end
      end
    end
    local result = self:page(rows, args)
    for _, item in ipairs(result.items) do self:tree_properties(item) end
    coordination.mark_watches(self, result.items)
    return result
  end
  -- Each tab has its own visibility and continuation rules. Its first batch
  -- of hits may be many pages beyond the current viewport.
  local page = v.copy(args)
  page.query = nil
  repeat
    local data = self:screen(page)
    if data.deleted then v.fail("Record was deleted") end
    local hits = json.array()
    for _, row in ipairs(data.items or {}) do
      for _, key in ipairs(search_keys) do
        local value = v.scalar(row[key])
        if value ~= nil and value ~= false and value ~= 0 then
          local text = type(value) == "table" and search_literal(value) or tostring(value)
          if contains(text, needle) then hits[#hits + 1] = row; break end
        end
      end
    end
    if #hits > 0 or not data.next_cursor then return { items = hits, count = #hits, next_cursor = data.next_cursor } end
    page.cursor = data.next_cursor
  until false
end

function Tracker:revision(args)
  local revision = self.db.revision
  local result = { revision = revision }
  if args.since ~= nil then
    if math.type(args.since) ~= "integer" or args.since < 0 then v.fail("since must be a nonnegative event ID") end
    if args.since < revision then
      local e = timeline.page(self, { id = args.id, limit = 1 }, args.since).items[1]
      if e then
        result.activity = { id = e.id, agent = e.agent, pane_name = e.pane_name, summary = e.summary,
          subject_id = e.subject_id, subject_title = e.subject_title }
      end
    end
  end
  return result
end

function Tracker:screen(args)
  local revision = self:revision(args)
  local _, watch_revision = coordination.watch_state(self)
  if watch_revision ~= 0 then revision.watch_revision = watch_revision end
  if args.since == revision.revision and (args.since_watch or 0) == watch_revision then return revision end
  local page = { limit = args.limit, cursor = args.cursor }
  local header
  if args.id ~= nil then
    header = self:item(args.id, nil, true)
    if header.deleted ~= 0 then revision.deleted = true; return revision end
    page.id = header.id
  end
  local tab = args.tab
  if tab == nil then tab = not header and "tree" or header.kind == "comment" and "details" or "work" end
  local project_view = not header or header.kind == "project"
  local result
  if tab == "projects" and not header then
    result = self:projects(args)
  elseif tab == "tree" and project_view then
    result = self:tree(args, header and header.id)
  elseif tab == "ready" and project_view then
    page.project = header and header.id
    result = scheduling.ready_page(self, page)
    coordination.mark_watches(self, result.items)
  elseif (tab == "scopes" or tab == "conflicts") and header then
    result = scheduling.run(self, tab, page)
  elseif tab == "inbox" and project_view then
    page.project = header and header.id
    result = coordination.notification_page(self, page)
  elseif tab == "artifacts" and header then
    result = coordination.run(self, "artifacts", page)
  elseif tab == "details" and header then
    self:activity(header)
    result = {}
  elseif tab == "timeline" then
    page.actor_event = args.actor_event
    result = timeline.page(self, page)
  elseif tab == "history" then
    result = self:history(page)
  elseif tab == "dependencies" then
    result = self:dependencies(page)
  else
    if tab == "comments" and header then
      page.kind = "comment"
    elseif tab == "work" and (not header or header.kind ~= "comment") then
      local child_kind = { project = "lane", lane = "task", task = "comment" }
      page.kind = header and child_kind[header.kind] or "project"
    else
      v.fail("Unknown view")
    end
    page.parent, page.hide_finished = header and header.id, args.hide_finished
    result = self:listing(page)
  end
  for key, value in pairs(revision) do result[key] = value end
  if header then
    coordination.mark_watches(self, { header })
    if header.kind == "project" then header.coordinator = v.nullable(coordination.coordinator(self, header.id)) end
    result.item = header
  end
  return result
end

function Tracker:read(op, args)
  if op == "get" then
    local item = self:item(args.id)
    if item.kind == "project" then item.coordinator = v.nullable(coordination.coordinator(self, item.id)) end
    return item
  elseif op == "event" then
    local row = self.db.events[v.number(args.id, "id")]
    if not row then v.fail("No matching history entry") end
    local event = v.event_record(row)
    if args.live then event.revision = self.db.revision end
    return event
  elseif op == "timeline" then return timeline.page(self, args)
  elseif op == "list" then return self:listing(args)
  elseif op == "dependencies" then return self:dependencies(args)
  elseif op == "history" then return self:history(args)
  elseif op == "revision" then return self:revision(args)
  elseif op == "screen" then return self:screen(args)
  elseif op == "search" then return self:search(args)
  end
  v.fail("Unknown read operation")
end

local function is_item(row)
  return type(row) == "table" and kinds[row.kind] and row.id ~= nil and row.version ~= nil and row.deleted ~= nil
end

local function response(result)
  if is_item(result) then return v.item_record(result) end
  for _, key in ipairs({ "item", "task" }) do
    if is_item(result[key]) then result[key] = v.item_record(result[key]) end
  end
  for _, rows in ipairs({ result.items or {}, result.context or {} }) do
    for i, row in ipairs(rows) do
      if is_item(row) then rows[i] = v.item_record(row) end
    end
  end
  return result
end

function Tracker:run(request)
  if type(request) ~= "table" or request == json.null or json.is_array(request) then v.fail("Expected a JSON object") end
  local op = request.op
  if not options[op] then v.fail("Choose an operation: " .. table.concat(sorted_ids(options), ", ")) end
  local args = v.copy(request)
  args.op = nil
  local unknown = {}
  for key in pairs(args) do
    if not options[op][key] then unknown[#unknown + 1] = tostring(key) end
  end
  if #unknown > 0 then
    table.sort(unknown)
    v.fail("Unknown field for " .. op .. ": " .. table.concat(unknown, ", "))
  end
  if args.limit ~= nil then v.page_size(args) end
  for _, key in ipairs({ "cursor", "id", "actor_event" }) do
    if args[key] ~= nil then v.number(args[key], key) end
  end
  for _, key in ipairs({ "folded", "tab" }) do
    if args[key] ~= nil then v.clean(args[key], key) end
  end
  for _, key in ipairs({ "hide_finished", "live" }) do
    if args[key] ~= nil and type(args[key]) ~= "boolean" then v.fail(key .. " must be a boolean") end
  end
  if args.since_watch ~= nil and (math.type(args.since_watch) ~= "integer" or args.since_watch < 0) then
    v.fail("since_watch must be a nonnegative watch revision")
  end
  if args.timeout ~= nil and (math.type(args.timeout) ~= "integer" or args.timeout < 0 or args.timeout > 60) then
    v.fail("timeout must be 0 through 60 seconds")
  end
  if M.is_write(op) then
    if type(self.block) ~= "string" or not self.block:match("^block:.") then
      v.fail("A mutation needs its originating Rex block")
    end
    self.agent = v.clean(self.agent, "agent")
  end
  local result
  if reminders[op] then result = require("reminders").run(self, op, args)
  elseif scheduled[op] then result = scheduling.run(self, op, args)
  elseif coordinated[op] then result = coordination.run(self, op, args)
  elseif M.is_write(op) then result = self:mutate(op, args)
  else result = self:read(op, args) end
  return response(result)
end

return M
