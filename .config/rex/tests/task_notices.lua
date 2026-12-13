-- From a checkout: lua .config/rex/tests/task_notices.lua
local root = arg[0]:match("^(.*)/tests/") or ".config/rex"
local plugin = root .. "/plugins/tasks"
package.path = plugin .. "/?.lua;" .. package.path
local system = require("system")
local json = require("json")
local files = require("files")
local engine = require("engine")
local notices = require("coordination")
local reminders = require("reminders")

local function eq(actual, expected)
  local a, b = json.encode(actual), json.encode(expected)
  assert(a == b, "expected " .. b .. ", got " .. a)
end

local function rejects(pattern, fn)
  local ok, err = pcall(fn)
  assert(not ok and tostring(err):find(pattern, 1, true), "expected " .. pattern .. ", got " .. tostring(err))
end

local lead, peer, observer = "block:lead", "block:peer@test", "block:reader"
local function tracker(db, block)
  return engine.new(db, block, block == lead and "Lead" or "Peer", "Pane")
end

local function actors(db)
  return tracker(db, lead), tracker(db, peer), tracker(db, observer)
end

local function legacy_test()
  local db = { state = {}, revision = 19, items = {
    [1] = { id = 1, kind = "project", project = 1, title = "Now" },
    [2] = { id = 2, kind = "comment", project = 1, parent = 1 },
  }, events = {
    [19] = { id = 19, item = 2, kind = "comment", project = 1, action = "created" },
    [3] = { id = 3, item = 1, kind = "project", project = 1, action = "created",
      changes = { title = json.array({ json.null, "At creation" }) } },
  } }
  db.state.coordinators = json.array({ { project = 1, block_id = lead, agent = "Lead" } })
  db.state.watches = json.array({ { item = 1, block_id = peer } })
  db.state.artifacts = json.array({ { id = 1, item = 1, location = "result", block_id = peer, agent = "Peer" } })
  local t = tracker(db, peer)
  eq(notices.coordinator(t, 1).pane_name, "")
  local history = notices.notification_page(t, {})
  eq({ history.items[1].id, history.items[2].id }, { 3, 19 })
  eq(history.items[2].notification.subject, { id = 1, kind = "project", title = "At creation" })
  eq(history.items[1].pane_name, "")
  eq(history.items[1].parent, json.null)
  local artifact = t:run({ op = "attach", id = 1, location = "result" })
  eq(db.revision, 19)
  eq({ artifact.kind, artifact.pane_name, artifact.title, artifact.description }, { "link", "", "result", "" })
end

local function coordination_test(path)
  local project, task, first, later
  files.transaction(path, true, function(db)
    local a, b, r = actors(db)
    project = a:run({ op = "create", kind = "project", title = "Release" }).id
    local lane = a:run({ op = "create", kind = "lane", parent = project, title = "Design" }).id
    task = a:run({ op = "create", kind = "task", parent = lane, title = "Build" }).id
    local brief = a:run({ op = "brief", project = project })
    eq(brief.coordinator, json.null)
    eq(brief.items[1].statuses, { backlog = 1 })
    r:run({ op = "watch", id = project })
    first = b:run({ op = "create", kind = "comment", parent = task, description = "First" }).version
    r:run({ op = "watch", id = task })
    later = b:run({ op = "create", kind = "comment", parent = task, description = "Second" }).version
    b:run({ op = "update", id = task, title = "Renamed" })
    local page = notices.notification_page(r, { limit = 1 })
    eq(page.next_cursor, first)
    eq(page.items[1].notification.subject, { id = task, kind = "task", title = "Build" })
    eq(page.items[1].notification.watch.id, project)
    local second = notices.notification_page(r, { cursor = first, limit = 1 }).items[1]
    eq(second.id, later)
    eq(second.notification.watch, { id = task, kind = "task", title = "Renamed" })
    eq(second.notification.direct, false)
    r:run({ op = "watch", id = task, since = 0 })
    eq(select(2, notices.watch_state(r)), 2)
    rejects("since must", function() r:run({ op = "watch", id = task, since = db.revision + 1 }) end)
    r:run({ op = "ack", project = project, cursor = later })
    eq(notices.watch_state(r), 0)
    local other = a:run({ op = "create", kind = "project", title = "Other" })
    rejects("matching inbox", function() r:run({ op = "ack", cursor = other.version }) end)

    a:run({ op = "coordinate", id = project })
    local revision = db.revision
    a:run({ op = "coordinate", id = project })
    eq(db.revision, revision)
    rejects("Coordinated by", function() b:run({ op = "coordinate", id = project }) end)
    rejects("Version changed", function() b:run({ op = "coordinate", id = project, version = 1 }) end)
    b:run({ op = "coordinate", id = project, version = a:item(project).version })
    eq(notices.coordinator(a, project).block_id, peer)
    b:run({ op = "uncoordinate", id = project })
    eq(db.events[db.revision].changes.coordinator_block_id, json.array({ peer, json.null }))

    local spec = { op = "attach", id = task, location = "patches/fix.patch", title = "Review" }
    local attachment = a:run(spec)
    revision = db.revision
    eq(b:run(spec), attachment)
    eq(db.revision, revision)
    spec.title = "Reviewed"
    eq(b:run(spec).block_id, peer)
    rejects("No matching artifact", function() b:run({ op = "detach", id = lane, artifact = attachment.id }) end)
    rejects("single-line", function() b:run({ op = "attach", id = task, location = "bad\npath" }) end)
    for _ = 1, 2 do b:run({ op = "detach", id = task, artifact = attachment.id }) end
    eq(a:run({ op = "artifacts", id = task }).count, 0)
    eq(b:run(spec).id, attachment.id)
    eq(db.events[db.revision].changes.artifact, json.array({ json.null, attachment.id }))
  end)
  files.transaction(path, true, function(db)
    local a, b, r = actors(db)
    local cursor = a:item(task).version
    r:run({ op = "ack", cursor = cursor })
    eq(r:run({ op = "ack", cursor = later }).acknowledged, cursor)
    eq(r:run({ op = "inbox" }).items, json.array())
    assert(b:run({ op = "inbox" }).count > 0)
    a:run({ op = "delete", id = project })
    r:run({ op = "unwatch", id = task })
    eq(r:run({ op = "watches" }).count, 1)
  end)
end

local function delivery_test(path)
  local project, id
  files.transaction(path, true, function(db)
    local a, b = actors(db)
    project = a:run({ op = "create", kind = "project", title = "Launch" }).id
    b:run({ op = "create", kind = "comment", parent = project, description = "Contributed" })
    local function schedule(spec)
      spec.op, spec.project, spec.description = "remind", project, spec.description or "Post the link"
      return a:run(spec)
    end
    local absolute = schedule({ due = "2030-05-01T11:00:00+01:00" })
    local utc = schedule({ due = "2030-05-01T10:00:00Z" })
    eq(absolute.due, 1903860000)
    eq(utc.due, absolute.due)
    for _, r in ipairs({ absolute, utc }) do
      for _ = 1, 2 do eq(a:run({ op = "cancel_reminder", id = r.id }).status, "cancelled") end
    end
    for _, bad in ipairs({ {}, { delay = true }, { delay = -1 }, { due = "2030-02-29T00:00Z" },
        { due = "2030-01-01T00:00" }, { delay = 1, due = "2030-01-01T00:00Z" } }) do
      assert(not pcall(schedule, bad))
    end
    assert(not pcall(schedule, { delay = 0, description = ("é"):rep(4001) }))
    id = schedule({ delay = 0 }).id
    a:run({ op = "watch", id = project })
  end)
  local calls = {}
  local function submit(block, message)
    calls[block] = (calls[block] or 0) + 1
    assert(message:find("Project #" .. project .. " Launch\nPost the link", 1, true))
    -- Re-enter from a second transaction while the first clock is dispatching.
    if block == lead then
      reminders.tick(path, submit)
      error("Queue acknowledgement lost")
    end
    return true
  end
  assert(reminders.tick(path, submit) == nil)
  assert(reminders.tick(path, submit) == nil)
  eq(calls, { [lead] = 1, [peer] = 1 })
  files.transaction(path, true, function(db)
    local a, b, r = actors(db)
    local status = a:run({ op = "reminders", project = project, cursor = id - 1 }).items[1]
    eq({ status.status, status.recipients, status.queued }, { "sent", 2, 1 })
    for _, t in ipairs({ a, b }) do
      local e = notices.notification_page(t, {}).items[1]
      eq(e.id, status.event)
      eq(e.changes.description, { before = json.null, after = "Post the link" })
      assert(e.notification.direct and (e.notification.watch ~= nil) == (t == a))
      t:run({ op = "ack", cursor = e.id })
      eq(t:run({ op = "inbox" }).items, json.array())
    end
    eq(r:run({ op = "inbox" }).items, json.array())
    rejects("matching inbox", function() r:run({ op = "ack", cursor = status.event }) end)
    rejects("already sent", function() a:run({ op = "cancel_reminder", id = id }) end)
  end)
end

local function timer_test(path, signal)
  local callback, calls, stopped = nil, 0, false
  local env = setmetatable({ rex = {
    args = { signal = signal, script = "helpers/old-reminder-helper", database = path },
    every = function(interval, fn) eq(interval, 1); callback = fn end,
    json = json, stop = function() stopped = true end,
    exec = function(argv)
      eq(argv, { "lua", "helpers/reminders.lua", "--tick", path })
      calls = calls + 1
      return { ok = true, stdout = json.encode({ delay = calls == 1 and 300 or json.null }) }
    end,
  } }, { __index = _G })
  assert(loadfile(plugin .. "/reminder_timer.lua", "t", env))()
  system.atomic(signal, "old")
  callback()
  callback()
  eq(calls, 1)
  system.atomic(signal, "new")
  callback()
  assert(stopped and calls == 2)
end

local function clock_test(path, dir)
  local project, later
  files.transaction(path, true, function(db)
    local a = tracker(db, lead)
    project = a:run({ op = "create", kind = "project", title = "Headless" }).id
    later = a:run({ op = "remind", project = project, delay = 240, description = "Later" }).id
  end)
  local lua = arg[-1] or "lua"
  local cli = plugin .. "/reminders.lua"
  local inject = "PATH=" .. dir .. ":" .. assert(os.getenv("PATH"))
  -- All background and tick processes inherit the fake Rex executable. No pane
  -- or SSH host participates in this test.
  system.atomic(dir .. "/rex", "#!/bin/sh\nexit 1\n")
  assert(system.run({ "chmod", "+x", dir .. "/rex" }))
  local tick = assert(system.run({ "env", inject, lua, cli, "--tick", path .. "/tasks.sqlite3" }))
  assert(json.decode(tick).delay > 0)
  for _ = 1, 2 do assert(system.run({ "env", inject, lua, cli, "--resume", path })) end
  local try_lock = { "sh", "-c", [[
    case $(uname -s) in
      Darwin) exec /usr/bin/lockf -ks -t 0 "$1" true ;;
      *) exec flock -xn "$1" true ;;
    esac
  ]], "clock-test", path .. "/.clock" }
  assert(not system.run(try_lock), "detached timer did not hold the legacy clock lock")
  files.transaction(path, true, function(db)
    local a = tracker(db, lead)
    a:run({ op = "cancel_reminder", id = later })
    a:run({ op = "remind", project = project, delay = 0, description = "Now" })
  end)
  local wake = [[package.path=arg[1].."/?.lua;"..package.path; require("reminders").ensure_clock(arg[2],true)]]
  assert(system.run({ "env", inject, lua, "-", plugin, path }, wake))
  for _ = 1, 100 do
    local state = json.decode(assert(system.read(path .. "/.board.json")))
    if state.reminders[2].status == "sent" and state.reminder_deliveries[1].status == "inbox" then
      eq(#state.reminder_deliveries, 1)
      local out = assert(system.run({ "env", inject, lua, cli, "--tick", path }))
      eq(json.decode(out), { delay = json.null })
      for _ = 1, 50 do
        if system.run(try_lock) then return end
        system.sleep(0.1)
      end
      error("Idle reminder clock still holds its lock")
    end
    system.sleep(0.15)
  end
  error("Detached clock did not publish the reminder")
end

local base = assert(system.run({ "pwd", "-P" })):gsub("\n$", "")
local tmp = assert(system.run({ "mktemp", "-d", base .. "/.notice-test-XXXXXXXX" })):gsub("\n$", "")
local ok, why = xpcall(function()
  legacy_test()
  coordination_test(tmp .. "/coordination/.tasks")
  delivery_test(tmp .. "/delivery/.tasks")
  timer_test(tmp .. "/clock/.tasks", tmp .. "/signal")
  clock_test(tmp .. "/clock/.tasks", tmp)
end, debug.traceback)
assert(system.run({ "rm", "-r", tmp }))
assert(ok, why)
print("Rex Tasks coordination, delivery retries, and reminder clock passed")
