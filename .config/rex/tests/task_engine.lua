-- Run with lua .config/rex/tests/task_engine.lua.
-- These fixtures cover sparse historical boards before pane and priority fields existed.
local root = debug.getinfo(1, "S").source:sub(2):match("^(.*)/tests/")
package.path = root .. "/plugins/tasks/?.lua;" .. package.path
local json = require("json")
local engine = require("engine")
local timeline = require("timeline")

local db = { path = "", items = {}, events = {}, state = { item_floor = 75 }, revision = 2000 }
local function item(id, kind, fields)
  fields.id, fields.kind = id, kind
  db.items[id] = fields
end
item(30, "project", { title = "Project", project = 30 })
item(10, "lane", { title = "Lane", project = 30, lane = 10, parent = 30 })
item(6, "task", { title = "Straße", project = 30, lane = 10, parent = 10, status = "todo" })
item(2, "task", { title = "Other", project = 30, lane = 10, parent = 10, status = "todo" })
local function event(id, item_id, action, changes)
  db.events[id] = { id = id, item = item_id, kind = "task", project = 30, lane = 10, parent = 10,
    at = "2020-01-01T00:00:00.000Z", action = action, changes = changes, agent = "Builder", block_id = "block:old" }
end
local function pair(before, after) return json.array({ before or json.null, after or json.null }) end
event(1500, 6, "updated", { title = pair("Early", "Straße") })
event(1000, 6, "attached", { title = pair(nil, "Artifact") })
event(23, 2, "created", { title = pair(nil, "Other") })
event(80, 6, "created", { title = pair(nil, "Early") })
local t = engine.new(db, "block:test", "Builder", "⠋  Build")
assert(t.pane_name == "Build" and engine.is_write("claim") and not engine.is_write("wait"))
t:refresh({ 30, 10, 6, 2 })
local function run(op, args)
  args = args or {}
  args.op = op
  return t:run(args)
end

assert(timeline.title_at(db, 6, 1200) == "Early")
assert(timeline.title_at(db, 6, 1500) == "Straße")
assert(timeline.title_at(db, 6, 79) == "")
local old = run("event", { id = 80 })
assert(old.pane_name == "" and old.changes.title.before == json.null)
local project = run("get", { id = 30 })
assert(project.parent == json.null and project.lane == json.null and project.coordinator == json.null)
assert(db.items[30].parent == nil and db.items[30].lane == nil and db.items[30].coordinator == nil)
local tree = run("screen", { tab = "tree", limit = 2 })
assert(tree.items[1].id == 30 and tree.items[2].id == 10)
local children = run("screen", { tab = "tree", cursor = tree.next_cursor })
assert(children.context[1].id == 30 and children.context[2].id == 10)
assert(children.items[1].id == 2 and children.items[2].id == 6)
assert(db.items[6].recent_history == nil and db.items[6].watching == nil)
assert(run("search", { tab = "tree", query = "STRASSE" }).items[1].id == 6)
assert(run("search", { tab = "work", id = 10, query = "STRASSE", limit = 1 }).items[1].id == 6)
local after = run("search", { tab = "history", id = 6, query = "'after': 'STRASSE'", limit = 1 })
assert(after.items[1].id == 1500)
assert(json.encode(run("search", { tab = "tree", query = "absent" }).items) == "[]")
for _, request in ipairs({
  json.array(), { op = "get", id = "6" }, { op = "event", id = 80, live = 1 },
  { op = "screen", folded = false }, { op = "screen", hide_finished = json.null },
  { op = "queue", project = 30, limit = 101 }, { op = "list", kind = "task", cursor = 1.5 },
  { op = "claim", project = 30, priority = 2 }, { op = "prioritize", id = 2, priority = 2147483648 },
}) do
  local revision = db.revision
  assert(not pcall(t.run, t, request))
  assert(db.revision == revision)
end

local page = run("queue", { project = 30, limit = 1 })
assert(page.items[1].id == 2 and page.next_cursor == 23)
run("prioritize", { id = 2, priority = -10 })
local rest = run("queue", { project = 30, cursor = page.next_cursor })
assert(rest.items[1].id == 6 and rest.items[2].id == 2)
run("update", { id = 2, status = "superseded", superseded_by = 6 })
run("update", { id = 2, status = "todo" })
assert(db.items[2].superseded_by == nil)
local audit = run("history", { id = 2 })
local found_release = false
for _, e in ipairs(audit.items) do
  local change = e.changes.superseded_by
  if change and change.before == 6 then
    assert(change.after == json.null)
    found_release = true
  end
end
assert(found_release)
local note = run("create", { kind = "comment", parent = 6, description = string.rep("界", 241) })
assert(note.id == 76 and db.events[note.version].pane_name == "Build")
local excerpt = run("screen", { id = 6, tab = "details" }).item.recent_comments[1]
assert(excerpt.truncated and utf8.len(excerpt.body) == 240)

-- A record restored outside the tracker must compare against its chronological
-- audit. Archiving saves a JSON document while leaving Lua's nullable fields nil.
db.items[6].title = "Follow-up"
t:record_file_edit(db.items[6], false)
local edit = run("event", { id = db.items[6].version })
assert(edit.changes.title.before == "Straße" and edit.changes.title.after == "Follow-up")
t:archive_file(76, json.array({ "hash", "comment", 30, 10, 6, "" }))
assert(db.state.removed_files["76"].superseded_by == json.null)
assert(db.items[76].superseded_by == nil and run("screen", { id = 76 }).deleted)
print("task engine historical fixtures passed")
