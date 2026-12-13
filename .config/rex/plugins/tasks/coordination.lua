-- Per-block subscriptions and read positions, project coordinators, and artifacts.
local json = require("json")
local v = require("task_values")
local timeline = require("timeline")
local M = {}

local projects = { project = true }
local scopes = { project = true, lane = true, task = true }
local ancestors = { "item", "parent", "lane", "project" }
local identity = { "block_id", "agent", "pane_name" }

local function rows(db, name)
  local state = db.state
  if not v.scalar(state[name]) then state[name] = json.array() end
  return state[name]
end

local function find(list, key, value, other, match)
  for i, row in ipairs(list) do
    if row[key] == value and (not other or row[other] == match) then return row, i end
  end
end

local function next_id(list)
  local last = 0
  for _, row in ipairs(list) do last = math.max(last, row.id) end
  return v.next_id(last)
end

function M.ensure_watcher(db, block)
  local list = rows(db, "watchers")
  local row = find(list, "block_id", block)
  if not row then
    row = { block_id = block, acknowledged = 0, revision = 0 }
    list[#list + 1] = row
  end
  return row
end

function M.watch_state(t)
  local w = find(rows(t.db, "watchers"), "block_id", t.block) or {}
  return w.acknowledged or 0, w.revision or 0
end

local function watches(t)
  local by_item = {}
  for _, row in ipairs(rows(t.db, "watches")) do
    if row.block_id == t.block then by_item[row.item] = row end
  end
  return by_item
end

function M.mark_watches(t, items)
  local watched = watches(t)
  for _, row in ipairs(items) do row.watching = watched[row.id] ~= nil end
end

function M.set_watch(t, id, enabled, since)
  local list = rows(t.db, "watches")
  local old, index = find(list, "item", id, "block_id", t.block)
  if since == nil or since == json.null then since = t.db.revision end
  if enabled and (math.type(since) ~= "integer" or since < 0 or since > t.db.revision) then
    error("since must be a committed event cursor from zero through the current revision", 0)
  end
  if enabled ~= (old ~= nil) then
    if enabled then
      list[#list + 1] = { id = next_id(list), block_id = t.block, item = id, starts_after = since }
    else
      table.remove(list, index)
    end
    local w = M.ensure_watcher(t.db, t.block)
    w.revision = (w.revision or 0) + 1
  end
  return { id = id, watching = enabled }
end

local function deliveries(t)
  local result = {}
  for _, delivery in ipairs(rows(t.db, "reminder_deliveries")) do
    if delivery.block_id == t.block then result[delivery.event] = true end
  end
  return result
end

local function matching_watch(event, watched)
  for _, k in ipairs(ancestors) do
    local w = watched[event[k]]
    if w and (w.starts_after or 0) < event.id then return w end
  end
end

local function inbox(t, args, with_context)
  if not t.block or t.block == "" then error("An inbox needs an originating Rex block", 0) end
  local acknowledged = M.watch_state(t)
  local positions = {}
  for _, p in ipairs(rows(t.db, "project_read_positions")) do
    if p.block_id == t.block then positions[p.project] = p.acknowledged end
  end
  local watched, delivered = watches(t), deliveries(t)
  local events = {}
  for _, e in ipairs(v.events(t.db)) do
    if e.id > math.max(acknowledged, positions[e.project] or 0) and (not args.project or e.project == args.project)
        and (delivered[e.id] or matching_watch(e, watched)) then
      events[#events + 1] = e
    end
  end
  local page = t:page(events, args)
  for i, row in ipairs(page.items) do
    local e = v.event_record(row)
    page.items[i] = e
    if with_context then
      local subject_id = row.item
      if row.kind == "comment" then
        subject_id = row.parent or (t.db.items[row.item] or {}).parent or row.item
      end
      local subject = t.db.items[subject_id] or row
      local notice = {
        direct = delivered[e.id] == true,
        subject = { id = subject_id, kind = subject.kind, title = timeline.title_at(t.db, subject_id, e.id) },
      }
      local match = matching_watch(row, watched)
      local scope = match and t.db.items[match.item]
      if scope then
        notice.watch = { id = scope.id, kind = scope.kind, title = timeline.excerpt(scope.title) }
      end
      e.notification = notice
    end
  end
  page.acknowledged = acknowledged
  return page
end

function M.notification_page(t, args)
  return inbox(t, args, true)
end

local function acknowledge(t, args)
  local cursor = v.number(args.cursor, "cursor")
  local current = M.watch_state(t)
  local positions = rows(t.db, "project_read_positions")
  local project, position
  if args.project ~= nil then
    project = t:item(args.project, projects).id
    position = find(positions, "project", project, "block_id", t.block)
    current = math.max(current, position and position.acknowledged or 0)
  end
  if cursor <= current then return { acknowledged = current } end
  local event = t.db.events[cursor]
  if not event or (project and event.project ~= project)
      or not (deliveries(t)[cursor] or matching_watch(event, watches(t))) then
    error("Acknowledge a matching inbox event ID", 0)
  end
  local w = M.ensure_watcher(t.db, t.block)
  w.revision = (w.revision or 0) + 1
  if not project then
    w.acknowledged = cursor
  elseif position then
    position.acknowledged = cursor
  else
    positions[#positions + 1] = { block_id = t.block, project = project, acknowledged = cursor }
  end
  return { acknowledged = cursor }
end

function M.coordinator(t, project)
  local row = find(rows(t.db, "coordinators"), "project", project)
  if not row then return json.null end
  return { agent = row.agent or "", block_id = row.block_id or "", pane_name = row.pane_name or "" }
end

local function assign_coordinator(t, args, enabled)
  local project = t:item(args.id, projects)
  v.version(project, args)
  local current = M.coordinator(t, project.id)
  if current ~= json.null and current.block_id ~= t.block and args.version == nil then
    error(("Coordinated by %s (%s). Pass the current project version to take over"):format(current.agent, current.block_id), 0)
  end
  local new = json.null
  if enabled then
    new = { agent = t.agent, block_id = t.block, pane_name = t.pane_name or "" }
    M.set_watch(t, project.id, true)
  end
  local changes, changed = {}, false
  for _, k in ipairs(identity) do
    local before, after
    if current ~= json.null then before = current[k] end
    if new ~= json.null then after = new[k] end
    if before ~= after then changed = true end
    if (before and before ~= "") or (after and after ~= "") then changes["coordinator_" .. k] = v.pair(before, after) end
  end
  if changed then
    local list = rows(t.db, "coordinators")
    local _, index = find(list, "project", project.id)
    if index then table.remove(list, index) end
    if enabled then
      local record = v.copy(new)
      record.project = project.id
      list[#list + 1] = record
    end
    t:log(project, "coordinator", changes)
  end
  return { project = project.id, coordinator = new }
end

local function brief(t, args)
  local project = t:item(args.project, projects)
  local lanes = t:page(t:rows("lane", { project = project.id }), args)
  for i, row in ipairs(lanes.items) do
    local lane = v.item_record(row)
    lanes.items[i] = lane
    lane.statuses = {}
    for _, task in ipairs(t:rows("task", { lane = lane.id })) do
      local status = task.effective_status or task.status or "backlog"
      lane.statuses[status] = (lane.statuses[status] or 0) + 1
    end
  end
  lanes.project, lanes.coordinator, lanes.version = project.id, M.coordinator(t, project.id), project.version
  return lanes
end

local function text_field(value, key)
  if type(value) ~= "string" then error(key .. " must be text", 0) end
  if key == "description" then return value end
  value = v.trim(value)
  if value == "" or v.has_control(value) then
    error(key .. " must be nonempty single-line text", 0)
  end
  return value
end

local function removed(row)
  return row.removed == 1 or row.removed == true
end

local function artifact_record(row)
  local record = v.copy(row)
  record.title, record.kind = row.title or row.location, row.kind or "link"
  record.description, record.pane_name = row.description or "", row.pane_name or ""
  record.removed = row.removed or 0
  return record
end

local function artifact(t, op, args)
  local item = t:item(args.id, scopes)
  local list = rows(t.db, "artifacts")
  if op == "artifacts" then
    local visible = {}
    for _, row in ipairs(list) do
      if row.item == item.id and not removed(row) then visible[#visible + 1] = artifact_record(row) end
    end
    return t:page(visible, args)
  end
  v.version(item, args)
  if op == "detach" then
    local aid = v.number(args.artifact, "artifact")
    local row = find(list, "id", aid, "item", item.id)
    if not row then error("No matching artifact on this item", 0) end
    if not removed(row) then
      row.removed, row.agent, row.block_id, row.pane_name = 1, t.agent, t.block, t.pane_name or ""
      t:log(item, "detached", { artifact = v.pair(aid, nil), location = v.pair(row.location, nil) })
    end
    return { id = aid, item = item.id, removed = true }
  end
  local location = text_field(args.location, "location")
  local old, index = find(list, "location", location, "item", item.id)
  if old then old = artifact_record(old) end
  local fresh = not old or removed(old)
  local aid = old and old.id or next_id(list)
  local row = { id = aid, item = item.id, removed = 0, location = location,
    agent = t.agent, block_id = t.block, pane_name = t.pane_name or "" }
  local changes = {}
  for k, default in pairs({ title = location, kind = "link", description = "" }) do
    local value = args[k]
    if value == nil then value = old and old[k] or default end
    row[k] = text_field(value, k)
    if fresh or row[k] ~= old[k] then changes[k] = v.pair(not fresh and old[k] or nil, row[k]) end
  end
  if not fresh and not next(changes) then return v.copy(old) end
  if fresh then changes.location = v.pair(nil, location) end
  changes.artifact = v.pair(not fresh and aid or nil, aid)
  list[index or (#list + 1)] = row
  t:log(item, fresh and "attached" or "artifact updated", changes)
  return v.copy(row)
end

function M.run(t, op, args)
  if op == "attach" or op == "detach" or op == "artifacts" then return artifact(t, op, args) end
  if op == "watch" or op == "unwatch" then
    local item = t:item(args.id, scopes, op == "unwatch")
    return M.set_watch(t, item.id, op == "watch", args.since)
  end
  if op == "watches" then
    local items = {}
    for id, w in pairs(watches(t)) do
      local row = t.db.items[id]
      if row then
        items[#items + 1] = { id = id, item = id, starts_after = w.starts_after or 0,
          kind = row.kind, title = row.title, deleted = row.deleted or 0 }
      end
    end
    return t:page(items, args)
  end
  if op == "inbox" then return inbox(t, args) end
  if op == "wait" then
    if args.timeout ~= nil and (math.type(args.timeout) ~= "integer" or args.timeout < 0 or args.timeout > 60) then
      error("timeout must be 0 through 60 seconds", 0)
    end
    local page = inbox(t, args)
    page.timed_out = #page.items == 0
    return page
  end
  if op == "ack" then return acknowledge(t, args) end
  if op == "coordinate" or op == "uncoordinate" then return assign_coordinator(t, args, op == "coordinate") end
  if op == "brief" then return brief(t, args) end
  error("Unknown coordination operation", 0)
end

return M
