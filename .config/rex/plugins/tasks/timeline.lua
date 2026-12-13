-- Attribute contributions using only the audit that existed at the event cursor.
local v = require("task_values")
local M = {}

function M.excerpt(value, limit)
  local text = v.collapse(tostring(v.scalar(value) or ""))
  limit = limit or 200
  if utf8.len(text) <= limit then return text end
  return v.trim(v.prefix(text, limit - 1)) .. "…"
end

function M.title_at(db, item, through)
  if not item then return "" end
  local events = v.events(db, item)
  for i = #events, 1, -1 do
    local e = events[i]
    if e.id <= through and (e.action == "created" or e.action == "updated") then
      local title = (e.changes or {}).title
      if title then return M.excerpt(title[2]) end
    end
  end
  return ""
end

local function owner_at(db, item, through, stop_at_release)
  local events = v.events(db, item)
  for i = #events, 1, -1 do
    local e = events[i]
    local change = (e.changes or {}).owner_block
    if e.id <= through and change then
      local block = v.scalar(change[2])
      if block and block ~= "" then
        return { block_id = block, agent = e.agent or "", pane_name = e.pane_name or "" }
      end
      if stop_at_release then return end
    end
  end
end

local status_labels = {
  ["in progress"] = { "claim", "Started work" }, ["in review"] = { "review", "Moved to review" },
  integrating = { "review", "Started integration" }, done = { "finish", "Completed task" },
  blocked = { "dependency", "Marked blocked" }, cancelled = { "release", "Cancelled task" },
  superseded = { "release", "Superseded task" },
}
local artifacts = { attached = "Shared artifact", ["artifact updated"] = "Updated artifact", detached = "Removed artifact" }
local reminders = { ["delivery reminder"] = true, ["reminder scheduled"] = true, ["reminder cancelled"] = true }
local work = { created = "Created", updated = "Edited", deleted = "Archived" }

local function describe(db, event, changes)
  local action, kind = event.action, event.kind
  local function field(key, side)
    local pair = changes[key]
    if pair then return v.scalar(pair[side or 2]) end
  end
  local edit = action == "created" or action == "updated"
  if edit and kind == "comment" then
    return "comment", action == "created" and "Left a comment" or "Edited a comment", field("description")
  end
  if action == "claimed" then return "claim", "Claimed task" end
  if edit and kind == "task" then
    local status, previous, current = field("status"), field("owner_block", 1), field("owner_block")
    if (status == "todo" or status == "backlog") and previous and previous ~= "" and (not current or current == "") then
      return "release", "Returned to " .. status, "Released the task claim"
    end
    local label = status_labels[status]
    if label then
      local replacement = field("superseded_by")
      return label[1], label[2], replacement and ("Replacement task #" .. replacement)
    end
    if action == "updated" and status and status ~= "" then return "work", "Moved to " .. status end
  end
  local capitalized = action:sub(1, 1):upper() .. action:sub(2)
  if reminders[action] then return "coordination", capitalized, field("description") end
  if action == "coordinator" then
    local previous, current = field("coordinator_agent", 1), field("coordinator_agent")
    if current and current ~= "" then
      if previous and previous ~= "" and field("coordinator_block_id", 1) ~= field("coordinator_block_id") then
        return "handoff", "Took over coordination", previous .. " → " .. current
      end
      return "coordination", "Coordinating project", current
    end
    return "release", "Released coordination", previous
  end
  if action == "depend" or action == "undepend" then
    local other = field("requires") or field("requires", 1)
    local detail = other and ("#" .. other .. "  " .. M.title_at(db, other, event.id))
    return "dependency", action == "depend" and "Linked prerequisite" or "Removed prerequisite", detail
  end
  if artifacts[action] then
    local title, location = field("title"), field("location") or field("location", 1)
    local detail = location
    if title and title ~= "" then detail = location and location ~= "" and (title .. " · " .. location) or title end
    if not detail or detail == "" then detail = field("description") end
    if not detail or detail == "" then detail = "Artifact #" .. tostring(field("artifact") or "None") end
    return "artifact", artifacts[action], detail
  end
  if action == "scope" or action == "unscope" then
    local side = action == "scope" and 2 or 1
    return "file", side == 2 and "Declared file scope" or "Removed file scope",
      (field("repo", side) or "") .. " / " .. (field("path", side) or "")
  end
  if action == "prioritized" then
    return "work", "Changed priority", tostring(field("priority", 1) or "None") .. " → " .. tostring(field("priority") or "None")
  end
  if action == "updated" and changes.title then return "work", "Renamed " .. kind, field("title", 1) end
  return "work", (work[action] or capitalized) .. " " .. kind
end

function M.page(t, args, after)
  local actor
  if args.actor_event ~= nil then
    local anchor = t.db.events[v.number(args.actor_event, "actor_event")]
    if not anchor then v.fail("No matching agent event") end
    actor = anchor.block_id
  end
  local rows = {}
  for _, e in ipairs(t:scoped_events(args)) do
    if e.action ~= "state" and (e.action ~= "deleted" or e.kind == "project")
      and (not after or e.id > after) and (not actor or e.block_id == actor) then
      rows[#rows + 1] = e
    end
  end
  local page = t:page(rows, args, true)
  for i, row in ipairs(page.items) do
    local e = v.event_row(row)
    local subject_id = row.item
    if e.kind == "comment" then subject_id = row.parent or (t.db.items[row.item] or {}).parent or row.item end
    local subject = t.db.items[subject_id]
    e.subject_id, e.subject_kind = subject_id, subject and subject.kind or row.kind
    e.archived = subject and (subject.deleted or 0) or 1
    local changes = e.changes or {}
    e.changes = nil
    local category, summary, detail = describe(t.db, e, changes)
    if category == "claim" and changes.owner_block and changes.owner_block[2] == e.block_id then
      local previous = owner_at(t.db, e.item, e.id - 1, false)
      if previous and previous.block_id ~= e.block_id then
        e.previous_owner, category, summary = previous, "handoff", "Took over task"
      end
    elseif category == "review" or category == "finish" then
      local owner = owner_at(t.db, e.item, e.id, true)
      if owner and owner.block_id ~= e.block_id then e.task_owner = owner end
    end
    e.category, e.summary, e.detail = category, summary, M.excerpt(detail)
    e.subject_title = M.title_at(t.db, subject_id, e.id)
    page.items[i] = e
  end
  return page
end

return M
